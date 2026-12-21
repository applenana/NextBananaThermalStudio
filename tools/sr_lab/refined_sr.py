"""Windowed single-channel 3x reconstruction, with short- and long-range experts."""

import numpy as np
import torch
from deep_sr import strength
from mix4 import Mix
from thermal_sr import WEIGHTS, Degradation, ThermalSR, extended
from torch.nn import functional as F


class RefinedSR:
    def __init__(
        self,
        weights=WEIGHTS,
        device="cpu",
        spots="spots",
        trace="trace",
        wide="wide",
        clear="clear",
        mixer="mixer",
        board="contacts",
        *,
        base_weights=WEIGHTS,
    ):
        self.device = device
        self.half = torch.device(device).type == "cuda"

        def load(model, name, folder=weights):
            model.load_state_dict(
                torch.load(
                    folder / (name + ".pth"), map_location="cpu", weights_only=True
                )
            )
            return model.eval().to(device, memory_format=torch.channels_last)

        self.estimator = load(Degradation(), "calibrate", base_weights)
        self.clear = load(extended(), clear) if clear else None
        self.mixer = load(Mix(), mixer) if mixer else None
        self.board = load(ThermalSR(12), board) if board else None
        self.spots = load(ThermalSR(12), spots) if spots else None
        self.trace = load(extended(), trace) if trace else None
        self.wide = load(extended(), wide) if wide else None

    single_view = False

    def predict(self, a, model, s, n, radius=45):
        b = (
            a
            if self.single_view
            else torch.cat([a, a.flip(-1), a.flip(-2), a.flip((-1, -2))])
        )
        # Pad with a reflected strip, then extend it to the network radius.
        pad = min(16, min(a.shape[-2:]) - 1)
        b = F.pad(b, (pad,) * 4, "reflect")
        b = F.pad(b, (radius - pad,) * 4, "replicate")
        c = 3 * radius
        with torch.autocast("cuda", dtype=torch.float16, enabled=self.half):
            y = model(b, b.new_tensor(s), b.new_tensor(n))[..., c:-c, c:-c].float()
        if self.single_view:
            return y[0, 0]
        return (y[0] + y[1].flip(-1) + y[2].flip(-2) + y[3].flip((-1, -2)))[0] * 0.25

    def input(self, x):
        a = torch.from_numpy(np.ascontiguousarray(x, dtype="f")).to(self.device)[
            None, None
        ]
        blur, noise = self.estimator(a)[0].cpu().tolist()
        noise = min(0.032, max(0.0, noise / 65))
        trust = strength(blur, noise, float(x.std()))
        return a, blur, noise, trust

    @torch.inference_mode()
    def candidates(self, a, s, n):
        w = self.predict(a, self.wide, max(0.95, s - 0.15), 0.89 * n)
        t = self.predict(a, self.trace, max(1.15, s - 0.1), 0.89 * n)
        p = self.predict(a, self.spots, max(1.24, s - 0.08), 0.89 * n, 29)
        return w, t, p

    def fuse(self, w, t, p):
        stack = torch.stack([w, t, p])[None]
        return self.mixer(stack)[0, 0]

    def display(self, out, n):
        # Smoothly bound local contrast without clipping every local maximum to a plateau.
        x = out[None, None]
        smooth = F.avg_pool2d(x, 5, 1, 2, count_include_pad=False)
        low = F.avg_pool2d(x, 13, 1, 6, count_include_pad=False)
        delta = (0.35 * (x - smooth) + 0.16 * (smooth - low)) * min(
            1, max(0.22, (n - 0.004) / 0.013)
        )
        span = F.max_pool2d(x, 7, 1, 3) + F.max_pool2d(-x, 7, 1, 3)
        limit = (span * 0.15 + 0.001).clamp(max=0.033)
        return (x + limit * torch.tanh(delta / limit))[0, 0]

    def clean(self, a):
        y = self.predict(a, self.clear, 0, 0)
        return self.project(a, y)

    @staticmethod
    def project(a, y):
        for _ in range(2):
            dy = a - F.avg_pool2d(y[None, None], 3)
            y = (
                y
                + F.interpolate(
                    dy, scale_factor=3, mode="bicubic", align_corners=False
                )[0, 0]
            )
        return y

    modes = ("resolve", "fine", "board")

    @torch.inference_mode()
    def __call__(self, x, mode=None):
        if mode is None:
            mode = self.modes[0]
        if (
            x.ndim != 2
            or min(x.shape) < 8
            or not np.isfinite(x).all()
            or x.min() < 0
            or x.max() > 1
        ):
            raise ValueError("Expected normalized finite 2D image, both axes >= 8")
        if mode not in self.modes:
            raise ValueError(mode)
        if np.ptp(x) == 0:
            return np.full(tuple(i * 3 for i in x.shape), x.flat[0], dtype="f")
        output = self.reconstruct(*self.input(x), mode)
        out = output.clamp(0, 1).cpu().numpy()
        if not np.isfinite(out).all():
            raise ValueError("Invalid model output")
        return out

    def reconstruct(self, a, s, n, trust, mode):
        if trust < 1:
            output = self.clean(a)
        if trust > 0 and mode == "board":
            pins = self.predict(a, self.board, max(1.33, s), 0.90 * n, 29)
            output = pins if trust == 1 else torch.lerp(output, pins, trust)
        elif trust > 0:
            w, t, p = self.candidates(a, s, n)
            learned = self.fuse(w, t, p)
            stable = 0.65 * w + 0.35 * t
            if mode == "resolve":
                noisy = 0.65 * learned + 0.35 * stable
            else:
                noisy = 0.9 * learned + 0.1 * t
                # Shrink the response to faint isolated noise on smooth backgrounds.
                span = F.max_pool2d(noisy[None], 9, 1, 4) + F.max_pool2d(
                    -noisy[None], 9, 1, 4
                )
                weight = F.avg_pool2d(
                    ((span - 0.009) / 0.034).clamp(0, 1),
                    5,
                    1,
                    2,
                    count_include_pad=False,
                )[0]
                noisy = torch.lerp(w, noisy, weight)
            output = noisy if trust == 1 else torch.lerp(output, noisy, trust)
        if mode == "fine":
            output = self.display(output, n)
        elif mode == "board":
            output = torch.lerp(output, self.display(output, n), 0.43)
        return output
