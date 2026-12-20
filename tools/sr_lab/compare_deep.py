"""Review known images first. Use --final only after freezing model and settings."""

import argparse
import hashlib
import time
from pathlib import Path

import cv2
import numpy as np
import torch
from bench import cubic, resize
from deep_sr import DeepSR
from extra_frames import OUT
from thermal_sr import AdaptiveSR
from upscale import WEIGHTS
from vivid import ROOT


def final_cases():
    seen = set()
    rng = np.random.default_rng(37125)
    for folder, count in [
        (ROOT / "m3fd", 50),
        (ROOT / "validation", 32),
        (OUT / "extra", 320),
        (OUT / "final", 64),
        (OUT / "unseen", 48),
    ]:
        files = sorted(folder.glob("*.png"))
        if len(files) != count:
            raise ValueError(folder)
        for p in files:
            im = cv2.imread(str(p), 0)
            digest = hashlib.sha256(im.tobytes()).digest()
            if digest in seen:
                raise ValueError(f"Duplicate pixels {p}")
            seen.add(digest)
            if folder not in (OUT / "final", OUT / "unseen"):
                continue
            y, x = (np.array(im.shape) - [270, 360]) // 2
            ref = im[y : y + 270, x : x + 360].astype("f") / 255
            if folder == OUT / "unseen":
                # New angles, lengths, widths and noise levels. Render a subpixel
                # displacement by integrating a sequence of translated images.
                angle = rng.uniform(0, np.pi)
                length = rng.uniform(4, 10)
                dx, dy = np.cos(angle), np.sin(angle)
                blurred = np.zeros_like(ref)
                for step in np.linspace(-length / 2, length / 2, 29):
                    warp = np.array([[1, 0, step * dx], [0, 1, step * dy]], dtype="f")
                    blurred += cv2.warpAffine(
                        ref, warp, (360, 270), borderMode=cv2.BORDER_REFLECT
                    )
                a = resize(blurred / 29)
                noise = rng.normal(0, rng.uniform(0.008, 0.022), a.shape).astype("f")
                a += cv2.GaussianBlur(noise, (3, 3), rng.uniform(0.4, 0.85))
                yield "handheld_" + p.stem, a.clip(0, 1), ref
                continue
            yield "fresh_" + p.stem, resize(ref), ref
            sigma = rng.uniform(0.8, 1.65)
            a = resize(cv2.GaussianBlur(ref, (0, 0), sigma))
            a += rng.normal(0, rng.uniform(0.006, 0.022), a.shape)
            a += rng.normal(0, 0.002, (90, 1))
            yield "random_" + p.stem, a.clip(0, 1), ref
            # Distribution shift: mildly correlated noise after motion blur.
            kernel = np.zeros((7, 7), "f")
            if rng.random() < 0.5:
                kernel[3, :] = 1 / 7
            else:
                np.fill_diagonal(kernel, 1 / 7)
            a = resize(cv2.filter2D(ref, -1, kernel))
            noise = rng.normal(0, 0.015, a.shape).astype("f")
            a += cv2.GaussianBlur(noise, (3, 3), 0.6)
            yield "motion_" + p.stem, a.clip(0, 1), ref


def inputs(final):
    for name in (ROOT / "cases.txt").read_text(encoding="utf8").splitlines():
        src = ROOT / name
        ref = src / "ref.npy"
        yield name, np.load(src / "input.npy"), np.load(ref) if ref.exists() else None
    if final:
        yield from final_cases()


def compare(weights, final):
    torch.backends.cudnn.allow_tf32 = False
    torch.set_num_threads(4)
    sr = AdaptiveSR(WEIGHTS, "cuda")
    deep = DeepSR(weights, "cuda")
    methods = {
        "cubic": cubic,
        "auto": sr,
        "crisp": lambda x: sr(x, "crisp"),
        "texture": AdaptiveSR(WEIGHTS, "cuda", "texture"),
        "deep": deep,
        "focus": lambda x: deep(x, "focus"),
        "motion": lambda x: deep(x, "motion"),
    }
    cases = list(inputs(final))
    for name, x, y in cases:
        d = OUT / name
        d.mkdir(exist_ok=True, parents=True)
        np.save(d / "input", x)
        if y is not None:
            np.save(d / "ref", y)
        if name.startswith("native_"):
            np.save(d / "pft_tv_default", np.load(ROOT / name / "pft_tv_default.npy"))
    print(len(cases), "cases", flush=True)
    for key, method in methods.items():
        times = []
        for name, x, _ in cases:
            start = time.perf_counter()
            out = method(x)
            if x.shape == (90, 120):
                times.append((time.perf_counter() - start) * 1000)
            if out.shape != tuple(i * 3 for i in x.shape) or not np.isfinite(out).all():
                raise ValueError((key, name))
            np.save(OUT / name / key, out)
        print(
            key,
            "ms p50 p95",
            np.round(np.percentile(times[5:], [50, 95]), 3),
            flush=True,
        )
    (OUT / "cases.txt").write_text(
        "".join(name + "\n" for name, _, _ in cases), encoding="utf8"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--weights", type=Path, default=WEIGHTS)
    parser.add_argument("--final", action="store_true")
    args = parser.parse_args()
    compare(args.weights, args.final)
