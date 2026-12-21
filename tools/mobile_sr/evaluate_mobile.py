"""Run the exported models with the phone's input/output contract, not PyTorch proxies."""

import argparse
import csv
import sys
import time
from pathlib import Path

import numpy as np
from ai_edge_litert.interpreter import Interpreter

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sr_lab"))
from report import grad, ssim

ROOT = Path("build/mobile-v2")
GROUPS = ["newnoisy", "newembedded", "newplain", "stripes", "bars"]


def dataset(split):
    cache = ROOT / (split + ".npz")
    root = Path("build") / split
    if not cache.exists():
        dirs = [
            d for group in GROUPS for d in sorted(root.glob(group + "_*")) if d.is_dir()
        ]
        if split == "sr5":
            dirs = dirs[::4]
        np.savez(
            cache,
            samples=[d.name for d in dirs],
            x=[np.load(d / "input.npy") for d in dirs],
            t=[np.load(d / "ref.npy") for d in dirs],
        )
    with np.load(cache) as data:
        samples, x, t = (data[k] for k in ("samples", "x", "t"))
    sizes = [32] * 4 + [16] if split == "sr5" else [144] * 4 + [48]
    if [sum(s.startswith(g + "_") for s in samples) for g in GROUPS] != sizes:
        raise ValueError("Incomplete split")
    return list(zip(samples, x, t, strict=True))


def runner(path):
    rt = Interpreter(model_path=str(path), num_threads=1)
    rt.allocate_tensors()
    src, dst = rt.get_input_details()[0], rt.get_output_details()[0]
    if tuple(src["shape"]) != (1, 90, 120, 1) or tuple(dst["shape"]) != (
        1,
        270,
        360,
        1,
    ):
        raise ValueError("Unsupported dimensions")

    def predict(x):
        rt.set_tensor(src["index"], x[None, :, :, None])
        rt.invoke()
        out = rt.get_tensor(dst["index"])[0, :, :, 0]
        if not np.isfinite(out).all():
            raise ValueError("Nonfinite output")
        return out.clip(0, 1)

    return predict


def evaluate(model, samples):
    run = runner(model)
    times = []
    for n in range(110):
        start = time.perf_counter()
        run(samples[n % len(samples)][1])
        if n >= 10:
            times.append((time.perf_counter() - start) * 1000)
    print(
        model.stem,
        "host single thread P50/P95 ms",
        np.percentile(times, [50, 95]).round(3),
        flush=True,
    )
    results, pairs = [], {}
    for name, x, t in samples:
        group, key = name.split("_", 1)
        y = run(x)
        a, b = (v[3:-3, 3:-3].astype("d") for v in (y, t))
        row = {
            "sample": name,
            "group": group,
            "model": model.stem,
            "psnr": -10 * np.log10(np.mean((a - b) ** 2)),
            "ssim": ssim(a, b),
            "gradient": 255 * np.sqrt(np.mean((grad(a) - grad(b)) ** 2)),
            "full_psnr": -10 * np.log10(np.mean((y - t) ** 2)),
        }
        if group == "newnoisy":
            pairs[key] = y, t
        elif group == "newembedded":
            y0, t0 = pairs.pop(key)
            signal = t - t0
            err = (y - y0 - signal) * 255
            row["target_rmse"] = np.sqrt(np.mean(err[np.abs(signal) > 0.015] ** 2))
            row["outside_rmse"] = np.sqrt(np.mean(err[np.abs(signal) < 1e-6] ** 2))
        results.append(row)
    for group in GROUPS:
        subset = [r for r in results if r["group"] == group]
        print(
            group,
            *(
                round(float(np.mean([r[k] for r in subset])), 5)
                for k in list(subset[0])[3:]
            ),
            flush=True,
        )
    return results


def thermal_proxy(models, folder, video=None):
    """Surrogate only. A 120x90 capture has no measured 360x270 reference."""
    from bench import filtered, resize
    from star_data import recording
    from upscale import read_csv

    paths = sorted(folder.glob("*.temperature.csv"))
    photos = [read_csv(p) for p in paths]
    groups = {"photos": photos}
    if video:
        groups["video"] = recording(video)
    rng = np.random.default_rng(425)
    # Evaluate known added interference separately from native observations.
    # Reference is the original noisy capture, never a denoised prediction.
    stress = [
        (rng.normal(0, 0.03, (30, 40)) + rng.normal(0, 0.02, (30, 1))).astype("f")
        for _ in photos
    ]
    for model in models:
        run = runner(model)
        for group, frames in groups.items():
            scores = []
            for i, t in enumerate(frames):
                low = resize(t)
                if not np.ptp(low):
                    continue
                x = (t - t.min()) / np.ptp(t)
                raw = (low - low.min()) / np.ptp(low)
                sources = [filtered(low, 1.5, 1.5), raw]
                if group == "photos":
                    sources.append((raw + stress[i]).clip(0, 1))
                values = []
                for src in sources:
                    out = run(np.pad(src, ((0, 60), (0, 80)), mode="edge"))[:90, :120]
                    out = (low.min() + np.ptp(low) * out - t.min()) / np.ptp(t)
                    err = (out - x)[9:-9, 9:-9]
                    values.append(-10 * np.log10(np.mean(err**2)))
                scores.append(values)
            if not scores:
                raise ValueError("No usable temperature frames")
            print(
                model.stem,
                group,
                len(scores),
                "proxy PSNR filtered/raw[/stress]",
                np.mean(scores, 0),
                flush=True,
            )
        if video:
            # Align to one fixed temperature range before comparing flicker.
            # Use only when the final six distinct frames are stationary.
            tail = groups["video"][-6:]
            span = np.ptp(tail)
            if len(tail) < 6 or not span:
                raise ValueError("Need six distinct frames")
            y = np.stack([resize(run((t - tail.min()) / span)) for t in tail])
            diff = np.diff(y, axis=0)
            print("last six, temporal difference SD", float(diff.std()), flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("models", nargs="+", type=Path)
    p.add_argument("--split", choices=["sr5", "sr6"], default="sr5")
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--targets", action="store_true")
    p.add_argument("--temperature-dir", type=Path)
    p.add_argument("--video", type=Path)
    args = p.parse_args()
    ROOT.mkdir(exist_ok=True, parents=True)
    samples = dataset(args.split)
    with args.output.open("w", newline="", encoding="utf8") as f:
        writer = csv.DictWriter(
            f,
            fieldnames=[
                "sample",
                "group",
                "model",
                "psnr",
                "ssim",
                "gradient",
                "full_psnr",
                "target_rmse",
                "outside_rmse",
            ],
        )
        writer.writeheader()
        for path in args.models:
            writer.writerows(evaluate(path, samples))
            f.flush()
    if args.targets:
        from targets4 import trial

        print(
            "Percent: blank false alarm, single/elongated false split, resolved at 4/5/6/7/8/10 px"
        )
        trial({p.stem: runner(p) for p in args.models}, repeats=100, seed=51953)
    if args.temperature_dir:
        thermal_proxy(args.models, args.temperature_dir, args.video)
