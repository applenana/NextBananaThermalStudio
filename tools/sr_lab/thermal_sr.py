"""Noise and blur conditioned residual SR for normalized thermal display data."""

from pathlib import Path

import numpy as np
import torch
from torch import nn
from torch.nn import functional as F

WEIGHTS = Path(__file__).resolve().parent / "weights"


class Residual(nn.Module):
    def __init__(self, width):
        super().__init__()
        self.conv = nn.Sequential(
            nn.Conv2d(width, width, 3, padding=1),
            nn.LeakyReLU(0.1),
            nn.Conv2d(width, width, 3, padding=1),
        )

    def forward(self, x):
        return x + 0.2 * self.conv(x)


class ThermalSR(nn.Module):
    def __init__(self, depth=6):
        super().__init__()
        self.body = nn.Sequential(
            nn.Conv2d(4, 48, 3, padding=1),
            *[Residual(48) for _ in range(depth)],
            nn.Conv2d(48, 48, 3, padding=1),
            nn.LeakyReLU(0.1),
            nn.Conv2d(48, 9, 3, padding=1),
            nn.PixelShuffle(3),
        )

    def forward(self, x, blur, noise):
        # Only condition on local differences and the assumed sensor degradation.
        a = x - F.avg_pool2d(x, 3, 1, 1, count_include_pad=False)
        b = x - F.avg_pool2d(x, 5, 1, 2, count_include_pad=False)
        features = torch.cat(
            [a * 10, b * 5, blur.expand_as(x) * 0.3, noise.expand_as(x) * 25], dim=1
        )
        base = F.interpolate(x, scale_factor=3, mode="bicubic", align_corners=False)
        return base + self.body(features) * 0.1


def extended(base=None):
    model = ThermalSR(12)
    if base:
        model.load_state_dict(torch.load(base, weights_only=True, map_location="cpu"))
    for i, dilation in enumerate((2, 3, 2, 1)):
        layer = Residual(48)
        for conv in [layer.conv[0], layer.conv[-1]]:
            conv.dilation = conv.padding = (dilation, dilation)
        torch.nn.init.zeros_(layer.conv[-1].weight)
        torch.nn.init.zeros_(layer.conv[-1].bias)
        model.body.insert(6 + i, layer)
    return model


class Degradation(nn.Module):
    """Infer a single pair of conditioning values for each source frame."""

    def __init__(self):
        super().__init__()
        blocks = []
        for i in range(3):
            blocks.extend(
                [
                    nn.Conv2d(2 if i == 0 else 32, 32, 3, padding=1),
                    nn.LeakyReLU(0.1),
                    nn.Conv2d(32, 32, 3, padding=1),
                    nn.LeakyReLU(0.1),
                    nn.AvgPool2d(2),
                ]
            )
        self.body = nn.Sequential(*blocks, nn.AdaptiveAvgPool2d(1), nn.Conv2d(32, 2, 1))

    def forward(self, x):
        a = x - F.avg_pool2d(x, 3, 1, 1, count_include_pad=False)
        b = x - F.avg_pool2d(x, 5, 1, 2, count_include_pad=False)
        return self.body(
            torch.cat([torch.asinh(a * 80), torch.asinh(b * 20)], dim=1)
        ).flatten(1)


class AdaptiveSR:
    """3x luminance only. Keep the measurement pipeline on the sensor grid."""

    def __init__(self, weights, device="cpu", checkpoint="sensor_9600"):
        self.device = device
        self.model = ThermalSR()
        self.estimator = Degradation()
        for model, name in [(self.model, checkpoint), (self.estimator, "estimate")]:
            state = torch.load(
                weights / (name + ".pth"), map_location="cpu", weights_only=True
            )
            model.load_state_dict(state, strict=True)
            model.eval().to(device)

    @torch.inference_mode()
    def __call__(self, x, mode="auto"):
        import cv2

        if (
            x.ndim != 2
            or min(x.shape) < 8
            or not np.isfinite(x).all()
            or x.min() < 0
            or x.max() > 1
        ):
            raise ValueError("Expected normalized finite 2D image, both axes >= 8")
        if mode not in ("auto", "clean", "crisp"):
            raise ValueError(mode)
        if np.ptp(x) == 0:
            return np.full(tuple(i * 3 for i in x.shape), x.flat[0], dtype="f")
        a = torch.from_numpy(np.ascontiguousarray(x, dtype="f")).to(self.device)[
            None, None
        ]
        s, n = self.estimator(a).unbind(1)
        s = ((s - 0.52) * 1.54).clamp(0, 1.48)
        n = (n / 65 - 0.003 * (1 - s.clamp(0, 1)) - 0.0015).clamp(0, 0.032)
        # A smooth source can look optically blurred to the estimator. Gate both
        # corrections with a low percentile of local diagonal high-pass energy.
        diagonal = np.diff(np.diff(x.astype("f"), axis=0), axis=1) * 0.5
        floor = np.sqrt(np.quantile(cv2.blur(diagonal**2, (9, 9)), 0.2))
        trust = float(np.clip((floor - 0.003) / 0.003, 0, 1))
        s, n = s * trust, n * trust
        if mode == "clean":
            s, n = s * 0, n * 0
        if mode == "crisp":
            s = torch.maximum(s, (n * 90).clamp(max=1.35))
            n = (n * 0.92).clamp(max=0.032)
        # Average reflected predictions to suppress phase-dependent grid artifacts.
        batch = torch.cat([a, a.flip(-1), a.flip(-2), a.flip((-1, -2))])
        padded = F.pad(batch, (18,) * 4, "replicate")
        y = self.model(padded, s, n)[..., 54:-54, 54:-54]
        y = (y[0] + y[1].flip(-1) + y[2].flip(-2) + y[3].flip((-1, -2)))[0] * 0.25
        out = y.clamp(0, 1).cpu().numpy()
        if mode == "crisp":
            close = cv2.GaussianBlur(out, (0, 0), 1.4)
            wide = cv2.GaussianBlur(out, (0, 0), 5.0)
            boost = 0.5 * (out - close) + 0.75 * (close - wide)
            # Suppress bright/dark haloes on the flat side of each edge.
            high = cv2.dilate(out, np.ones((7, 7), "u1"))
            low = cv2.erode(out, np.ones((7, 7), "u1"))
            limit = np.where(boost > 0, high - out, out - low) + 0.004
            out = (out + np.clip(0.048 * np.tanh(boost / 0.048), -limit, limit)).clip(
                0, 1
            )
        if not np.isfinite(out).all():
            raise ValueError("Invalid model output")
        return out
