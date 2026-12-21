"""Display-only 3x thermal SR. Select a clean or noisy expert from the input."""

import numpy as np
import torch
from thermal_sr import Degradation, ThermalSR
from torch.nn import functional as F


def strength(blur, noise, spread):
    # Texture can look like noise on a sharp input. In ambiguous frames
    # interpolate between the two experts rather than abruptly switching.
    threshold = 0.005 + 0.007 * np.clip((0.95 - blur) / 0.45, 0, 1) * np.clip(
        (spread - 0.03) / 0.05, 0, 1
    )
    return float(np.clip((noise - threshold) / 0.003, 0, 1))


def contrast(out, noise):
    import cv2

    # Restrict local contrast enhancement to the display branch.
    fine = cv2.GaussianBlur(out, (0, 0), 1.6)
    coarse = cv2.GaussianBlur(out, (0, 0), 4.8)
    delta = 0.32 * (out - fine) + 0.22 * (fine - coarse)
    # Stronger display boost only for detail attenuated by denoising.
    delta *= float(np.clip((noise - 0.006) / 0.012, 0.3, 1))
    mask = np.ones((7, 7), "u1")
    low = cv2.erode(out, mask)
    high = cv2.dilate(out, mask)
    limit = np.where(delta > 0, high - out, out - low) + 0.003
    return out + np.clip(0.043 * np.tanh(delta / 0.043), -limit, limit)


class DeepSR:
    def __init__(self, weights, device="cpu", half=None):
        self.device = device
        self.half = torch.device(device).type == "cuda" if half is None else half

        def load(model, name):
            model.load_state_dict(
                torch.load(
                    weights / (name + ".pth"), weights_only=True, map_location="cpu"
                )
            )
            model.eval().to(device)
            if self.half and isinstance(model, ThermalSR):
                model.to(memory_format=torch.channels_last)
            return model

        self.estimator = load(Degradation(), "calibrate")
        self.sharp = load(ThermalSR(12), "sharp")
        self.restore = load(ThermalSR(12), "restore")
        self.edge = load(ThermalSR(12), "micro")
        self.motion = load(ThermalSR(12), "motion")

    def reconstruct(self, model, a, s, n):
        batch = torch.cat([a, a.flip(-1), a.flip(-2), a.flip((-1, -2))])
        padded = F.pad(batch, (30,) * 4, "replicate")
        # The high pass and interpolation stay in FP32. Use FP16 for convolutions.
        with torch.autocast("cuda", dtype=torch.float16, enabled=self.half):
            y = model(padded, s, n)[..., 90:-90, 90:-90].float()
        return (y[0] + y[1].flip(-1) + y[2].flip(-2) + y[3].flip((-1, -2)))[0] * 0.25

    @torch.inference_mode()
    def __call__(self, x, mode="deep"):
        if (
            x.ndim != 2
            or min(x.shape) < 8
            or not np.isfinite(x).all()
            or x.min() < 0
            or x.max() > 1
        ):
            raise ValueError("Expected normalized finite 2D image, both axes >= 8")
        if mode not in ("deep", "focus", "motion"):
            raise ValueError(mode)
        if np.ptp(x) == 0:
            return np.full(tuple(i * 3 for i in x.shape), x.flat[0], dtype="f")
        a = torch.from_numpy(np.ascontiguousarray(x, dtype="f")).to(self.device)[
            None, None
        ]
        if mode == "motion":
            output = self.reconstruct(
                self.motion, a, a.new_tensor(1.3), a.new_tensor(0.009)
            )
            y = output.clamp(0, 1).cpu().numpy()
            if not np.isfinite(y).all():
                raise ValueError("Invalid model output")
            return y
        blur, noise = self.estimator(a)[0].cpu().tolist()
        noise = min(0.032, max(0.0, noise / 65))
        trust = strength(blur, noise, float(x.std()))
        if trust < 1:
            zero = a.new_zeros(1)
            output = self.reconstruct(self.sharp, a, zero, zero)
        if trust > 0:
            detail = mode == "focus"
            sigma = max(1.35, blur) if detail else max(0.95, blur - 0.15)
            level = (0.84 if detail else 0.89) * noise
            noisy = self.reconstruct(
                self.edge if detail else self.restore,
                a,
                a.new_tensor(min(sigma, 1.7)),
                a.new_tensor(level),
            )
            if detail:
                # In low-contrast regions suppress streaks using the fidelity model.
                stable = self.reconstruct(
                    self.restore,
                    a,
                    a.new_tensor(min(max(0.95, blur - 0.15), 1.7)),
                    a.new_tensor(0.89 * noise),
                )
                span = F.max_pool2d(noisy[None, None], 9, 1, 4) + F.max_pool2d(
                    -noisy[None, None], 9, 1, 4
                )
                weight = F.avg_pool2d(
                    ((span - 0.012) / 0.046).clamp(0, 1),
                    7,
                    1,
                    3,
                    count_include_pad=False,
                )[0, 0]
                noisy = torch.lerp(stable, noisy, weight)
            output = noisy if trust == 1 else torch.lerp(output, noisy, trust)
        y = output.clamp(0, 1).cpu().numpy()
        if mode == "focus":
            y = contrast(y, noise).clip(0, 1)
        if not np.isfinite(y).all():
            raise ValueError("Invalid model output")
        return y
