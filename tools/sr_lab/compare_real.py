"""Compare frozen 3x models on the original cases, LLVIP and held-out M3FD."""

import argparse
import hashlib
import time
from pathlib import Path

import cv2
import numpy as np
from bench import cases, cubic, filtered, resize
from thermal_sr import AdaptiveSR
from upscale import WEIGHTS, Upscaler, project
from vivid import ROOT


def validation():
    rng = np.random.default_rng(968)
    files = sorted((ROOT / "validation").glob("*.png"))
    if len(files) != 32:
        raise ValueError("Run vivid.py --validation")
    seen = {
        hashlib.sha256(p.read_bytes()).digest() for p in (ROOT / "m3fd").glob("*.png")
    }
    for p in files:
        digest = hashlib.sha256(p.read_bytes()).digest()
        if digest in seen:
            raise ValueError(f"Duplicate training or evaluation image {p}")
        seen.add(digest)
        im = cv2.imread(str(p), 0)
        y, x = (np.array(im.shape) - [270, 360]) // 2
        ref = im[y : y + 270, x : x + 360].astype("f") / 255
        yield "val", p.stem, resize(ref), ref, None
        sigma = rng.uniform(0.8, 1.65)
        a = resize(cv2.GaussianBlur(ref, (0, 0), sigma))
        a += rng.normal(0, rng.uniform(0.006, 0.022), a.shape)
        a += rng.normal(0, 0.002, (90, 1))
        yield "stress", p.stem, a.clip(0, 1), ref, None


def holdout():
    rng = np.random.default_rng(1107)
    seen = set()
    for i in range(1, 51):
        path = ROOT / "blind" / f"{i}.jpg"
        im = cv2.imread(str(path), 0)
        h, w = im.shape
        y, x = (h - 270) // 2, (w - 360) // 2
        ref = im[y : y + 270, x : x + 360].astype("f") / 255
        digest = hashlib.sha256(ref.tobytes()).digest()
        if digest in seen:
            raise ValueError(f"Duplicate reference {path}")
        seen.add(digest)
        name = f"{i:02d}"
        yield "test", name, resize(ref), ref, None
        degraded = resize(cv2.GaussianBlur(ref, (0, 0), 1.3))
        degraded += rng.normal(0, 0.008, degraded.shape)
        yield "soft", name, degraded.clip(0, 1), ref, None
        # Alternate blur axes and include a fixed-pattern noise component.
        a, b = (1.1, 1.65) if i % 2 else (1.65, 1.1)
        noisy = resize(cv2.GaussianBlur(ref, (0, 0), sigmaX=a, sigmaY=b))
        noisy += rng.normal(0, 0.018, noisy.shape)
        noisy += rng.normal(0, 0.003, (1, 120))
        yield "noise", name, noisy.clip(0, 1), ref, None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    from legacy_pft import Engine

    engine = Engine("build/thermal-models/weights", "cuda")
    inputs = list(cases(args.folder)) + list(holdout()) + list(validation())
    if not any(g == "native" for g, *_ in inputs):
        raise ValueError("Missing native frames")
    model = AdaptiveSR(WEIGHTS, "cuda")
    texture = AdaptiveSR(WEIGHTS, "cuda", "texture")
    original = Upscaler("detail", "cuda")
    methods = {
        "cubic": cubic,
        "projected": lambda x: project(x, original(x)),
        "auto": model,
        "texture": texture,
        "clean": lambda x: model(x, "clean"),
        "crisp": lambda x: model(x, "crisp"),
        "pft_l1": lambda x: engine.infer("pft_l1", x)[0],
        "pft_tv": lambda x: engine.infer("pft_tv", x)[0],
    }
    folders = [ROOT / f"{group}_{key}" for group, key, *_ in inputs]
    for d, (_, _, x, y, _) in zip(folders, inputs):
        d.mkdir(parents=True, exist_ok=True)
        np.save(d / "input.npy", x)
        if y is not None:
            np.save(d / "ref.npy", y)
    print(len(inputs), "cases", flush=True)
    for name, method in methods.items():
        times = []
        for d, (group, _, x, _, t) in zip(folders, inputs):
            start = time.perf_counter()
            result = method(x)
            if x.shape == (90, 120):
                times.append(1000 * (time.perf_counter() - start))
            if (
                result.shape != tuple(i * 3 for i in x.shape)
                or not np.isfinite(result).all()
            ):
                raise ValueError((name, d))
            np.save(d / name, result)
            if group == "native" and name == "pft_tv":
                np.save(d / "pft_tv_default", method(filtered(t, 1.5, 1.5)))
        print(
            name,
            "ms p50 p95",
            np.round(np.percentile(times[5:], [50, 95]), 3),
            flush=True,
        )
    (ROOT / "cases.txt").write_text(
        "".join(d.name + "\n" for d in folders), encoding="utf8"
    )


if __name__ == "__main__":
    main()
