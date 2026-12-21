"""Fine-tune on a wider set of thermal scenes with image-normalized error."""

import time

import numpy as np
import torch
from frames5 import OUT
from thermal_sr import Degradation, extended
from torch.nn import functional as F
from train_deep import degrade
from train_trace import lines, scenes
from upscale import WEIGHTS


def train(clean):
    start = time.monotonic()
    torch.manual_seed(5407)
    torch.backends.cudnn.allow_tf32 = True
    model = extended()
    model.load_state_dict(
        torch.load(
            WEIGHTS / ("clear.pth" if clean else "wide.pth"),
            weights_only=True,
            map_location="cpu",
        )
    )
    model.to("cuda", memory_format=torch.channels_last)
    calibrate = Degradation()
    calibrate.load_state_dict(
        torch.load(WEIGHTS / "calibrate.pth", weights_only=True, map_location="cpu")
    )
    calibrate.eval().to("cuda")
    data = torch.as_tensor(
        np.stack(
            list(scenes(np.random.default_rng(1006), (OUT / "train",))),
            dtype=np.float32,
        ),
        device="cuda",
    )[:, None]
    steps = 12000
    opt = torch.optim.AdamW(model.parameters(), lr=0.000076, fused=True)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000004)
    print(len(data), time.monotonic() - start, flush=True)
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (12,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        if i % 4 == 1:
            t[:3] += lines(3, "cuda")
        if i % 3 == 1:
            t[:6] = F.avg_pool2d(t[:6], 3, 1, 1, count_include_pad=False)
        t = t.clamp(0, 1)
        if clean:
            x = F.avg_pool2d(t, 3)
            s = n = x.new_zeros(1)
        else:
            x, s, n = degrade(t, noisy=True)
            if i % 3 != 0:
                with torch.no_grad():
                    v = calibrate(x).view(-1, 2, 1, 1)
                    s = (v[:, :1] - 0.15).clamp_min(0.95)
                    n = (v[:, 1:] / 65).clamp(0, 0.032) * 0.89
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = model(x, s, n)[:, :, 18:-18, 18:-18].float()
        err = pred - t[:, :, 18:-18, 18:-18]
        rmse = (err.square().mean((1, 2, 3)) + 0.000005).sqrt()
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        loss = rmse.mean() + 0.22 * err.abs().mean() + 0.11 * grad
        if clean:
            loss = loss + 0.16 * F.avg_pool2d(err, 3).abs().mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.15)
        opt.step()
        schedule.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError(i)
        if i % 4000 == 0:
            prefix = "still" if clean else "field"
            torch.save(model.state_dict(), OUT / f"{prefix}_{i}.pth")


if __name__ == "__main__":
    import argparse

    p = argparse.ArgumentParser()
    p.add_argument("--clean", action="store_true")
    train(p.parse_args().clean)
