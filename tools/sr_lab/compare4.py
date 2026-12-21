"""Run the frozen comparisons and paired small-feature tests."""

import argparse
import time
from pathlib import Path

import cv2
import numpy as np
import torch
from bench import cubic, resize
from deep_sr import DeepSR
from frames4 import OUT, PREVIOUS, verify
from refined_sr import RefinedSR
from upscale import WEIGHTS


def holdout(root=OUT, seed=39108):
    if root == OUT:
        verify()
    rng = np.random.default_rng(seed)
    for p in sorted((root / "holdout").glob("*.png")):
        im = cv2.imread(str(p), 0)
        y, x = (np.array(im.shape) - [270, 360]) // 2
        ref = im[y : y + 270, x : x + 360].astype("f") / 255
        yield "plain_" + p.stem, resize(ref), ref
        sx = rng.uniform(0.8, 1.65)
        noise = rng.normal(0, rng.uniform(0.006, 0.022), (90, 120))
        noise += rng.normal(0, 0.002, (90, 1))

        def measure(z, sx=sx, noise=noise):
            a = resize(cv2.GaussianBlur(z, (0, 0), sx))
            return (a + noise).clip(0, 1).astype("f")

        yield "noisy_" + p.stem, measure(ref), ref
        # Same real background and identical noise realization, with embedded
        # hot and cold objects. The difference between the two HR images is known.
        target = ref.copy()
        yy, xx = np.mgrid[-15:16, -15:16]
        for row, col in np.ndindex(5, 7):
            y = 27 + row * 54 + int(rng.integers(-6, 7))
            x = 26 + col * 51 + int(rng.integers(-6, 7))
            region = target[y - 15 : y + 16, x - 15 : x + 16]
            ang = rng.uniform(0, np.pi)
            u = xx * np.cos(ang) - yy * np.sin(ang)
            v = xx * np.sin(ang) + yy * np.cos(ang)
            mag = rng.uniform(0.09, 0.29) * (1 if region.mean() < 0.5 else -1)
            width = rng.uniform(1, 1.6)
            if col < 2:
                shape = np.exp(-0.5 * (v / width) ** 2) * (np.abs(u) < 12)
            else:
                gap = rng.uniform(4, 10)
                shape = np.exp(-0.5 * ((u - gap / 2) ** 2 + v * v) / width**2)
                if col < 6:
                    shape += np.exp(-0.5 * ((u + gap / 2) ** 2 + v * v) / width**2)
            region += shape * mag
        target = target.clip(0, 1)
        yield "embedded_" + p.stem, measure(target), target


def inputs(final):
    for name in (PREVIOUS / "cases.txt").read_text(encoding="utf8").splitlines():
        src = PREVIOUS / name
        ref = src / "ref.npy"
        yield name, np.load(src / "input.npy"), np.load(ref) if ref.exists() else None
    if final:
        yield from holdout()


def run(weights, final):
    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    old = DeepSR(WEIGHTS, "cuda")
    new = RefinedSR(weights, "cuda")
    cases = list(inputs(final))
    print(len(cases), "inputs", flush=True)
    methods = {
        "deep": old,
        "focus": lambda x: old(x, "focus"),
        "motion": lambda x: old(x, "motion"),
        "cubic": cubic,
        "resolve": new,
        "fine": lambda x: new(x, "fine"),
    }
    times = {k: [] for k in methods}
    for i, (name, x, ref) in enumerate(cases):
        d = OUT / name
        d.mkdir(parents=True, exist_ok=True)
        np.save(d / "input", x)
        if ref is not None:
            np.save(d / "ref", ref)
        if name.startswith("native_"):
            np.save(
                d / "pft_tv_default", np.load(PREVIOUS / name / "pft_tv_default.npy")
            )
        for key, method in methods.items():
            start = time.perf_counter()
            result = method(x)
            if x.shape == (90, 120):
                times[key].append(1000 * (time.perf_counter() - start))
            if (
                result.shape != tuple(i * 3 for i in x.shape)
                or not np.isfinite(result).all()
            ):
                raise ValueError((key, name))
            np.save(d / key, result)
        if i % 50 == 0:
            print(i, name, flush=True)
    for key, t in times.items():
        print(key, "p50/p95", np.round(np.percentile(t[5:], [50, 95]), 3))
    (OUT / "cases.txt").write_text(
        "".join(name + "\n" for name, _, _ in cases), encoding="utf8"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--final", action="store_true")
    parser.add_argument("--weights", type=Path, default=WEIGHTS)
    args = parser.parse_args()
    run(args.weights, args.final)
