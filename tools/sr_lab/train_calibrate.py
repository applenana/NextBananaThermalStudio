"""Fit noise and blur to fresh corruptions using a full range of sensor contrasts."""

import time

import numpy as np
import torch
from thermal_sr import Degradation
from train_deep import OUT, patches
from upscale import WEIGHTS


def train():
    from train_deep import degrade

    start = time.monotonic()
    torch.manual_seed(152)
    torch.backends.cudnn.allow_tf32 = True
    model = Degradation()
    model.load_state_dict(
        torch.load(WEIGHTS / "estimate.pth", weights_only=True, map_location="cpu")
    )
    model.to("cuda", memory_format=torch.channels_last)
    data = torch.as_tensor(np.stack(list(patches(1)), dtype=np.float32), device="cuda")[
        :, None
    ]
    opt = torch.optim.AdamW(model.parameters(), lr=0.00036, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, 10000, eta_min=0.00001)
    for i in range(1, 10001):
        t = data[torch.randint(len(data), (64,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        x, s, n = degrade(t, jitter=False)
        out = model(x)
        sd = out[:, 0] - s.flatten()
        nd = out[:, 1] - n.flatten() * 65
        # Blur is ambiguous on nearly flat patches. Prefer the patches with edges.
        edge = (t.std((1, 2, 3)) * 18).clamp(0.15, 1)
        loss = (edge * (sd.abs() + sd.square()) + 1.2 * nd.abs() + nd.square()).mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        opt.step()
        lr.step()
        if i % 500 == 0:
            print(
                i,
                loss.item(),
                nd.abs().mean().item() / 65,
                round(time.monotonic() - start, 1),
                flush=True,
            )
            if not torch.isfinite(loss):
                raise ValueError("Invalid loss")
    torch.save(model.state_dict(), OUT / "calibrate.pth")


if __name__ == "__main__":
    train()
