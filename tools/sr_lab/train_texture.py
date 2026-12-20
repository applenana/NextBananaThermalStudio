"""Optional texture fine-tuning, independent of the frozen automatic model."""

import time

import cv2
import numpy as np
import torch
from thermal_sr import ThermalSR
from torch.nn import functional as F
from train_real import targets
from vivid import ROOT


def texture_pairs():
    rng = np.random.default_rng(2176)
    for t in targets(rng, True):
        if rng.random() < 0.35:
            t = cv2.GaussianBlur(t, (0, 0), rng.uniform(0.45, 1.15))
        if rng.random() < 0.52:
            lines = np.zeros((96, 96), "f")
            for _ in range(int(rng.integers(1, 6))):
                start = rng.integers(-16, 110, 2)
                direction = rng.integers(-100, 101, 2)
                width = int(rng.choice([1, 1, 2, 3]))
                spacing = int(rng.integers(5, 15))
                for _ in range(int(rng.integers(1, 5))):
                    cv2.line(
                        lines,
                        tuple(start),
                        tuple(start + direction),
                        float(rng.uniform(-0.24, 0.24)),
                        width,
                    )
                    start[1] += spacing
            t = (t + cv2.GaussianBlur(lines, (0, 0), rng.uniform(0.45, 0.95))).clip(
                0, 1
            )
        if rng.random() < 0.4:
            t = (
                t
                + cv2.GaussianBlur(
                    rng.normal(0, 0.09, (96, 96)).astype("f"),
                    (0, 0),
                    rng.uniform(0.65, 2.4),
                )
            ).clip(0, 1)
        s = rng.uniform(0.5, 1.75) if rng.random() < 0.85 else 0.0
        n = rng.uniform(0.002, 0.026) if rng.random() < 0.9 else 0.0
        low = cv2.resize(
            cv2.GaussianBlur(t, (0, 0), s) if s else t,
            (32, 32),
            interpolation=cv2.INTER_AREA,
        )
        low += rng.normal(0, n, low.shape)
        low += rng.normal(0, n * 0.15, (1, 32))
        low += rng.normal(0, n * 0.15, (32, 1))
        yield low.clip(0, 1), t, [s, n]


def local_deviation(x):
    avg = F.avg_pool2d(x, 5, 2)
    return (F.avg_pool2d(x.square(), 5, 2) - avg.square()).clamp(min=1e-6).sqrt()


def train():
    start = time.monotonic()
    torch.manual_seed(2176)
    model = ThermalSR()
    model.load_state_dict(
        torch.load(ROOT / "sensor_9600.pth", map_location="cpu", weights_only=True)
    )
    model.to("cuda", memory_format=torch.channels_last)
    opt = torch.optim.AdamW(model.parameters(), lr=0.00014, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, 7200, eta_min=0.000015)
    xs, ys, params = [
        torch.as_tensor(np.array(v, dtype="f"), device="cuda")
        for v in zip(*texture_pairs())
    ]
    for i in range(7200):
        idx = torch.randint(len(xs), (32,), device="cuda")
        x, y = xs[idx, None], ys[idx, None]
        if i % 2:
            x, y = x.transpose(2, 3), y.transpose(2, 3)
        if i % 4 < 2:
            x, y = x.flip(2), y.flip(2)
        if i % 8 < 4:
            x, y = 1 - x, 1 - y
        s, n = params[idx].view(-1, 2, 1, 1).chunk(2, dim=1)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            out = model(x, s, n)[:, :, 9:-9, 9:-9].float()
        target = y[:, :, 9:-9, 9:-9]
        err = out - target
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        texture = (local_deviation(out) - local_deviation(target)).abs().mean()
        loss = err.abs().mean() + 0.45 * grad + 0.75 * texture
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.1)
        opt.step()
        lr.step()
        if (i + 1) % 600 == 0:
            print(i + 1, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError("Training diverged")
    torch.save(model.state_dict(), ROOT / "texture.pth")


if __name__ == "__main__":
    train()
