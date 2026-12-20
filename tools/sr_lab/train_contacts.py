"""Probe periodic structure versus empty slots and row/column noise."""

import time

import numpy as np
import torch
from frames4 import OUT
from thermal_sr import ThermalSR
from torch.nn import functional as F
from train_deep import degrade
from train_texture import local_deviation
from train_trace import scenes
from upscale import WEIGHTS


def contacts(batch, device):
    grid = torch.arange(96, device=device) - 47.5
    p = torch.rand((batch, 15, 1, 1), device=device)
    (
        angle,
        pitch,
        ratio,
        shift,
        center,
        length,
        soft,
        sign,
        amp,
        extra,
        offset,
        gap,
        bg,
        kind,
        tilt,
    ) = p.chunk(15, 1)
    a = angle * torch.pi
    u = grid * a.cos() + grid[:, None] * a.sin() + (shift - 0.5) * 16
    v = grid[:, None] * a.cos() - grid * a.sin() + (center - 0.5) * 44
    spacing = 4.6 + pitch * 9
    i = torch.round(u / spacing)
    loc = i * spacing
    thickness = spacing * (0.12 + 0.19 * ratio)
    sigma = 0.24 + soft * 0.72
    bank = torch.rand(batch, 2, 31, device=device)
    indices = (i + 15).long().clamp(0, 30).flatten(2)
    missing, scale = (
        bank.gather(2, indices.expand(-1, 2, -1)).view(batch, 2, 96, 96).chunk(2, 1)
    )
    active = (missing > 0.24) & (loc.abs() < 18 + extra * 40)
    d = (v + loc * (tilt - 0.5) * 0.08).abs() - (4 + length * 21)
    side = (u - loc).abs() - thickness
    pins = torch.sigmoid(-d / sigma) * torch.sigmoid(-side / sigma)
    dots = torch.exp(
        -0.5 * (((u - loc) / (thickness * 0.64)).square() + ((d - 5) / 1.55).square())
    )
    color = (amp * 0.27 + 0.05) * torch.sign(sign - 0.5)
    rail = torch.sigmoid((v - 9 - length * 21) / sigma) * (offset - 0.5) * 0.22
    layer = (pins + dots * (kind > 0.55)) * active * (0.8 + 0.35 * scale) * color
    layer += rail * (gap > 0.5)
    return 0.24 + bg * 0.52 + layer


def train():
    start = time.monotonic()
    torch.manual_seed(1854)
    torch.backends.cudnn.allow_tf32 = True
    model = ThermalSR(12)
    model.load_state_dict(
        torch.load(WEIGHTS / "micro.pth", map_location="cpu", weights_only=True)
    )
    model.to("cuda", memory_format=torch.channels_last)
    steps = 12000
    opt = torch.optim.AdamW(model.parameters(), lr=0.00013, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000005)
    data = torch.as_tensor(
        np.stack(list(scenes(np.random.default_rng(922))), dtype=np.float32)[
            :, 24:-24, 24:-24
        ].copy(),
        device="cuda",
    )[:, None]
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (24,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        added = contacts(14, "cuda")
        added[:8] += t[:8] - 0.5
        t = torch.cat([added, t[14:]]).clamp(0, 1)
        x, s, n = degrade(t, noisy=True)
        noise = torch.randn(24, 1, 32, 1, device="cuda") + torch.randn(
            24, 1, 1, 32, device="cuda"
        )
        x = (x + n * torch.rand(24, 1, 1, 1, device="cuda") * 0.45 * noise).clamp(0, 1)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = model(x, s, n)[:, :, 12:-12, 12:-12].float()
        y = t[:, :, 12:-12, 12:-12]
        err = pred - y
        high = y - F.avg_pool2d(y, 7, 1, 3, count_include_pad=False)
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        texture = (local_deviation(pred) - local_deviation(y)).abs().mean()
        loss = (
            (err.abs() * (1 + 0.7 * (high.abs() * 26).clamp(max=1))).mean()
            + 0.45 * grad
            + texture
            + 3 * err.square().mean()
        )
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.15)
        opt.step()
        lr.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError(i)
        if i % 4000 == 0:
            torch.save(model.state_dict(), OUT / f"contacts_{i}.pth")


if __name__ == "__main__":
    train()
