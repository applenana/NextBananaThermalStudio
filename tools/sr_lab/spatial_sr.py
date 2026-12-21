"""Sensor line correction and locally selected 3x thermal reconstruction."""

import torch
from mix4 import Mix
from refined_sr import RefinedSR
from stripe import Stripe
from thermal_sr import WEIGHTS, ThermalSR, extended
from torch.nn import functional as F


class SpatialSR(RefinedSR):
    modes = ("precision", "inspect")

    def __init__(self, device="cpu", weights=WEIGHTS, *, base_weights=WEIGHTS):
        super().__init__(
            base_weights,
            device,
            base_weights=base_weights,
            spots=None,
            mixer=None,
            clear=None,
            wide=None,
        )

        def load(net, name):
            net.load_state_dict(
                torch.load(
                    weights / (name + ".pth"), weights_only=True, map_location="cpu"
                )
            )
            return net.eval().to(device, memory_format=torch.channels_last)

        self.clear = load(extended(), "still")
        self.wide = load(extended(), "field")
        self.peaks = load(ThermalSR(12), "peaks")
        self.guard = load(ThermalSR(12), "guard")
        self.grating = load(extended(), "grating")
        self.periodic = load(Mix(2), "periodic")
        self.spatial = load(Mix(4), "spatial")
        self.stripe = load(Stripe(), "stripe")

    def clean(self, a):
        # The natural image prior uses all eight orientations. Only allow
        # substantial periodic reconstruction in high-contrast regions.
        base = self.predict(a, self.clear, 0, 0).lerp(
            self.predict(a.transpose(2, 3), self.clear, 0, 0).T, 0.5
        )
        stack = torch.stack([base, self.predict(a, self.grating, 0, 0)])
        alt = self.periodic(stack[None])[0, 0]
        dev = (
            base[None] - F.avg_pool2d(base[None], 13, 1, 6, count_include_pad=False)
        ).abs()
        band = F.avg_pool2d(dev, 17, 1, 8, count_include_pad=False)[0]
        return self.project(a, base.lerp(alt, ((band - 0.035) / 0.055).clamp(0, 1)))

    def correct(self, a, n):
        # Calibration used at least 48 samples per axis.
        if min(a.shape[-2:]) < 48:
            return a, a.new_zeros(())
        bias = self.stripe(a, a.new_tensor(n))
        weight = ((bias.std() / (n + 0.002) - 0.19) / 0.11).clamp(0, 1)
        return (a - 0.88 * weight * bias).clamp(0, 1), weight

    def estimates(self, a, s, n):
        a, strength = self.correct(a, n)
        w = self.predict(a, self.wide, max(0.95, s - 0.15), 0.89 * n)
        t = self.predict(a, self.trace, max(1.15, s - 0.10), 0.89 * n)

        def point(net):
            return self.predict(a, net, max(1.25, s - 0.09), 0.855 * n, 29)

        p = point(self.guard).lerp(point(self.peaks), 0.36)
        b = self.predict(a, self.board, max(1.33, s), 0.90 * n, 29)
        y = self.spatial(torch.stack([w, t, p, b])[None])[0, 0]
        return y, w, p, b, strength

    def reconstruct(self, a, s, n, trust, mode):
        if trust < 1:
            out = self.clean(a)
        if trust > 0:
            y, w, p, b, strength = self.estimates(a, s, n)
            if mode == "precision":
                # Favor fidelity on weakly textured scenes.
                dev = (
                    y[None] - F.avg_pool2d(y[None], 9, 1, 4, count_include_pad=False)
                ).abs()
                quiet = F.avg_pool2d(dev, 17, 1, 8, count_include_pad=False)[0]
                flat = ((0.014 - quiet) / 0.012).clamp(0, 1)
                y = y.lerp(p, 0.20).lerp(w, 0.50 * flat)
            else:
                y = y.lerp(p, 0.36).lerp(b, 0.22 * strength)
                y = y.lerp(self.display(y, n), 0.62)
            out = y if trust == 1 else out.lerp(y, trust)
        return out
