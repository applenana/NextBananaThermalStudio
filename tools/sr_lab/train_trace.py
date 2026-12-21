"""Broaden the field of view while training on long low-contrast interrupted traces."""

import time

import cv2
import numpy as np
import torch
from frames4 import OUT, PREVIOUS
from thermal_sr import extended
from torch.nn import functional as F
from train_deep import degrade
from train_texture import local_deviation
from upscale import WEIGHTS
from vivid import ROOT


def scenes(rng, extra=()):
    for folder in (ROOT / "m3fd", PREVIOUS / "extra", OUT / "train", *extra):
        for p in sorted(folder.glob("*.png")):
            im = cv2.imread(str(p), 0).astype("f") / 255
            for _ in range(22):
                w = min(min(im.shape), int(rng.choice([144, 144, 180, 216, 288])))
                y, x = rng.integers(0, np.array(im.shape) - w + 1)
                t = cv2.resize(
                    im[y : y + w, x : x + w], (144, 144), interpolation=cv2.INTER_AREA
                )
                yield (
                    (t - t.mean()) * rng.uniform(0.7, 1.55) + rng.uniform(0.2, 0.8)
                ).clip(0, 1)


def lines(batch, device):
    grid = torch.linspace(-71.5, 71.5, 144, device=device)
    r = torch.rand((batch, 10, 1, 1), device=device)
    angle, curve, tilt, width, spacing, start, signal, bend, cut, span = r.chunk(10, 1)
    a = angle * torch.pi
    u = grid * a.cos() + grid[:, None] * a.sin()
    v = grid[:, None] * a.cos() - grid * a.sin()
    slope = (tilt - 0.5) * 0.08
    f = v + (curve - 0.5) * u.square() / 230 + (bend - 0.5) * 3 * torch.sin(u * 0.071)
    # Random numbers of lines and random signs, with breaks that can differ across lines.
    idx = torch.arange(7, device=device).view(1, -1, 1, 1)
    z = torch.rand((batch, 7, 1, 1), device=device)
    dist = f - (start - 0.5) * 66 - (idx - 3) * (5 + 11 * spacing + slope * u)
    active = (u - (cut - 0.5) * 100 - (z - 0.5) * 26).abs() > (span - 0.38).relu() * 37
    mask = (z > 0.27) * active
    layer = (
        torch.exp(-0.5 * (dist / (0.5 + width * 1.12)) ** 2) * mask * (0.58 + z * 0.68)
    ).sum(1, keepdim=True)
    return layer * (signal - 0.5) * 0.29


def train():
    torch.manual_seed(314)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    model = extended(WEIGHTS / "micro.pth").to(
        "cuda", memory_format=torch.channels_last
    )
    steps = 13500
    opt = torch.optim.AdamW(model.parameters(), lr=0.000107, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000005)
    data = torch.tensor(
        np.stack(list(scenes(np.random.default_rng(514))), dtype="f"), device="cuda"
    )[:, None]
    print(len(data), time.monotonic() - start, flush=True)
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (12,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        flat = F.interpolate(
            torch.rand((4, 1, 4, 4), device="cuda"),
            size=144,
            mode="bicubic",
            align_corners=False,
        )
        t[:4] = 0.45 + flat * 0.11
        t[:8] += lines(8, "cuda")
        t = t.clamp(0, 1)
        x, s, n = degrade(t, noisy=True)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = model(x, s, n)[:, :, 21:-21, 21:-21].float()
        y = t[:, :, 21:-21, 21:-21]
        err = pred - y
        high = y - F.avg_pool2d(y, 9, 1, 4, count_include_pad=False)
        weight = 1 + 1.2 * (high.abs() * 30).clamp(max=1)
        tex = (local_deviation(pred) - local_deviation(y)).abs().mean()
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        loss = (
            ((err.abs() + 4 * err.square()) * weight).mean() + 0.55 * grad + 0.55 * tex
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
        if i % 4500 == 0:
            torch.save(model.state_dict(), OUT / f"trace_{i}.pth")


if __name__ == "__main__":
    train()
