"""Frozen comparisons. Each scene is shared across degradation conditions."""

import time

import cv2
import numpy as np
import torch
from bench import cubic, resize
from compare4 import holdout
from frames4 import OUT as PREVIOUS
from frames4 import verify
from frames5 import OUT
from paired4 import main as paired
from refined_sr import RefinedSR
from report import load
from spatial_sr import SpatialSR


def patterns(seed=28938, count=64):
    # Draw independently of the training generator. Several separate banks,
    # jittered periods, missing elements, arbitrary rotations and an isolated stroke.
    rng = np.random.default_rng(seed)
    for i in range(count):
        ref = np.full((270, 360), rng.uniform(0.16, 0.4), "f")
        for row, col in np.ndindex(2, 3):
            patch = np.zeros((124, 116), "f")
            pitch = rng.uniform(4.1, 13.2)
            width = max(1, round(pitch * rng.uniform(0.24, 0.55)))
            for j in range(-3, 4):
                if rng.random() < 0.16:
                    continue
                c = 58 + round(j * pitch + rng.normal(0, 0.33))
                cv2.rectangle(
                    patch, (c, 26), (c + width - 1, int(rng.integers(85, 101))), 1, -1
                )
            cv2.line(patch, (15, 112), (99, 108), 0.62, 2)
            mat = cv2.getRotationMatrix2D(
                (57.5, 61.5), rng.choice([0.0, 90.0, rng.uniform(0, 180)]), 1
            )
            y, x = 5 + row * 135, 2 + col * 120
            ref[y : y + 124, x : x + 116] += cv2.warpAffine(
                patch, mat, (116, 124)
            ) * rng.uniform(0.25, 0.57)
        ref = cv2.GaussianBlur(ref, (0, 0), rng.uniform(0.4, 0.92))
        yield f"bars_{i:03d}", resize(ref), ref


def cases():
    verify([(OUT / "train", 384), (OUT / "holdout", 128)])
    for name in (PREVIOUS / "cases.txt").read_text(encoding="utf8").splitlines():
        d = PREVIOUS / name
        yield (
            name,
            load(d, "input"),
            None if name.startswith("native_") else load(d, "ref"),
        )
    yield from validation(OUT, 61873, 81957)
    yield from patterns()


def validation(root, stripe_seed, scene_seed):
    rng = np.random.default_rng(stripe_seed)
    for name, x, ref in holdout(root, scene_seed):
        yield "new" + name, x, ref
        if name.startswith("noisy_"):
            rows = rng.normal(0, rng.uniform(0.003, 0.010), (90, 1))
            cols = rng.normal(0, rng.uniform(0.002, 0.008), (1, 120))
            yield (
                name.replace("noisy_", "stripes_"),
                (x + rows + cols).clip(0, 1).astype("f"),
                ref,
            )


def run():
    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    old = RefinedSR(device="cuda")
    new = SpatialSR("cuda")
    methods = {
        "cubic": cubic,
        "resolve": old,
        "fine": lambda x: old(x, "fine"),
        "precision": new,
        "inspect": lambda x: new(x, "inspect"),
    }
    compare(OUT, cases(), methods, 128)


def compare(root, inputs, methods, count):
    times = {k: [] for k in methods}
    names = []
    for i, (name, x, ref) in enumerate(inputs):
        names.append(name)
        d = root / name
        d.mkdir(parents=True, exist_ok=True)
        np.save(d / "input", x)
        if ref is not None:
            np.save(d / "ref", ref)
        if name.startswith("native_"):
            for mode in ("board", "pft_tv_default"):
                np.save(d / mode, load(PREVIOUS / name, mode))
        for key, method in methods.items():
            start = time.perf_counter()
            z = method(x)
            if x.shape == (90, 120):
                times[key].append(1000 * (time.perf_counter() - start))
            if (
                z.shape != tuple(3 * k for k in x.shape)
                or not np.isfinite(z).all()
                or not 0 <= z.min() <= z.max() <= 1
            ):
                raise ValueError((name, key))
            np.save(d / key, z)
        if i % 50 == 0:
            print(i, name, flush=True)
    if len(set(names)) != len(names):
        raise ValueError("Repeated case")
    for key, t in times.items():
        print(key, "p50/p95", np.round(np.percentile(t[5:], [50, 95]), 3))
    (root / "cases.txt").write_text("".join(n + "\n" for n in names), encoding="utf8")
    paired(root, count, "new", methods)


if __name__ == "__main__":
    run()
