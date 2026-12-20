"""Motion and correlated noise for a dedicated handheld photo mode."""

import torch
from torch.nn import functional as F


def streak(t):
    n = len(t)
    r = torch.rand(n, 5, 1, 1, device=t.device)
    angle, length, thick, smooth, amp = r.chunk(5, dim=1)
    # Randomly oriented line spread. Include exact pixel-axis and diagonal motion.
    angle = torch.where(angle < 0.5, (angle * 8).floor() / 4, angle * 2 - 1) * torch.pi
    dx, dy = angle.cos(), angle.sin()
    u = torch.arange(-6, 7, device=t.device, dtype=t.dtype)
    x, y = u, u[:, None]
    radius = 1.7 + length * 3.5
    along = (x * dx + y * dy).abs()
    across = x * dy - y * dx
    k = torch.exp(-0.5 * (across / (0.18 + 0.62 * thick)).square()) * (
        radius + 0.55 - along
    ).clamp(0, 1)
    k = k / k.sum((2, 3), keepdim=True)
    blurred = F.conv2d(
        F.pad(t, (6,) * 4, "reflect").transpose(0, 1), k, groups=n
    ).transpose(0, 1)
    a = F.avg_pool2d(blurred, 3)
    noise = torch.randn_like(a)
    soft = F.avg_pool2d(noise, 3, 1, 1, count_include_pad=False)
    # Trade independent noise for local correlations at fixed noise energy.
    mixed = noise * (1 - smooth) + soft * smooth * 2.3
    mixed = mixed / mixed.std((2, 3), keepdim=True)
    low = a + mixed * (0.002 + 0.014 * amp)
    return low.clamp(0, 1), a.new_tensor(1.3), a.new_tensor(0.009)
