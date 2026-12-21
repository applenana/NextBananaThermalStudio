"""Train a sensor-conditioned residual model over predictions on training-only crops."""

import time

import numpy as np
import torch
from correction import Correction
from frames5 import OUT as PREVIOUS
from frames6 import OUT
from spatial_sr import SpatialSR
from torch.nn import functional as F
from train_contacts import contacts
from train_deep import degrade
from train_grating import patterns
from train_peaks import objects
from train_trace import lines, scenes


@torch.no_grad()
def bank():
    start = time.monotonic()
    sr = SpatialSR("cuda")
    rng = np.random.default_rng(412)
    dataset = np.stack(list(scenes(rng, (PREVIOUS / "train",))), dtype="f")
    rng.shuffle(dataset)
    count = 18000
    data = torch.empty(count, 21, 34, 34, device="cuda", dtype=torch.float16)

    def infer(x, m, s, n):
        z = torch.cat([x, x.flip(-1)])
        with torch.autocast("cuda", dtype=torch.float16):
            a, b = m(z, s.repeat(2, 1, 1, 1), n.repeat(2, 1, 1, 1)).float().chunk(2)
        return a.lerp(b.flip(-1), 0.5)

    print("start bank", time.monotonic() - start, flush=True)
    for i in range(count // 12):
        t = torch.as_tensor(dataset[12 * i : 12 * (i + 1)], device="cuda")[:, None]
        if i % 7 == 0:
            t[:2] += lines(2, "cuda")
        if i % 3 == 0:
            if i % 9 == 0:
                t[:2] = patterns(t[:2])
            t = t.clamp(0, 1)
            x = F.avg_pool2d(t, 3)
            s = n = x.new_zeros((12, 1, 1, 1))
            # The clean correction should leave periodic structures intact.
            a = infer(x, sr.clear, s, n)
            b = infer(x, sr.grating, s, n)
            z = sr.periodic(torch.cat([a, b], 1))
            dev = (a - F.avg_pool2d(a, 13, 1, 6, count_include_pad=False)).abs()
            band = F.avg_pool2d(dev, 17, 1, 8, count_include_pad=False)
            y = a.lerp(z, ((band - 0.035) / 0.055).clamp(0, 1))
            for _ in range(2):
                y = y + F.interpolate(
                    x - F.avg_pool2d(y, 3),
                    scale_factor=3,
                    mode="bicubic",
                    align_corners=False,
                )
        else:
            p = objects(2, "cuda", guard=i % 2 == 0)
            c = contacts(1, "cuda")
            t[:3, :, 24:-24, 24:-24] += torch.cat([p, c]) - 0.5
            t = t.clamp(0, 1)
            x, s, n = degrade(t, noisy=True)
            if i % 4 == 1:
                x = (
                    x
                    + 0.004 * torch.randn_like(x[:, :, :, :1])
                    + 0.003 * torch.randn_like(x[:, :, :1, :])
                )
                x = x.clamp(0, 1)
            cond = sr.estimator(x).view(-1, 2, 1, 1)
            s = cond[:, :1]
            n = (cond[:, 1:] / 65).clamp(0, 0.032)
            bias = sr.stripe(x, n)
            strength = (
                (bias.std((2, 3), keepdim=True) / (n + 0.002) - 0.19) / 0.11
            ).clamp(0, 1)
            a = (x - 0.88 * strength * bias).clamp(0, 1)
            w = infer(a, sr.wide, (s - 0.15).clamp_min(0.95), 0.89 * n)
            trace = infer(a, sr.trace, (s - 0.1).clamp_min(1.15), 0.89 * n)
            args = ((s - 0.09).clamp_min(1.25), 0.855 * n)
            peaks = infer(a, sr.guard, *args).lerp(infer(a, sr.peaks, *args), 0.36)
            pins = infer(a, sr.board, s.clamp_min(1.33), 0.90 * n)
            y = sr.spatial(torch.cat([w, trace, peaks, pins], 1))
            dev = (y - F.avg_pool2d(y, 9, 1, 4, count_include_pad=False)).abs()
            quiet = F.avg_pool2d(dev, 17, 1, 8, count_include_pad=False)
            y = y.lerp(peaks, 0.20).lerp(
                w, 0.50 * ((0.014 - quiet) / 0.012).clamp(0, 1)
            )
        data[i * 12 : (i + 1) * 12] = torch.cat(
            [
                x,
                s.expand_as(x),
                n.expand_as(x),
                F.pixel_unshuffle(y, 3),
                F.pixel_unshuffle(t, 3),
            ],
            1,
        )[:, :, 7:-7, 7:-7]
        if i % 100 == 0:
            print(i, round(time.monotonic() - start, 1), flush=True)
    return data


def train():
    OUT.mkdir(exist_ok=True, parents=True)
    torch.manual_seed(6805)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    data = bank()
    model = Correction().to("cuda", memory_format=torch.channels_last)
    steps = 15000
    opt = torch.optim.AdamW(model.parameters(), lr=0.00038, fused=True)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000008)
    for i in range(1, steps + 1):
        batch = data[torch.randint(len(data), (28,), device="cuda")].float()
        s, n = batch[:, 1:3, :, :].chunk(2, 1)
        lo = batch[:, :1]
        y, t = F.pixel_shuffle(batch[:, 3:], 3).chunk(2, 1)
        if i % 2:
            lo, y, t = [u.transpose(2, 3) for u in (lo, y, t)]
        if i % 4 < 2:
            lo, y, t = [u.flip(2) for u in (lo, y, t)]
        if i % 8 < 4:
            lo, y, t = [1 - u for u in (lo, y, t)]
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = model(lo, y, s, n)
        err = (pred - t)[:, :, 12:-12, 12:-12]
        rms = err.square().mean((1, 2, 3))
        loss = (
            0.5 * (rms + 0.000003).log().mean()
            + 5 * err.abs().mean()
            + 1.5 * (err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean())
        )
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.15)
        opt.step()
        schedule.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError(i)
        if i % 5000 == 0:
            torch.save(model.state_dict(), OUT / f"correct_{i}.pth")


if __name__ == "__main__":
    train()
