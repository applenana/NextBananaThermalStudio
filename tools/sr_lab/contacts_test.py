"""Irregular pitch and empty slots on noisy contact banks."""

import cv2
import numpy as np
from bench import resize
from frames4 import OUT


def generate(rng):
    target = np.full((270, 360), 0.4, "f")
    rows = []
    for k in range(6):
        center = np.array([90 + 180 * (k % 2), 37 + 74 * (k // 2)])
        pitch = rng.uniform(5.8, 10.5)
        angle = rng.uniform(-0.23, 0.23)
        a = np.array([np.cos(angle), np.sin(angle)])
        b = np.array([-a[1], a[0]])
        amplitude = rng.uniform(0.09, 0.22) * rng.choice([-1, 1])
        missing = set(rng.choice(np.arange(-5, 6), 3, replace=False))
        for j in range(-6, 7):
            c = center + (j * pitch + rng.uniform(-0.35, 0.35)) * a
            length = rng.uniform(9, 15)
            w = pitch * rng.uniform(0.17, 0.26)
            if j not in missing:
                pts = np.array(
                    [
                        c + a * u * w + b * v * length
                        for u, v in [(-1, -1), (1, -1), (1, 1), (-1, 1)]
                    ]
                )
                cv2.fillConvexPoly(
                    target, np.int32(np.round(pts * 16)), 0.4 + amplitude, shift=4
                )
            if -5 <= j <= 5:
                coords = (
                    c
                    + np.array([-0.5, 0, 0.5])[:, None, None] * pitch * a
                    + np.arange(-6, 7)[None, :, None] * b
                )
                rows.append((coords, amplitude, j not in missing))
    target = cv2.GaussianBlur(target, (0, 0), rng.uniform(0.52, 0.97))
    x = resize(cv2.GaussianBlur(target, (0, 0), rng.uniform(1.0, 1.5)))
    x += (
        rng.normal(0, 0.017, x.shape)
        + rng.normal(0, 0.006, (90, 1))
        + rng.normal(0, 0.004, (1, 120))
    )
    return target, x, rows


def measure(image, ref, rows):
    coords, amps, present = zip(*rows)
    x, y = np.asarray(coords, "f").reshape(-1, 13, 2).transpose(2, 0, 1)

    def profile(a):
        left, center, right = (
            cv2.remap(a, x, y, cv2.INTER_LINEAR).mean(1).reshape(-1, 3).T
        )
        return (center - (left + right) / 2) / amps

    active = np.array(present)
    z = profile(image)
    truth = profile(ref)
    return [
        100 * np.mean(z[active]) / np.mean(truth[active]),
        100 * np.mean(z[active] > 0.35),
        100 * np.mean(z[~active] > 0.35),
        255 * np.std(image[235:260, 20:-20]),
        255 * np.sqrt(np.mean((image - ref) ** 2)),
    ]


def report(models, count, seed, save=False, root=OUT):
    rng = np.random.default_rng(seed)
    pairs = [generate(rng) for _ in range(count)]
    sheet = []
    for key, fn in models.items():
        scores = []
        for i, (ref, x, labels) in enumerate(pairs):
            out = fn(x) if fn else ref
            scores.append(measure(out, ref, labels))
            if save and i == 0:
                view = np.uint8(np.clip((out - 0.19) * 560, 0, 255))
                row = cv2.copyMakeBorder(
                    view[:154], 0, 4, 108, 0, cv2.BORDER_CONSTANT, value=22
                )
                sheet.append(
                    cv2.putText(
                        row,
                        key,
                        (7, 80),
                        cv2.FONT_HERSHEY_SIMPLEX,
                        0.54,
                        240,
                        1,
                        cv2.LINE_AA,
                    )
                )
        print(key, np.round(np.mean(scores, axis=0), 3), flush=True)
    if save:
        cv2.imwrite(str(root / "contacts.png"), np.vstack(sheet))


if __name__ == "__main__":
    import torch
    from bench import cubic
    from deep_sr import DeepSR
    from refined_sr import RefinedSR
    from upscale import WEIGHTS

    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    old = DeepSR(WEIGHTS, "cuda")
    new = RefinedSR(WEIGHTS, "cuda")
    models = {
        "Reference": None,
        "cubic": cubic,
        "focus": lambda x: old(x, "focus"),
        "resolve": new,
        "fine": lambda x: new(x, "fine"),
        "board": lambda x: new(x, "board"),
    }
    report(models, 120, 9732, True)
    for d in sorted(OUT.glob("native_*")):
        if not d.is_dir():
            continue
        x = np.load(d / "input.npy")
        y = new(x, "board")
        np.save(d / "board", y)
        if d.name == "native_00000004":
            for key in ["pft_tv_default", "focus", "fine", "resolve", "board"]:
                z = np.load(d / (key + ".npy"))
                print(
                    key,
                    "pins / flat rows",
                    np.round(
                        [
                            z[35:44, :71].mean(0).std() * 255,
                            z[64:100, 270:330].mean(1).std() * 255,
                        ],
                        3,
                    ),
                )
