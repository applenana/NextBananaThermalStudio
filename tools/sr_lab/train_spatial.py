"""Train spatial expert selection on new and previous training images only."""

import time

import numpy as np
import torch
from frames5 import OUT
from mix4 import Mix
from refined_sr import RefinedSR
from thermal_sr import ThermalSR, extended
from torch.nn import functional as F
from train_contacts import contacts
from train_deep import degrade
from train_grating import patterns
from train_peaks import objects
from train_texture import local_deviation
from train_trace import lines, scenes


def load(net, name):
    net.load_state_dict(
        torch.load(OUT / (name + ".pth"), weights_only=True, map_location="cpu")
    )
    return net.eval().to("cuda", memory_format=torch.channels_last)


@torch.no_grad()
def bank(clean):
    sr = RefinedSR(device="cuda")
    if clean:
        special = load(extended(), "grating_12000")
    else:
        peaks = load(ThermalSR(12), "peaks_18000")
        guard = load(ThermalSR(12), "guard_5000")
    rng = np.random.default_rng(6203)
    sample = np.stack(list(scenes(rng, (OUT / "train",))), dtype="f")
    rng.shuffle(sample)
    size = 3 if clean else 5
    data = torch.empty((28800, size, 66, 66), dtype=torch.float16, device="cuda")
    for i in range(1200):
        t = torch.as_tensor(sample[20 * i : 20 * (i + 1)], device="cuda")[:, None]
        t[:3] += lines(3, "cuda")
        if clean:
            t = torch.cat([t, patterns(t[:4])])
            t[3:5] = patterns(t[3:5])
            t = t[:, :, 24:-24, 24:-24].clamp(0, 1)
            x = F.avg_pool2d(t, 3)
            z = x.new_zeros(1)
            with torch.autocast("cuda", dtype=torch.float16):
                stack = [sr.clear(x, z, z), special(x, z, z)]
        else:
            t = t[:, :, 24:-24, 24:-24]
            p = objects(7, "cuda", guard=i % 2 == 0)
            p[:4] += t[13:17] - 0.5
            c = contacts(4, "cuda")
            c[:2] += t[17:19] - 0.5
            t = torch.cat([t[:13], p, c]).clamp(0, 1)
            x, s, n = degrade(t, noisy=True)
            with torch.autocast("cuda", dtype=torch.float16):
                a = sr.wide(x, (s - 0.15).clamp_min(0.95), n * 0.89)
                b = sr.trace(x, (s - 0.1).clamp_min(1.15), n * 0.89)
                cond = [x, (s - 0.09).clamp_min(1.25), 0.855 * n]
                y = guard(*cond).lerp(peaks(*cond), 0.36)
                z = sr.board(x, s.clamp_min(1.33), n * 0.90)
                stack = [a, b, y, z]
        data[i * 24 : i * 24 + 24] = torch.cat([*stack, t], 1)[:, :, 15:-15, 15:-15]
        if i % 150 == 0:
            print("bank", i, flush=True)
    return data


def train(clean):
    torch.manual_seed(5014)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    data = bank(clean)
    net = Mix(data.shape[1] - 1).to("cuda", memory_format=torch.channels_last)
    opt = torch.optim.AdamW(net.parameters(), lr=0.001, fused=True)
    steps = 8000 if clean else 11000
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000015)
    for i in range(1, steps + 1):
        batch = data[torch.randint(len(data), (40,), device="cuda")].float()
        if i % 2:
            batch = batch.flip(2)
        if i % 4 < 2:
            batch = batch.transpose(2, 3)
        if i % 8 < 4:
            batch = 1 - batch
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = net(batch[:, :-1])[:, :, 6:-6, 6:-6]
        y = batch[:, -1:, 6:-6, 6:-6]
        err = pred - y
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        loss = err.abs().mean() + 0.33 * grad + 9 * err.square().mean()
        if not clean:
            loss = (
                loss + 0.27 * (local_deviation(pred) - local_deviation(y)).abs().mean()
            )
        opt.zero_grad(set_to_none=True)
        loss.backward()
        opt.step()
        lr.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError(i)
    torch.save(net.state_dict(), OUT / ("periodic.pth" if clean else "spatial.pth"))


if __name__ == "__main__":
    import argparse

    p = argparse.ArgumentParser()
    p.add_argument("--clean", action="store_true")
    train(p.parse_args().clean)
