"""Train a deeper residual thermal model with on-the-fly blur and sensor noise."""

import argparse
import time

import cv2
import numpy as np
import torch
from extra_frames import OUT
from thermal_sr import Residual, ThermalSR
from torch.nn import functional as F
from train_real import targets
from train_texture import local_deviation
from upscale import WEIGHTS


def deep_net():
    model = ThermalSR()
    model.load_state_dict(
        torch.load(WEIGHTS / "texture.pth", weights_only=True, map_location="cpu")
    )
    # The inserted blocks initially compute the identity.
    for _ in range(6):
        layer = Residual(48)
        torch.nn.init.zeros_(layer.conv[-1].weight)
        torch.nn.init.zeros_(layer.conv[-1].bias)
        model.body.insert(7, layer)
    return model


def overlay(t, rng):
    # Rotated pin banks, solder pads, thin curved wires, interrupted lines and point heat sources.
    side = t.shape[0]
    layer = np.zeros_like(t)
    for _ in range(int(rng.integers(1, 4))):
        v = float(rng.choice([-1, 1]) * rng.uniform(0.025, 0.25))
        x, y = rng.integers(0, side, 2).tolist()
        kind = rng.random()
        if kind < 0.34:
            pitch = int(rng.integers(4, 14))
            length = int(rng.integers(3, 18))
            w = int(rng.integers(1, max(2, pitch // 2)))
            for j in range(-4, 5):
                if rng.random() < 0.2:
                    continue
                px = x + j * pitch
                cv2.rectangle(layer, (px, y), (px + w, y + length), v, -1)
        elif kind < 0.72:
            a, b = rng.uniform(-0.45, 0.45, 2)
            u = np.arange(side)
            offset = u - side / 2
            yy = y + a * offset + b * offset**2 / side
            w = int(rng.choice([1, 1, 1, 2, 3]))
            pitch = int(rng.integers(4, 16))
            for j in range(int(rng.integers(1, 5))):
                pts = np.column_stack((u, yy + j * pitch)).round().astype("i")
                cut = int(rng.integers(10, side - 12))
                gap = int(rng.integers(3, 24)) if rng.random() < 0.6 else 0
                for part in (pts[: cut + 1], pts[cut + gap :]):
                    if len(part) > 1:
                        cv2.polylines(layer, [part], False, v, w)
        else:
            for _ in range(int(rng.integers(1, 6))):
                dx, dy = rng.integers(-15, 16, 2).tolist()
                cv2.circle(layer, (x + dx, y + dy), int(rng.integers(1, 5)), v, -1)
    transform = cv2.getRotationMatrix2D((side / 2, side / 2), rng.uniform(0, 180), 1.0)
    layer = cv2.warpAffine(layer, transform, layer.shape)
    return (t + cv2.GaussianBlur(layer, (0, 0), rng.uniform(0.45, 1.25))).clip(0, 1)


def patches(stage):
    rng = np.random.default_rng(412 + stage)
    for i, t in enumerate(targets(rng, True)):
        if stage > 1 and i % 2:
            continue
        if rng.random() < 0.65:
            t = overlay(t, rng)
        yield t
    if stage > 1:
        paths = sorted((OUT / "extra").glob("*.png"))
        if len(paths) != 320:
            raise ValueError("Missing extra training images")
        for p in paths:
            im = cv2.imread(str(p), 0).astype("f") / 255
            for _ in range(90):
                w = int(rng.choice([96, 96, 120, 144, 192]))
                y, x = rng.integers(0, np.array(im.shape) - w + 1)
                t = cv2.resize(
                    im[y : y + w, x : x + w], (96, 96), interpolation=cv2.INTER_AREA
                )
                if rng.random() < 0.3:
                    t = overlay(t, rng)
                yield (
                    (t - t.mean()) * rng.uniform(0.75, 1.8) + rng.uniform(0.17, 0.83)
                ).clip(0, 1)


def degrade(t, jitter=True, noisy=False):
    batch = len(t)
    params = torch.rand((batch, 9, 1, 1), device=t.device)
    blur, noise, angle, clean, quiet, row, col, db, dn = params.chunk(9, dim=1)
    s = (0.45 + blur * 1.35) * (clean > 0.23)
    n = (0.002 + 0.026 * noise**1.35) * (quiet > 0.15)
    if noisy:
        s = 0.65 + blur * 1.12
        n = 0.004 + 0.026 * noise**1.4

    # Independent Gaussian widths on the sensor axes approximate anisotropic optics.
    def kernel(sigma):
        pos = torch.arange(-6, 7, device=t.device)
        return torch.softmax(-0.5 * (pos / sigma.clamp_min(0.03)) ** 2, dim=-1)

    d = (angle - 0.5) * 0.48
    h = kernel(s * (1 + d))
    v = kernel(s * (1 - d)).transpose(2, 3)
    a = F.conv2d(F.pad(t, (6, 6, 6, 6), "reflect").transpose(0, 1), h, groups=batch)
    a = F.conv2d(a, v, groups=batch).transpose(0, 1)
    x = F.avg_pool2d(a, 3)
    x = x + n * (
        torch.randn_like(x)
        + row * 0.24 * torch.randn_like(x[:, :, :, :1])
        + col * 0.24 * torch.randn_like(x[:, :, :1, :])
    )
    if not jitter:
        return x.clamp(0, 1), s, n
    # Train also with slightly mismatched condition estimates.
    return x.clamp(0, 1), s * (0.87 + 0.26 * db), n * (0.86 + 0.28 * dn)


def examples(detail, micro):
    rng = np.random.default_rng(370)
    for t in patches(5):
        if rng.random() < 0.35:
            t = cv2.GaussianBlur(t, (0, 0), rng.uniform(0.45, 1.35))
        if detail and rng.random() < 0.36:
            # Faint details on smooth areas are underrepresented in ordinary scenes.
            t = overlay(t, rng)
        yield t
    if micro:
        from structures import structures

        for _ in range(18500):
            yield structures(rng)


# parent, seed, steps, initial and final LR, checkpoint interval
RUNS = {
    "stage1": (None, 413, 12000, 0.00019, 0.00001, 3000),
    "stage2": ("stage1", 414, 18000, 0.00013, 0.00001, 3000),
    "sharp": ("stage1", 1451, 9000, 0.00014, 0.000005, 9000),
    "restore": ("stage2", 812, 10500, 0.00011, 0.000006, 3500),
    "edge": ("stage2", 812, 10500, 0.00011, 0.000006, 3500),
    "motion": ("restore", 1651, 12000, 0.00016, 0.000007, 3000),
    "micro": ("edge", 812, 14000, 0.00011, 0.000006, 3500),
}


def objective(name, pred, y):
    err = pred - y
    grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
    if name == "sharp":
        return (
            err.abs().mean()
            + 0.33 * grad
            + 3 * err.square().mean()
            + 0.35 * F.avg_pool2d(err, 3).abs().mean()
        )
    if name in ("restore", "motion"):
        return err.abs().mean() + 0.25 * grad + 12 * err.square().mean()
    if name in ("edge", "micro"):
        texture = (local_deviation(pred) - local_deviation(y)).abs().mean()
        band = err - F.avg_pool2d(err, 9, 1, 4, count_include_pad=False)
        loss = (
            err.abs().mean()
            + 0.45 * grad
            + (0.7 if name == "micro" else 1.15) * texture
            + 0.6 * band.abs().mean()
        )
        if name == "micro":
            high = y - F.avg_pool2d(y, 7, 1, 3, count_include_pad=False)
            loss = loss + (0.9 * err.abs() * high.abs().mul(32).clamp(max=1)).mean()
        return loss
    high = y - F.avg_pool2d(y, 7, 1, 3, count_include_pad=False)
    importance = (high.abs() * 25).clamp(0, 1)
    return (
        (err.abs() * (1 + 0.65 * importance)).mean()
        + 0.55 * grad
        + 2 * err.square().mean()
    )


def train(name):
    parent, seed, steps, rate, minimum, interval = RUNS[name]
    torch.manual_seed(seed)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    source = {"motion": 6, "stage1": 1, "stage2": 2, "sharp": 4}
    model = deep_net() if name in ("stage1", "stage2") else ThermalSR(12)
    if parent:
        model.load_state_dict(
            torch.load(OUT / (parent + ".pth"), weights_only=True, map_location="cpu")
        )
    model.to("cuda", memory_format=torch.channels_last)
    opt = torch.optim.AdamW(model.parameters(), lr=rate, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=minimum)
    gen = (
        patches(source[name])
        if name in source
        else examples(name != "restore", name == "micro")
    )
    data = torch.as_tensor(np.stack(list(gen), dtype=np.float32), device="cuda")[
        :, None
    ]
    print("patches", len(data), "secs", time.monotonic() - start, flush=True)
    zero = torch.zeros(1, device="cuda")
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (24,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        if name == "sharp":
            if i % 3 == 0:
                t = F.avg_pool2d(t, 3, 1, 1, count_include_pad=False)
            x, s, n = F.avg_pool2d(t, 3), zero, zero
        elif name == "motion":
            from motion import streak

            x, s, n = streak(t)
        else:
            x, s, n = degrade(t, noisy=name not in source)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = model(x, s, n)[:, :, 12:-12, 12:-12].float()
        loss = objective(name, pred, t[:, :, 12:-12, 12:-12])
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.15)
        opt.step()
        lr.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError("Training diverged")
        if i % interval == 0 and i < steps:
            torch.save(model.state_dict(), OUT / f"{name}_{i}.pth")
    torch.save(model.state_dict(), OUT / f"{name}.pth")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("name", choices=RUNS)
    OUT.mkdir(parents=True, exist_ok=True)
    train(parser.parse_args().name)
