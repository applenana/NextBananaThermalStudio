"""Correct residual error using both sensor values and reconstructed detail."""

import torch
from thermal_sr import Residual
from torch import nn
from torch.nn import functional as F


class Correction(nn.Module):
    def __init__(self):
        super().__init__()
        self.layers = nn.Sequential(
            nn.Conv2d(22, 48, 3, padding=1),
            *[Residual(48) for _ in range(6)],
            nn.Conv2d(48, 9, 3, padding=1),
            nn.PixelShuffle(3),
        )
        nn.init.zeros_(self.layers[-2].weight)
        nn.init.zeros_(self.layers[-2].bias)

    def forward(self, x, y, s, n):
        # All input channels are invariant to a global brightness offset.
        low = F.avg_pool2d(y, 3)
        mid = F.avg_pool2d(low, 3, 1, 1, count_include_pad=False)
        detail = F.pixel_unshuffle(
            y - F.avg_pool2d(y, 5, 1, 2, count_include_pad=False), 3
        )
        band = F.pixel_unshuffle(y, 3) - mid
        feat = torch.cat(
            [
                torch.asinh(70 * detail),
                torch.asinh(25 * band),
                torch.asinh(55 * (x - low)),
                torch.asinh(32 * (x - mid)),
                s.expand_as(x) * 0.5,
                n.expand_as(x) * 50,
            ],
            dim=1,
        )
        change = self.layers(feat).float() * 0.01
        return y + 0.06 * torch.tanh(change / 0.06)
