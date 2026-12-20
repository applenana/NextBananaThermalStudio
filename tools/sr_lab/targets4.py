"""Two-dimensional peak search with cold, hot, blank, single and elongated controls."""

import cv2
import numpy as np
from bench import resize


def target(rng):
    ref = np.full((270, 360), 0.5, "f")
    classes = np.tile(np.array([0, 1, 2, 4, 5, 6, 7, 8, 10]), 8)
    rng.shuffle(classes)
    coords = []
    yy, xx = np.mgrid[-12:13, -12:13]
    for label, (r, c) in zip(classes, np.ndindex(8, 9)):
        x = 20 + 40 * c + int(rng.integers(-3, 4))
        y = 19 + 33 * r + int(rng.integers(-3, 4))
        a = rng.uniform(0, np.pi)
        dx, dy = np.cos(a), np.sin(a)
        shift = rng.uniform(-0.5, 0.5, 2)
        u = (xx - shift[0]) * dx + (yy - shift[1]) * dy
        v = (yy - shift[1]) * dx - (xx - shift[0]) * dy
        width = rng.uniform(0.96, 1.45)
        amp = rng.uniform(0.18, 0.37)
        sign = rng.choice([-1, 1])
        if label == 2:
            z = np.exp(-0.5 * ((u / rng.uniform(2.1, 3.5)) ** 2 + (v / width) ** 2))
        elif label == 0:
            z = 0
        elif label == 1:
            z = np.exp(-0.5 * (u * u + v * v) / width**2)
        else:
            z = np.exp(-0.5 * ((u - label * 0.5) ** 2 + v * v) / width**2)
            z += rng.uniform(0.78, 1.0) * np.exp(
                -0.5 * ((u + label * 0.5) ** 2 + v * v) / width**2
            )
        ref[y - 12 : y + 13, x - 12 : x + 13] += sign * amp * z
        coords.append((x, y, sign, dx, dy, *shift))
    return ref, classes, np.array(coords)


def evaluate(y, classes, coords):
    # Find both peaks without knowing the angle or separation. Match their locations afterwards.
    x0, y0, sign, dx, dy, sx, sy = coords.T
    u = np.arange(-10, 11)
    patches = (
        y[y0.astype(int)[:, None, None] + u[:, None], x0.astype(int)[:, None, None] + u]
        - 0.5
    ) * sign[:, None, None]
    peaks = patches == cv2.dilate(
        patches.reshape(-1, 21), np.ones((3, 3), "u1")
    ).reshape(patches.shape)
    peaks[:, [0, -1], :] = False
    peaks[:, :, [0, -1]] = False
    strength = np.where(peaks, patches, -1).reshape(len(classes), -1)
    # A locally clipped maximum can span multiple pixels. Suppress its
    # neighbours before finding the second maximum, identically for all models.
    first = strength.argmax(1)
    py, px = np.divmod(first, 21)
    iy, ix = np.divmod(np.arange(441), 21)
    near = (px[:, None] - ix) ** 2 + (py[:, None] - iy) ** 2 < 9
    second = np.where(near, -1, strength).argmax(1)
    ids = np.column_stack([second, first])
    ys, xs = np.divmod(ids, 21)
    # Strong enough peaks at least 3 pixels apart, with a trough in between.
    levels = np.take_along_axis(strength, ids, axis=1)
    t = np.linspace(0.35, 0.65, 5)[None, :]
    x = xs[:, :1] * (1 - t) + xs[:, 1:] * t
    h = ys[:, :1] * (1 - t) + ys[:, 1:] * t + 21 * np.arange(len(classes))[:, None]
    trough = cv2.remap(
        patches.reshape(-1, 21).astype("f"),
        x.astype("f"),
        h.astype("f"),
        cv2.INTER_LINEAR,
    ).min(1)
    resolved = (
        (levels[:, 0] > 0.045)
        & (trough < levels[:, 0] * 0.85)
        & (np.diff(xs, axis=1)[:, 0] ** 2 + np.diff(ys, axis=1)[:, 0] ** 2 >= 9)
    )
    locations = np.column_stack((dx, dy)) * classes[:, None] / 2
    detected = np.stack([xs - 10 - sx[:, None], ys - 10 - sy[:, None]], axis=-1)
    match = np.stack([-locations, locations], axis=1)
    ok = (
        np.min(
            [
                np.linalg.norm(detected - c, axis=-1).max(1)
                for c in [match, match[:, ::-1]]
            ],
            axis=0,
        )
        <= 1.75
    )
    return [
        100 * np.mean((levels[:, 1] > 0.045)[classes == 0]),
        100 * np.mean(resolved[classes == 1]),
        100 * np.mean(resolved[classes == 2]),
    ] + [100 * np.mean((resolved & ok)[classes == k]) for k in (4, 5, 6, 7, 8, 10)]


def trial(models, repeats=40, seed=762):
    rng = np.random.default_rng(seed)
    for amp in [0.008, 0.018]:
        results = {name: [] for name in models}
        for _ in range(repeats):
            ref, labels, coords = target(rng)
            x = resize(cv2.GaussianBlur(ref, (0, 0), rng.uniform(0.92, 1.53)))
            x += rng.normal(0, amp, x.shape)
            for key, model in models.items():
                y = model(x) if model else ref
                results[key].append(evaluate(y, labels, coords))
        for key, v in results.items():
            print(amp, key, np.round(np.mean(v, axis=0), 2), flush=True)


if __name__ == "__main__":
    import torch
    from bench import cubic
    from deep_sr import DeepSR
    from frames4 import OUT
    from points import run
    from refined_sr import RefinedSR
    from upscale import WEIGHTS

    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    old = DeepSR(WEIGHTS, "cuda")
    new = RefinedSR(WEIGHTS, "cuda")
    methods = {
        "cubic": cubic,
        "deep": old,
        "focus": lambda x: old(x, "focus"),
        "resolve": new,
        "fine": lambda x: new(x, "fine"),
    }
    run(methods, root=OUT)
    print("2D hit percentages: blank single ellipse 4 5 6 7 8 10")
    trial({"reference": None, **methods}, repeats=100, seed=51953)
