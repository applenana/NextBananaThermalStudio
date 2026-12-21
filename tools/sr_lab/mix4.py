"""Local mixing of multiple inferred images at sensor-grid resolution."""

import torch
from torch import nn
from torch.nn import functional as F


class Mix(nn.Module):
    def __init__(self, count=3):
        super().__init__()
        self.layers = nn.Sequential(
            nn.Conv2d(9 * count, 40, 3, padding=1),
            nn.SiLU(),
            nn.Conv2d(40, 40, 3, padding=1),
            nn.SiLU(),
            nn.Conv2d(40, 32, 3, padding=1),
            nn.SiLU(),
            nn.Conv2d(32, count, 3, padding=1),
        )

    def forward(self, stack):
        # Only local differences influence the weights. Keep output bounded
        # by the range of the estimators at each output location.
        center = F.avg_pool2d(stack[:, :1], 9, 1, 4, count_include_pad=False)
        feat = F.pixel_unshuffle(torch.asinh(40 * (stack - center)), 3)
        logit = self.layers(feat)
        w = F.interpolate(
            logit.float(), scale_factor=3, mode="bilinear", align_corners=False
        )
        return (stack * w.softmax(1)).sum(1, keepdim=True)
