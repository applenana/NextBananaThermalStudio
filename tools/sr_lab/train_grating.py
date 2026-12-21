"""Mixed regular and broken stripe patterns with random sub-pixel sampling phase."""

import torch
from torch.nn import functional as F


def patterns(t):
    b = len(t)
    p = torch.rand((b, 16, 1, 1), device=t.device)
    a, h, v, r, w, z, q, m, j, contrast, level, blur, k, tilt, breaks, side = p.chunk(
        16, 1
    )
    axis = torch.arange(144, device=t.device) - 71.5
    angle = torch.where(a < 0.38, 0.0, torch.where(a < 0.66, 1.57079633, a * 9))
    u = axis * angle.cos() + axis[:, None] * angle.sin() + (h - 0.5) * 30
    v = axis[:, None] * angle.cos() - axis * angle.sin() + (v - 0.5) * 34
    period = 3.55 + 14 * r**1.45
    period = torch.where(q < 0.42, period, period.round())
    width = period * torch.where(w < 0.45, 0.5, 0.14 + 0.6 * z)
    u = u + (tilt - 0.65).relu() * v * 0.13
    idx = (u / period).round()
    mask = (u - idx * period).abs() < width * 0.5
    mask &= idx.abs() < 1 + 5 * j
    mask &= v.abs() < 10 + 52 * m
    mask &= (idx != (side * 7 - 3).round()) | (breaks > 0.42) | (v.abs() > 20 * breaks)
    f = torch.arange(-3, 4, device=t.device)
    kernel = torch.exp(
        -0.5 * (f.square() + f[:, None].square()) / (0.32 + 0.75 * blur).square()
    )
    kernel = kernel / kernel.sum((2, 3), keepdim=True)
    y = F.conv2d(mask.float().transpose(0, 1), kernel, padding=3, groups=b).transpose(
        0, 1
    )
    background = torch.where(k < 0.55, t, 0.23 + 0.54 * level)
    return background + (y - 0.5) * (0.25 + 1.24 * (contrast - 0.5).abs()) * torch.sign(
        contrast - 0.5
    )


if __name__ == "__main__":
    from train_wide import train

    train(clean=True, grating=patterns)
