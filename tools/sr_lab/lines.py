"""Check faint line contrast and spurious responses on blank regions."""

import cv2
import numpy as np
import torch
from bench import resize
from thermal_sr import AdaptiveSR
from upscale import WEIGHTS, Upscaler, project


def line_target():
    # 8 separate interrupted oblique tracks. The blank lower band contains no lines.
    y, x = np.indices((270, 360))
    target = np.full(x.shape, 0.35, "f")
    active = ((x > 40) & (x < 142)) | ((x > 204) & (x < 319))
    for i in range(8):
        dy = y - (17 + 22 * i + 0.086 * x)
        target += np.where(
            active,
            (0.065 + 0.02 * (i % 4))
            * np.exp(-0.5 * (dy / (0.85 if i < 4 else 1.45)) ** 2),
            0,
        )
    return target


def line_scores(y, ref):
    core = ref > 0.4
    gap = y[38:183, 154:192] - 0.35
    blank = y[220:250, 20:-20] - 0.35
    return [
        100 * np.mean(y[core] - 0.35) / np.mean(ref[core] - 0.35),
        255 * np.mean(np.abs(gap)),
        255 * np.std(blank),
        255 * np.sqrt(np.mean((y - ref) ** 2)),
    ]


def main():
    torch.backends.cudnn.allow_tf32 = False
    torch.set_num_threads(4)
    sr = AdaptiveSR(WEIGHTS, "cuda")
    tex = AdaptiveSR(WEIGHTS, "cuda", "texture")
    old = Upscaler("detail", "cuda")
    methods = {
        "previous": lambda x: project(x, old(x)),
        "auto": sr,
        "crisp": lambda x: sr(x, "crisp"),
        "texture": tex,
    }
    ref = line_target()
    for amplitude in [0.008, 0.018]:
        rng = np.random.default_rng(677)
        base = resize(cv2.GaussianBlur(ref, (0, 0), 1.2))
        frames = [
            (base + rng.normal(0, amplitude, base.shape)).astype("f") for _ in range(24)
        ]
        for name, model in methods.items():
            rows = [line_scores(model(x), ref) for x in frames]
            print(amplitude, name, np.round(np.mean(rows, 0), 3))


if __name__ == "__main__":
    main()
