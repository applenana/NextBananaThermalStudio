"""Differentiate close point-like sources from solid continuous shapes."""

import time
from pathlib import Path

import numpy as np
import torch
from thermal_sr import ThermalSR
from torch.nn import functional as F
from train_deep import degrade
from train_texture import local_deviation
from train_trace import scenes
from upscale import WEIGHTS

OUT = Path("build/sr5")


def objects(count, device, guard=False):
    rand = torch.rand(17, count, 4, 4, 1, 1, device=device)
    (
        cx,
        cy,
        theta,
        radius,
        gap,
        peak,
        second,
        kind,
        sign,
        aspect,
        offset,
        bg,
        level,
        angle,
        width,
        taper,
        density,
    ) = rand
    axis = torch.arange(24, device=device) - 11.5
    x = axis - 6 * (cx - 0.5)
    y = axis[:, None] - 6 * (cy - 0.5)
    t = theta * torch.pi
    u = x * t.cos() + y * t.sin()
    v = y * t.cos() - x * t.sin()
    d = 1.69 + 3.65 * gap**2
    s = 0.86 + 0.74 * radius
    amp = (0.095 + 0.31 * peak) * (density > 0.1) * torch.sign(sign - 0.5)
    first = torch.exp(-0.5 * ((u + d) ** 2 + v.square()) / s.square())
    last = torch.exp(
        -0.5
        * ((u - d) ** 2 + (v - (offset - 0.5) * 0.7).square())
        / (s * (0.90 + 0.20 * width)).square()
    )
    pair = first + last * (0.7 + 0.35 * second)
    # Negative examples include a continuum of elongated and blunt shapes.
    w = s * (1 + aspect * 1.94 * (kind > 0.09))
    ellipse = torch.exp(-0.5 * ((u / w).square() + (v / s).square()))
    bar = torch.exp(
        -0.5 * (((u.abs() - 0.73 * d).relu() / s).square() + (v / s).square())
    )
    solo = torch.lerp(ellipse, bar, (angle**3) * (kind > 0.10)) * (
        1 + 0.075 * taper * u
    ).clamp(0.7, 1.3)
    if guard:
        # Deliberately overlap the second moments of the competing shapes.
        length = (s.square() + d.clamp(max=3.3).square()).sqrt()
        long = torch.exp(-0.5 * ((u / length).square() + (v / s).square()))
        solo = torch.where(kind < 0.36, long, solo)
    z = torch.where(kind < (0.56 if guard else 0.33), solo, pair) * amp
    z = z.transpose(2, 3).reshape(count, 1, 96, 96)
    variation = F.interpolate(
        bg[..., 0, 0].unsqueeze(1) - 0.5,
        scale_factor=24,
        mode="bicubic",
        align_corners=False,
    )
    return 0.5 + z + variation * 0.10 * level[:, 0, 0, None]


def penalty(pred, y):
    # Match both signs of curvature. Over-sharpened ridges and filled valleys incur error.
    err = pred - y
    avg = F.avg_pool2d(y, 9, 1, 4, count_include_pad=False)
    band = err - F.avg_pool2d(err, 5, 1, 2, count_include_pad=False)
    weight = 1 + 1.7 * ((y - avg).abs() * 15).clamp(0, 1)
    first = sum(err.diff(dim=i).abs().mean() for i in (2, 3))
    third = err[:, :, 2:-2, 2:-2]
    xx = err[:, :, 2:-2, :-4] + err[:, :, 2:-2, 4:] - 2 * third
    yy = err[:, :, :-4, 2:-2] + err[:, :, 4:, 2:-2] - 2 * third
    texture = (local_deviation(pred) - local_deviation(y)).abs().mean()
    return (
        (weight * (err.abs() + 0.45 * band.abs() + 2 * err.square())).mean()
        + 0.36 * first
        + 0.26 * (xx.abs() + yy.abs()).mean()
        + 0.62 * texture
    )


def train(guard=False):
    OUT.mkdir(parents=True, exist_ok=True)
    torch.manual_seed(762 if guard else 760)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    model = ThermalSR(12)
    model.load_state_dict(
        torch.load(
            OUT / "peaks_9000.pth" if guard else WEIGHTS / "spots.pth",
            map_location="cpu",
            weights_only=True,
        )
    )
    model.to("cuda", memory_format=torch.channels_last)
    steps = 10000 if guard else 18000
    opt = torch.optim.AdamW(model.parameters(), lr=0.000122, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000004)
    data = torch.as_tensor(
        np.stack(list(scenes(np.random.default_rng(2415))), dtype=np.float32)[
            :, 24:-24, 24:-24
        ].copy(),
        device="cuda",
    )[:, None]
    print(len(data), time.monotonic() - start, flush=True)
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (24,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        z = objects(18, "cuda", guard)
        z[:6] += t[:6] - 0.5
        t = torch.cat([z, t[18:]]).clamp(0, 1)
        x, s, n = degrade(t, noisy=True)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            out = model(x, s, n)[:, :, 12:-12, 12:-12].float()
        loss = penalty(out, t[:, :, 12:-12, 12:-12])
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.15)
        opt.step()
        lr.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError(i)
        if i % (2500 if guard else 4500) == 0:
            prefix = "guard" if guard else "peaks"
            torch.save(model.state_dict(), OUT / f"{prefix}_{i}.pth")


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("--guard", action="store_true")
    train(parser.parse_args().guard)
