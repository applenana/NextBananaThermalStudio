"""Independent PCB patterns, plus paired StarThermal captures at sensor scale."""

import argparse
import sys
from pathlib import Path

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sr_lab"))
from bench import resize
from evaluate_mobile import ROOT, dataset, grad, ssim
from star_data import recording
from upscale import read_csv


def boards(count=80, seed=78481):
    rng = np.random.default_rng(seed)
    for i in range(count):
        t = np.full((270, 360), rng.uniform(0.22, 0.52), "f")
        # Rows of pads on alternating orientations. Some positions are intentionally empty.
        for row, col in np.ndindex(2, 3):
            x, y = 60 + 120 * col, 67 + 135 * row
            patch = np.zeros((114, 114), "f")
            pitch = rng.uniform(5.2, 12.1)
            width = int(rng.integers(2, 5))
            for k in range(-3, 4):
                if rng.random() < 0.22:
                    continue
                pos = 57 + round(k * pitch)
                v = rng.uniform(0.09, 0.44)
                cv2.rectangle(patch, (pos, 24), (pos + width, 47), v, -1)
                cv2.line(
                    patch,
                    (pos + width // 2, 48),
                    (pos + width // 2, 71),
                    v * 0.65,
                    int(rng.integers(1, 3)),
                )
                cv2.line(
                    patch,
                    (pos + width // 2, 71),
                    (pos + width // 2 + 9, 80),
                    v * 0.65,
                    1,
                )
                cv2.circle(patch, (pos + width // 2 + 9, 81), 2, v, -1)
            mat = cv2.getRotationMatrix2D(
                (57, 57), rng.choice([0, 90, 180, 270]) + rng.uniform(-11, 11), 1
            )
            t[y - 57 : y + 57, x - 57 : x + 57] += cv2.warpAffine(
                patch, mat, (114, 114)
            )
        t = cv2.GaussianBlur(t, (0, 0), rng.uniform(0.48, 1.05))
        for k in ("pcbClean", "pcbNoise"):
            if k == "pcbClean":
                a = resize(t)
            else:
                a = resize(cv2.GaussianBlur(t, (0, 0), rng.uniform(0.85, 1.52)))
                a += rng.normal(0, rng.uniform(0.006, 0.019), a.shape) + rng.normal(
                    0, 0.004, (90, 1)
                )
            yield f"{k}_{i}", a.clip(0, 1), t


def sensor(folder, video):
    frames = [read_csv(p) for p in sorted(folder.glob("*.temperature.csv"))]
    for key, values in [("photo", frames), ("video", recording(video))]:
        for i, t in enumerate(values):
            a = resize(t)
            span = np.ptp(a)
            if not span:
                continue
            name = "board" if key == "photo" and 1 <= i <= 5 else key
            yield (
                f"{name}_{i}",
                np.pad((a - a.min()) / span, ((0, 60), (0, 80)), mode="reflect"),
                (t - a.min()) / span,
            )


def views(run, x, count=4):
    """The same rotations and polarity inversions as SrEngine."""
    outputs = []
    for i in range(count):
        z = x[::-1, ::-1] if i & 2 else x
        if i & 1:
            z = 1 - z
        y = run(np.ascontiguousarray(z))
        if i & 2:
            y = y[::-1, ::-1]
        outputs.append(1 - y if i & 1 else y)
    return np.mean(outputs, axis=0)


def holdout(folder, checkpoint, seed=287019, signal_seed=4321569):
    """New layouts and paired injection on the five original board backgrounds."""
    import csv

    import torch
    from calibrated_sr import CalibratedSR

    torch.set_num_threads(4)
    model = CalibratedSR("cuda")
    scenes = list(boards(120, seed=seed))
    photos = [read_csv(p) for p in sorted(folder.glob("*.temperature.csv"))][1:6]
    if len(photos) != 5 or any(not np.ptp(t) for t in photos):
        raise ValueError("Expected five non-constant board frames in positions 02–06")
    x = [a for _, a, _ in scenes]
    signals = []
    for i, (_, _, t) in enumerate(list(boards(60, seed=signal_seed))[::2]):
        b = photos[i % 5]
        background = 0.07 + 0.72 * (b - b.min()) / np.ptp(b)
        q = (t - t[0, 0]) * 0.4
        x.extend([background, background + resize(cv2.GaussianBlur(q, (0, 0), 1.17))])
        signals.append(q)
    x = np.stack(x).clip(0, 1).astype("f")
    with (
        (ROOT / "holdout.csv").open("w", newline="", encoding="utf8") as a,
        (ROOT / "paired.csv").open("w", newline="", encoding="utf8") as b,
    ):
        score, pair = csv.writer(a), csv.writer(b)
        score.writerow(["mode", "sample", "psnr", "ssim", "gradient_rmse", "edge_rmse"])
        pair.writerow(["mode", "case", "board", "signal_rmse", "outside_rmse"])
        for label in ("desktop", "realtime", "photo"):
            y = (
                np.stack([model(v) for v in x])
                if label == "desktop"
                else predict(checkpoint, x, label == "realtime")
            )
            for (key, _, t), v in zip(scenes, y[: len(scenes)], strict=True):
                ref, out = t[3:-3, 3:-3], v[3:-3, 3:-3]
                gradient = grad(ref)
                edge = np.sqrt((gradient**2).sum(0)) > 0.025
                err = out - ref
                score.writerow(
                    [
                        label,
                        key,
                        -10 * np.log10(np.mean(err**2)),
                        ssim(ref, out),
                        255 * np.sqrt(np.mean((grad(out) - gradient) ** 2)),
                        255 * np.sqrt(np.mean(err[edge] ** 2)),
                    ]
                )
            native = y[len(scenes) :]
            for i, (t, difference) in enumerate(
                zip(signals, native[1::2] - native[::2], strict=True)
            ):
                err = (difference - t) * 255
                pair.writerow(
                    [
                        label,
                        i,
                        i % 5 + 2,
                        *[
                            np.sqrt(np.mean(err[mask] ** 2))
                            for mask in (t > 0.015, t < 0.00001)
                        ],
                    ]
                )


def predict(path, x, realtime=False):
    import torch
    from evaluate_mobile import runner
    from train_board import board_model
    from train_mobile import MobileSR

    if path.suffix == ".tflite":
        from ai_edge_litert.interpreter import Interpreter

        # The board graph uses per-axis average pooling and leaky ReLU.
        # Identify it by its exported feature tensors, independent of the filename.
        interpreter = Interpreter(model_path=str(path))
        board = any(t["name"] == "high9" for t in interpreter.get_tensor_details())
        run = runner(path)
        return np.stack(
            [views(run, a, (2 if realtime else 4) if board else 1) for a in x]
        )
    state = torch.load(path, map_location="cpu", weights_only=True)
    board = "head.weight" in state
    count = (2 if realtime else 4) if board else 1
    net = board_model(state) if board else MobileSR(24, 9)
    net.load_state_dict(state)
    net = net.eval().cuda().to(memory_format=torch.channels_last)

    def forward(a):
        y = net(a)
        return y[0] if board else y

    with torch.inference_mode():
        images = torch.tensor(x, device="cuda")[:, None]
        result = []
        for batch in images.split(8):
            out = 0
            for i in range(count):
                a = batch.flip((2, 3)) if i & 2 else batch
                y = forward(1 - a if i & 1 else a).clamp(0, 1)
                if i & 2:
                    y = y.flip((2, 3))
                out = out + (1 - y if i & 1 else y)
            result.append(out / count)
        return torch.cat(result)[:, 0].cpu().numpy()


def compare(folder, video, paths, prepare=False, realtime=False):
    import csv
    import hashlib
    from collections import defaultdict

    samples = dataset("sr6")
    cases = [*boards(), *sensor(folder, video)]
    cache = ROOT / "desktop.npz"
    digest = hashlib.sha256(np.stack([x for k, x, t in cases]).tobytes()).hexdigest()
    if prepare or not cache.exists():
        import torch
        from calibrated_sr import CalibratedSR

        torch.set_num_threads(4)
        model = CalibratedSR("cuda")
        np.savez(cache, digest=digest, **{name: model(x) for name, x, _ in cases})
    samples.extend(cases)
    x = np.stack([a for _, a, _ in samples])
    with np.load(cache) as d:
        if str(d["digest"]) != digest:
            raise ValueError("Run with --prepare for updated captures")
        desktop = np.stack(
            [
                d[k] if k in d else np.load(Path("build/sr6") / k / "calibrated.npy")
                for k, _, t in samples
            ]
        )
    out_file = "live_scores.csv" if realtime else "board_scores.csv"
    with (ROOT / out_file).open("w", newline="", encoding="utf8") as f:
        writer = csv.writer(f)
        writer.writerow(["method", "case", "psnr", "ssim", "gradient"])
        for path in [None, *paths]:
            stats = defaultdict(list)
            method = path.stem if path else "Calibrated"
            print(method, flush=True)
            outputs = desktop if path is None else predict(path, x, realtime)
            for (name, _, t), y in zip(samples, outputs, strict=True):
                part = name.split("_")[0]
                p = 9 if t.shape[0] == 90 else 3
                a, b = (
                    q[p : t.shape[0] - p, p : t.shape[1] - p].astype("d")
                    for q in (y, t)
                )
                score = [
                    -10 * np.log10(np.mean((a - b) ** 2)),
                    ssim(a, b),
                    255 * np.sqrt(np.mean((grad(a) - grad(b)) ** 2)),
                ]
                stats[part].append(score)
                writer.writerow([method, name, *score])
            for k, v in stats.items():
                print(k, len(v), np.mean(v, 0).round(5), flush=True)
            f.flush()


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("folder", type=Path)
    p.add_argument("video", type=Path)
    p.add_argument("models", type=Path, nargs="*")
    p.add_argument("--prepare", action="store_true")
    p.add_argument("--realtime", action="store_true")
    p.add_argument("--holdout", action="store_true")
    p.add_argument("--board-seed", type=int, default=287019)
    p.add_argument("--signal-seed", type=int, default=4321569)
    args = p.parse_args()
    ROOT.mkdir(parents=True, exist_ok=True)
    if args.holdout:
        if len(args.models) != 1:
            p.error("--holdout requires one board model")
        holdout(args.folder, args.models[0], args.board_seed, args.signal_seed)
    else:
        compare(args.folder, args.video, args.models, args.prepare, args.realtime)
