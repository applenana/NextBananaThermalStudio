"""Single-channel thermal SR with a full-frame noise classifier and bounded residual."""

import torch
from correction import Correction
from spatial_sr import SpatialSR
from thermal_sr import WEIGHTS, Degradation
from torch.nn import functional as F


def classifier():
    model = Degradation()
    model.body[-1] = torch.nn.Conv2d(32, 3, 1)
    return model


class CalibratedSR(SpatialSR):
    modes = ("calibrated",)

    def __init__(self, device="cpu", weights=WEIGHTS, *, base_weights=WEIGHTS):
        super().__init__(device, base_weights, base_weights=base_weights)

        def load(model, name):
            model.load_state_dict(
                torch.load(
                    weights / (name + ".pth"), map_location="cpu", weights_only=True
                )
            )
            return model.eval().to(device, memory_format=torch.channels_last)

        self.gate = load(classifier(), "gate")
        self.correction = load(Correction(), "correct")

    def refine(self, a, y, s, n):
        def views(z, pad):
            z = F.pad(z, (pad,) * 4, "reflect")
            if self.single_view:
                return z
            return torch.cat([z, z.flip(2), z.flip(3), z.flip((2, 3))])

        pad = min(12, min(a.shape[-2:]) - 1)
        c = 3 * pad
        with torch.autocast("cuda", dtype=torch.float16, enabled=self.half):
            v = self.correction(
                views(a, pad), views(y[None, None], c), a.new_tensor(s), a.new_tensor(n)
            )[:, 0, c:-c, c:-c]
        if self.single_view:
            return v[0]
        return (v[0] + v[1].flip(0) + v[2].flip(1) + v[3].flip((0, 1))) * 0.25

    def input(self, x):
        a, s, n, trust = super().input(x)
        # The classifier was trained on full frames. On small crops and
        # exceptionally sharp textures the former rule is more conservative.
        if min(x.shape) < 64:
            return a, s, n, trust
        blur, level, logit = self.gate(a)[0].cpu().tolist()
        noise = max(0.0, min(0.032, level / 65))
        confidence = min(1.0, max(0.0, 0.5 + logit / 6))
        if trust == 0:
            confidence *= min(
                1.0, max(0.0, (s - 0.4) / 0.42), max(0.0, (noise - 0.003) / 0.004)
            )
        weight = 0.55 * min(1.0, max(0.0, (float(x.std()) - 0.018) / 0.036))
        return a, s + weight * (blur - s), n + weight * (noise - n), confidence

    def reconstruct(self, a, s, n, trust, mode):
        out = super().reconstruct(a, s, n, trust, "precision").clamp(0, 1)
        return self.refine(a, out, s * trust, n * trust)


class LiveSR(CalibratedSR):
    """Tiny1B preview path: omit flip averaging in prediction and correction."""

    single_view = True
