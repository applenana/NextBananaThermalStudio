"""Fine-tune against close heat sources and extended look-alikes."""

import time
from pathlib import Path

import numpy as np
import torch
from thermal_sr import ThermalSR
from torch.nn import functional as F
from train_deep import degrade, patches
from train_texture import local_deviation
from upscale import WEIGHTS

OUT = Path("build/sr4")


def emitters(batch, device):
    # 4x4 cells with jittered subpixel centres and no fixed orientation.
    r = torch.rand(16, batch, 4, 4, 1, 1, device=device)
    (
        cx,
        cy,
        angle,
        width,
        dist,
        peak,
        ratio,
        single,
        blank,
        elong,
        sign,
        shape,
        offset,
        bias,
        aspect,
        fall,
    ) = r
    p = torch.arange(24, device=device) - 11.5
    x = p - (cx - 0.5) * 7
    y = p[:, None] - (cy - 0.5) * 7
    a = angle * torch.pi
    u = x * a.cos() + y * a.sin()
    v = y * a.cos() - x * a.sin()
    s = 0.83 + 0.94 * width
    d = 1.6 + 4.5 * dist**1.45
    h = (0.065 + 0.39 * peak) * (blank > 0.13) * torch.sign(sign - 0.5)
    # Include continuous ellipses and short bars so splitting everything is penalized.
    w = s * (1 + (elong > 0.48) * aspect * 2.1)
    one = torch.exp(-0.5 * ((u / w).square() + (v / s).square()))
    bar = torch.exp(
        -0.5 * (((u.abs() - d * 0.8).relu() / s).square() + (v / s).square())
    )
    first = torch.exp(-0.5 * (((u + d) / s).square() + (v / s).square()))
    second = torch.exp(
        -0.5 * (((u - d) / s).square() + ((v - (offset - 0.5) * 1.2) / s).square())
    )
    pair = first + second * (0.62 + 0.48 * ratio)
    patch = torch.where(single < 0.35, torch.where(shape > 0.8, bar, one), pair) * h
    layer = patch.transpose(2, 3).reshape(batch, 1, 96, 96)
    background = F.interpolate(
        bias[..., 0, 0].unsqueeze(1) - 0.5,
        scale_factor=24,
        mode="bicubic",
        align_corners=False,
    )
    return layer + background * 0.12 * fall[:, 0, 0, None] + 0.5


def train():
    OUT.mkdir(parents=True, exist_ok=True)
    start = time.monotonic()
    torch.manual_seed(1183)
    torch.backends.cudnn.allow_tf32 = True
    model = ThermalSR(12)
    model.load_state_dict(
        torch.load(WEIGHTS / "micro.pth", weights_only=True, map_location="cpu")
    )
    model.to("cuda", memory_format=torch.channels_last)
    steps = 16000
    opt = torch.optim.AdamW(model.parameters(), lr=0.000135, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000006)
    data = torch.as_tensor(np.stack(list(patches(8)), dtype=np.float32), device="cuda")[
        :, None
    ]
    print(len(data), time.monotonic() - start, flush=True)
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (24,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        hot = emitters(14, "cuda")
        hot[:5] += t[:5] - 0.5
        t = torch.cat([hot, t[14:]]).clamp(0, 1)
        x, s, n = degrade(t, noisy=True)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = model(x, s, n)[:, :, 12:-12, 12:-12].float()
        y = t[:, :, 12:-12, 12:-12]
        err = pred - y
        band = err - F.avg_pool2d(err, 7, 1, 3, count_include_pad=False)
        high = y - F.avg_pool2d(y, 7, 1, 3, count_include_pad=False)
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        tex = (local_deviation(pred) - local_deviation(y)).abs().mean()
        # Penalize intensity errors on peaks, cold holes and inter-peak valleys.
        weight = 1 + 1.8 * (high.abs() * 18).clamp(max=1)
        loss = (
            ((err.abs() + 0.52 * band.abs() + 2 * err.square()) * weight).mean()
            + 0.6 * grad
            + 0.62 * tex
        )
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.15)
        opt.step()
        lr.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError("Training diverged")
        if i % 4000 == 0:
            torch.save(model.state_dict(), OUT / f"spots_{i}.pth")


if __name__ == "__main__":
    train()
