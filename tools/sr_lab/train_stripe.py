"""Calibrate a display prefilter with known stripe offsets on unpaired thermal images."""

import time

import cv2
import numpy as np
import torch
from frames5 import OUT
from stripe import Stripe


def scenes():
    files = sorted((OUT / "train").glob("*.png"))
    if len(files) != 384:
        raise ValueError("Missing training frames")
    rng = np.random.default_rng(7534)
    for path in files:
        im = cv2.imread(str(path), 0).astype("f") / 255
        for _ in range(12):
            w = min(int(rng.integers(220, 457)), im.shape[1], im.shape[0] * 4 // 3)
            h = w * 3 // 4
            y, x = rng.integers(0, np.array(im.shape) - [h, w] + 1)
            a = cv2.resize(
                im[y : y + h, x : x + w], (360, 270), interpolation=cv2.INTER_AREA
            )
            yield cv2.resize(
                cv2.GaussianBlur(a, (0, 0), rng.uniform(0.38, 1.84)),
                (120, 90),
                interpolation=cv2.INTER_AREA,
            )


def train():
    torch.manual_seed(838)
    start = time.monotonic()
    steps = 12000
    model = Stripe().to("cuda", memory_format=torch.channels_last)
    opt = torch.optim.AdamW(model.parameters(), lr=0.0015, fused=True)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.00003)
    data = torch.tensor(np.stack(list(scenes())), device="cuda")[:, None]
    print(data.shape, flush=True)
    for i in range(1, steps + 1):
        x = data[torch.randint(len(data), (16,), device="cuda")]
        if i % 2:
            x = x.transpose(2, 3)
        if i % 4 < 2:
            x = x.flip(2)
        if i % 8 < 4:
            x = 1 - x
        if i % 3 == 0:
            x = x[:, :, :48, :48]
        r, c, gain, n, off, jitter, edge, d = torch.rand(
            16, 8, 1, 1, device="cuda"
        ).chunk(8, 1)
        x = (x - x.mean((2, 3), keepdim=True)) * (0.6 + gain * 1.35) + 0.2 + 0.6 * off
        if i % 2:
            y = torch.linspace(0, 1, x.shape[2], device="cuda")[:, None]
            x = x + (torch.abs(y - edge) < 0.025) * (d - 0.5) * 0.24
        n = 0.004 + 0.027 * n
        bias = torch.randn_like(x[:, :, :, 0:1]) * (r - 0.15).relu()
        bias = bias + torch.randn_like(x[:, :, 0:1, :]) * (c - 0.15).relu()
        bias = (bias - bias.mean((2, 3), keepdim=True)) * (n * 0.53 + 0.0015)
        a = (x + n * torch.randn_like(x) + bias).clamp(0, 1)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            res = model(a, n * (0.84 + jitter * 0.32))
        e = (res - bias) * 200
        loss = e.square().mean() + 0.10 * e.abs().mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.6)
        opt.step()
        schedule.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError(i)
        if i % 4000 == 0:
            torch.save(model.state_dict(), OUT / f"stripe_{i}.pth")


if __name__ == "__main__":
    train()
