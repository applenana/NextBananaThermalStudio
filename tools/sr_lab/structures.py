"""Low-contrast fine structure training targets, generated without evaluation images."""

import cv2
import numpy as np


def structures(rng):
    smooth = cv2.resize(
        rng.uniform(0.23, 0.74, (3, 3)).astype("f"),
        (96, 96),
        interpolation=cv2.INTER_CUBIC,
    )
    t = smooth * rng.uniform(0, 0.45)
    t = t - t.mean() + rng.uniform(0.25, 0.75)
    layer = np.zeros_like(t)
    kind = rng.random()
    if kind < 0.35:
        for _ in range(int(rng.integers(3, 18))):
            y, x = rng.integers(6, 90, 2)
            for _ in range(int(rng.integers(1, 5))):
                x = int(np.clip(x + rng.integers(-12, 13), 6, 89))
                y = int(np.clip(y + rng.integers(-12, 13), 6, 89))
                u = np.arange(-6, 7)
                a, b = rng.uniform(-0.5, 0.5, 2)
                w = rng.uniform(0.85, 2.3)
                v = rng.uniform(0.07, 0.4) * rng.choice([-1, 1])
                layer[y - 6 : y + 7, x - 6 : x + 7] += v * np.exp(
                    -0.5 * ((u - a) ** 2 + (u[:, None] - b) ** 2) / w**2
                )
    elif kind < 0.75:
        # Curved fine traces with independently varying curvature and endpoints.
        x = np.arange(96)
        y = rng.uniform(-8, 58)
        slope = rng.uniform(-0.75, 0.75)
        for _ in range(int(rng.integers(2, 10))):
            curvature = rng.uniform(-0.6, 0.6)
            yc = y + (x - 48) * slope + curvature * x * (x - 95) / 96
            v = rng.uniform(0.027, 0.12) * rng.choice([-1, 1])
            w = rng.uniform(0.45, 1.5)
            if rng.random() < 0.35:
                v = v * ((x < rng.integers(18, 42)) | (x > rng.integers(48, 76)))
            layer += v * np.exp(-0.5 * ((x[:, None] - yc) / w) ** 2)
            y += rng.uniform(4, 18)
    elif kind < 0.94:
        # Stochastic textures with different short- and long-range correlations.
        for _ in range(3):
            a = rng.normal(0, rng.uniform(0.01, 0.14), t.shape).astype("f")
            layer += cv2.GaussianBlur(
                a, (0, 0), rng.uniform(0.5, 2.8), sigmaY=rng.uniform(0.5, 2.8)
            )
    return (t + layer).clip(0, 1)
