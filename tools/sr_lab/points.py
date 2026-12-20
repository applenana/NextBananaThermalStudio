"""Is a pair resolved, and how often does a single point turn into a pair?"""

import cv2
import numpy as np
import torch
from bench import cubic, resize
from deep_sr import DeepSR
from extra_frames import OUT
from lines import line_scores, line_target
from thermal_sr import AdaptiveSR
from upscale import WEIGHTS


def points(rng):
    ref = np.full((270, 360), 0.35, "f")
    targets = []
    for row, col in np.ndindex(6, 8):
        x = 22 + 45 * col + int(rng.integers(-3, 4))
        y = 22 + 45 * row + int(rng.integers(-3, 4))
        space = [0, 0, 4, 5, 6, 7, 8, 10][col]
        angle = rng.uniform(0, np.pi)
        dx, dy = np.cos(angle), np.sin(angle)
        v = rng.uniform(0.12, 0.35)
        yy, xx = np.mgrid[-12:13, -12:13]
        patch = ref[y - 12 : y + 13, x - 12 : x + 13]
        for t in [-space / 2, space / 2] if space else [0]:
            patch += v * np.exp(
                -0.5 * ((xx - dx * t) ** 2 + (yy - dy * t) ** 2) / 1.25**2
            )
        targets.append((x, y, dx, dy, space, v))
    return ref, targets


def point_scores(image, targets):
    # Subpixel profile through both known centres. Require two distinct maxima,
    # plausible amplitudes and at least a 15% dip between them.
    x, y, dx, dy, space, amp = np.array(targets, dtype="f").T
    t = np.linspace(-8, 8, 65, dtype="f")[None, :]
    intensity = (
        cv2.remap(
            image,
            x[:, None] + t * dx[:, None],
            y[:, None] + t * dy[:, None],
            cv2.INTER_LINEAR,
        )
        - 0.35
    )
    centre = 32
    left = intensity[:, :centre].argmax(1)
    right = intensity[:, centre + 1 :].argmax(1) + centre + 1
    low = np.min(np.take_along_axis(intensity, np.stack([left, right], axis=1), 1), 1)
    valid = (low > 0.22 * amp) & (intensity[:, centre] < 0.85 * low)
    valid &= (np.abs((centre - left) / 4 - space / 2) <= 1.5) | (space == 0)
    valid &= (np.abs((right - centre) / 4 - space / 2) <= 1.5) | (space == 0)
    return [100 * valid[space == i].mean() for i in np.unique(space)]


def sheet(models, frames, target, root=OUT):
    rows = []
    for name, model in [("Input", None), *models.items(), ("Reference", None)]:
        cells = []
        for i, (x, ref) in enumerate(frames):
            if model is not None:
                y = model(x)
            elif name == "Reference":
                y = ref
            else:
                y = cv2.resize(x, ref.shape[::-1], interpolation=cv2.INTER_NEAREST)
            # Same display window across every method, different on the two targets.
            crop = y[:120] if i else y[10:130]
            gray = np.uint8(
                np.rint(255 * np.clip((crop - 0.30) / (0.38 if i else 0.20), 0, 1))
            )
            cells.append(gray)
        image = cv2.copyMakeBorder(
            np.hstack(cells), 0, 4, 112, 0, cv2.BORDER_CONSTANT, value=20
        )
        cv2.putText(
            image, name, (8, 65), cv2.FONT_HERSHEY_SIMPLEX, 0.56, 240, 1, cv2.LINE_AA
        )
        rows.append(image)
    root.mkdir(parents=True, exist_ok=True)
    if not cv2.imwrite(str(root / target), np.vstack(rows)):
        raise OSError(target)


def run(models, repeat=24, root=OUT):
    rng = np.random.default_rng(942)
    for amplitude in [0.008, 0.018]:
        noise = np.random.default_rng(677)
        ref = line_target()
        base = resize(cv2.GaussianBlur(ref, (0, 0), 1.2))
        frames = [
            (base + noise.normal(0, amplitude, base.shape)).astype("f")
            for _ in range(repeat)
        ]
        pairs = []
        for _ in range(repeat):
            target, coords = points(rng)
            a = resize(cv2.GaussianBlur(target, (0, 0), 1.2))
            a += rng.normal(0, amplitude, a.shape)
            pairs.append((a, coords))
        sheet(models, [(frames[0], ref), (a, target)], f"targets_{amplitude}.png", root)
        for name, model in models.items():
            rows = [line_scores(model(x), ref) for x in frames]
            stats = [point_scores(model(a), coords) for a, coords in pairs]
            print(
                amplitude,
                name,
                np.round(np.mean(rows, 0), 3),
                np.round(np.mean(stats, 0), 1),
                flush=True,
            )


if __name__ == "__main__":
    torch.backends.cudnn.allow_tf32 = False
    torch.set_num_threads(4)
    sr = AdaptiveSR(WEIGHTS, "cuda")
    deep = DeepSR(WEIGHTS, "cuda")
    run(
        {
            "cubic": cubic,
            "auto": sr,
            "crisp": lambda x: sr(x, "crisp"),
            "texture": AdaptiveSR(WEIGHTS, "cuda", "texture"),
            "deep": deep,
            "focus": lambda x: deep(x, "focus"),
        }
    )
