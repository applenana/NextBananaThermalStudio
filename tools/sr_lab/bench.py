"""Compare on unfiltered single-channel intensities. Run from the project root."""

import argparse
import sys
import time
from pathlib import Path

import cv2
import numpy as np
import torch
from upscale import WEIGHTS, Upscaler, project, read_csv

root = Path("build/srlab")


def resize(x, mode=cv2.INTER_AREA, scale=1 / 3):
    return cv2.resize(x, None, fx=scale, fy=scale, interpolation=mode)


def cubic(x):
    # Catmull-Rom with pixel centres and replicated border, like upsampler.dart.
    for _ in range(2):
        x = x.T
        u = (np.arange(x.shape[1] * 3) + 0.5) / 3 - 0.5
        i = np.floor(u).astype(int)
        v = 0
        for k in range(-1, 3):
            a = abs(u - i - k)
            b = np.where(
                a < 1, 1 + (1.5 * a - 2.5) * a * a, 2 + ((-0.5 * a + 2.5) * a - 4) * a
            )
            v += x[:, (i + k).clip(0, x.shape[1] - 1)] * b
        x = v.astype("f")
    return x.clip(0, 1)


def filtered(t, s, r):
    # In degrees C. Skip out-of-frame neighbours like bilateral.dart.
    d = int(np.ceil(2 * s))
    padded = np.pad(t, d, constant_values=np.nan)
    num, den = 0, 0
    for i, j in np.ndindex(2 * d + 1, 2 * d + 1):
        a = padded[i : i + t.shape[0], j : j + t.shape[1]]
        w = np.exp(
            -((i - d) ** 2 + (j - d) ** 2) / (2 * s * s) - (a - t) ** 2 / (2 * r * r)
        )
        num += np.nan_to_num(w * a)
        den += np.nan_to_num(w)
    return ((num / den - t.min()) / np.ptp(t)).clip(0, 1).astype("f")


def cases(folder):
    seen = set()
    for f in sorted(folder.glob("*.temperature.csv")):
        t = read_csv(f)
        if t.tobytes() in seen or not np.ptp(t):
            continue
        seen.add(t.tobytes())
        a = (t - t.min()) / np.ptp(t)
        name = f.name.removesuffix(".temperature.csv")
        yield "native", name, a, None, t
        yield "small", name, resize(a), a, None
    # Withheld synthetic chart, dimensions in high-resolution pixels.
    target = np.full((270, 360), 0.15, "f")
    for i, w in enumerate((2, 3, 4, 5, 6)):
        for j in range(5):
            x = 12 + 70 * i + 2 * j * w
            target[30:100, x : x + w] = 0.85
    yy, xx = np.indices(target.shape)
    for i, gap in enumerate((3, 4, 5, 6, 8)):
        for x in (40 + 70 * i - gap / 2, 40 + 70 * i + gap / 2):
            target += 0.65 * np.exp(-((xx - x) ** 2 + (yy - 165) ** 2) / (2 * 1.2**2))
    for i in range(7):
        cv2.line(target, (20 + i * 45, 250), (60 + i * 45, 205), 0.32, 1 + i % 3)
    target = cv2.GaussianBlur(target, (0, 0), 0.55)
    yield "chart", "lines", resize(target), target, None
    rng = np.random.default_rng(19)
    for p in sorted((root / "ir").glob("*.png")):
        im = cv2.imread(str(p), 0).astype("f") / 255
        h, w = im.shape
        y, x = (h - 270) // 2, (w - 360) // 2
        ref = im[y : y + 270, x : x + 360]
        assert ref.shape == (270, 360)
        yield "area", p.stem, resize(ref), ref, None
        a = resize(cv2.GaussianBlur(ref, (0, 0), 1.3))
        a += rng.normal(0, 0.008, a.shape)
        yield "blur", p.stem, a.clip(0, 1), ref, None


@torch.inference_mode()
def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("--legacy", action="store_true")
    parser.add_argument("--weights", type=Path, default=WEIGHTS)
    args = parser.parse_args()
    legacy = args.legacy
    if legacy:
        sys.path.insert(0, str(root / "old/tools/photo_ai"))
        from engine import Engine
    else:
        from legacy_pft import Engine

    engine = Engine("build/thermal-models/weights", "cuda")
    print(torch.cuda.get_device_name())
    inputs = list(cases(args.folder))
    if not any(t[0] == "native" for t in inputs):
        raise ValueError("No usable sensor frames")
    root.mkdir(parents=True, exist_ok=True)
    index = root / "cases.txt"
    names = "".join(f"{g}_{k}\n" for g, k, *_ in inputs)
    if legacy and index.read_text() != names:
        raise ValueError("Run normal benchmark first with same inputs")
    index.write_text(names)
    print(len(inputs))
    if legacy:
        methods = {"pbvs": None, "swinfu": None}
    else:
        local = Upscaler("local", "cuda", args.weights)
        detail = Upscaler("detail", "cuda", args.weights)
        methods = {
            "cubic": cubic,
            "lanczos": lambda x: resize(x, cv2.INTER_LANCZOS4, 3).clip(0, 1),
            "local": local,
            "detail": detail,
            "projected": lambda x: project(x, detail(x)),
            "mix": lambda x: 0.5 * (detail(x) + local(x)),
            "pft_l1": None,
            "pft_tv": None,
        }
    for name, func in methods.items():
        if func is None:

            def func(x, model=name):
                return engine.infer(model, x)[0]

        print(name, flush=True)
        warm = []
        for group, key, x, y, t in inputs:
            dest = root / (group + "_" + key)
            dest.mkdir(exist_ok=True)
            saved = dest / "input.npy"
            if (legacy or saved.exists()) and not np.array_equal(x, np.load(saved)):
                raise ValueError(
                    f"Input mismatch. Use a fresh output directory for {dest}"
                )
            np.save(dest / "input.npy", x)
            if y is not None:
                np.save(dest / "ref.npy", y)
            if group == "native" and name in ("cubic", "pft_tv", "local"):
                for label, s, r in [("default", 1.5, 1.5), ("preset", 0.79, 0.50)]:
                    np.save(dest / (name + "_" + label), func(filtered(t, s, r)))
            start = time.perf_counter()
            out = func(x)
            if group != "small":
                warm.append(1000 * (time.perf_counter() - start))
            if legacy:
                out = cv2.resize(
                    out, (x.shape[1] * 3, x.shape[0] * 3), interpolation=cv2.INTER_AREA
                )
            assert out.shape == tuple(3 * n for n in x.shape) and np.isfinite(out).all()
            np.save(dest / name, out)
        print("median ms", np.median(warm[2:]))


if __name__ == "__main__":
    main()
