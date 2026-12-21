"""Full-frame-like crops with varying contrast. Refine fidelity using long-range context."""

import time

import numpy as np
import torch
from frames4 import OUT
from thermal_sr import extended
from torch.nn import functional as F
from train_deep import degrade
from train_trace import lines, scenes
from upscale import WEIGHTS


def train(clean=False, grating=None):
    torch.manual_seed(967)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    model = extended(WEIGHTS / ("sharp.pth" if clean else "restore.pth")).to(
        "cuda", memory_format=torch.channels_last
    )
    if grating:
        from frames5 import OUT as directory

        directory.mkdir(parents=True, exist_ok=True)
        model.load_state_dict(
            torch.load(WEIGHTS / "clear.pth", weights_only=True, map_location="cpu")
        )
    else:
        directory = OUT
    steps = 12000 if clean else 18000
    opt = torch.optim.AdamW(model.parameters(), lr=0.000117, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000004)
    data = torch.as_tensor(
        np.stack(list(scenes(np.random.default_rng(1038))), dtype=np.float32),
        device="cuda",
    )[:, None]
    print(len(data), time.monotonic() - start, flush=True)
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (12,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        if grating:
            t[:5] = grating(t[:5])
        elif i % 5 == 0:
            t[:4] += lines(4, "cuda")
        if i % 3 == 0 and not grating:
            t = F.avg_pool2d(t, 3, 1, 1, count_include_pad=False)
        t = t.clamp(0, 1)
        if clean:
            x = F.avg_pool2d(t, 3)
            s = n = x.new_zeros(1)
        else:
            x, s, n = degrade(t, noisy=True)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = model(x, s, n)[:, :, 18:-18, 18:-18].float()
        y = t[:, :, 18:-18, 18:-18]
        err = pred - y
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        band = err - F.avg_pool2d(err, 9, 1, 4, count_include_pad=False)
        loss = (
            err.abs().mean()
            + 0.34 * grad
            + 10 * err.square().mean()
            + 0.19 * band.abs().mean()
        )
        if clean:
            loss = loss + 0.3 * F.avg_pool2d(err, 3).abs().mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.15)
        opt.step()
        lr.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError("Training diverged")
        if i % (3000 if grating else 6000) == 0:
            prefix = "clear" if clean else "wide"
            if grating:
                prefix = "grating"
            torch.save(model.state_dict(), directory / f"{prefix}_{i}.pth")


if __name__ == "__main__":
    import argparse

    p = argparse.ArgumentParser()
    p.add_argument("--clean", action="store_true")
    train(p.parse_args().clean)
