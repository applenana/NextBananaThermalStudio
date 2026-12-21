"""Estimate coherent sensor line bias using a shared row/column estimator."""

import torch
from torch import nn
from torch.nn import functional as F


class Stripe(nn.Module):
    def __init__(self):
        super().__init__()
        self.features = nn.Sequential(
            nn.Conv2d(4, 24, 3, padding=1),
            nn.SiLU(),
            nn.Conv2d(24, 24, 3, padding=1),
            nn.SiLU(),
            nn.Conv2d(24, 16, 3, padding=1),
        )
        self.context = nn.Sequential(
            nn.Conv1d(16, 32, 5, padding=2),
            nn.SiLU(),
            nn.Conv1d(32, 32, 5, padding=2),
            nn.SiLU(),
            nn.Conv1d(32, 1, 5, padding=2),
        )

    def axis(self, x, noise):
        def delta(w):
            return torch.asinh(
                50
                * (x - F.avg_pool2d(x, (w, 1), 1, (w // 2, 0), count_include_pad=False))
            )

        mid = torch.asinh(50 * (x - F.avg_pool2d(x, 3, 1, 1, count_include_pad=False)))
        feat = torch.cat([delta(3), delta(9), mid, noise.expand_as(x) * 50], 1)
        line = self.context(self.features(feat).float().mean(3)).float()[:, :, :, None]
        return (line - line.mean(2, keepdim=True)) * 0.005

    def forward(self, x, noise):
        return self.axis(x, noise) + self.axis(x.transpose(2, 3), noise).transpose(2, 3)
