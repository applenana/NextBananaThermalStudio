"""Train single-pass 3x thermal SR at sensor resolution. Run from the repo root."""

import argparse
import itertools
import math
import sys
import time
from pathlib import Path

import numpy as np
import torch
from star_data import noise_bank
from torch import nn
from torch.nn import functional as F

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sr_lab"))
from train_contacts import contacts
from train_deep import degrade
from train_grating import patterns
from train_peaks import objects
from train_texture import local_deviation
from train_trace import lines, scenes

OUT = Path("build/mobile-v2")


class MobileSR(nn.Module):
    def __init__(self, width, depth):
        super().__init__()
        channels = [3] + [width] * (depth - 1) + [9]
        self.layers = nn.ModuleList(
            nn.Conv2d(i, o, 3, padding=1) for i, o in itertools.pairwise(channels)
        )
        for layer in self.layers:
            nn.init.kaiming_normal_(layer.weight)
            nn.init.zeros_(layer.bias)
        nn.init.normal_(self.layers[-1].weight, std=0.005)

    def forward(self, x):
        def high(k):
            return x - F.avg_pool2d(x, k, 1, k // 2, count_include_pad=False)

        a = torch.cat([x, 12 * high(3), 6 * high(7)], 1)
        for layer in self.layers[:-1]:
            a = F.relu(layer(a))
        return F.pixel_shuffle(x + 0.1 * self.layers[-1](a).float(), 3)


def patches():
    cache = OUT / "train1234.npy"
    if not cache.exists():
        data = np.stack(
            list(scenes(np.random.default_rng(7531), (Path("build/sr5/train"),)))
        )
        if len(data) != 1234 * 22:
            raise ValueError("Missing M3FD training images")
        np.save(cache, np.rint(data * 255).astype("u1"))
    bank = np.load(cache)
    if bank.shape != (27148, 144, 144) or bank.dtype != np.uint8:
        raise ValueError("Wrong training cache")
    return torch.from_numpy(bank).cuda()[:, None]


def sample(bank, stage, noise=None, flat=False):
    t = bank[torch.randint(len(bank), (32,), device="cuda")].float() / 255
    r = torch.rand(32, 3, 1, 1, device="cuda")
    t = torch.where(r[:, :1] < 0.5, t.transpose(2, 3), t)
    t = torch.where(r[:, 1:2] < 0.5, t.flip(2), t)
    t = torch.where(r[:, 2:] < 0.5, 1 - t, t)
    t[:3] += lines(3, "cuda")
    t[3:6] = patterns(t[3:6])
    count = 9 if stage else 2
    t[6 : 8 + count, :, 24:-24, 24:-24] += (
        torch.cat([contacts(2, "cuda"), objects(count, "cuda", guard=True)]) - 0.5
    )
    if stage == 2:
        # Isolated and adjacent sources over both quiet and structured scenes.
        # Avoid learning to treat every point-like feature as noise.
        t[8:17] = 0.5 + torch.rand((9, 1, 1, 1), device="cuda") * 0.3 - 0.15
        t[8:17, :, 24:-24, 24:-24] += objects(9, "cuda") - 0.5
        t[17:21, :, 24:-24, 24:-24] += objects(4, "cuda", guard=True) - 0.5
        t[21:24] = patterns(t[21:24])
    if flat:
        # Smooth gradients are negative examples for the peak detector.
        field = torch.rand((4, 1, 3, 3), device="cuda")
        t[26:30] = 0.24 + 0.52 * F.interpolate(field, (144, 144), mode="bicubic")
    t = t.clamp(0, 1)
    x, _, _ = degrade(t, jitter=False, noisy=True)
    x = (
        x
        + 0.005 * torch.randn_like(x[:, :, :, :1])
        + 0.004 * torch.randn_like(x[:, :, :1, :])
    )
    if stage == 2:
        point, _, _ = degrade(t[8:17], jitter=False, noisy=True)
        x[8:17] = point
    # Do not let the denoiser erase structure in area-only observations.
    clean = F.avg_pool2d(t, 3)
    mask = torch.rand_like(x[:, :, :1, :1]) < 0.33
    if stage == 2:
        mask[8:17] = False
        mask[21:24] = True
    x = torch.where(mask, clean, x)
    if noise is not None:
        n = noise[torch.randint(len(noise), (6,), device="cuda")]
        amp = 0.008 + 0.072 * torch.rand((6, 1, 1, 1), device="cuda").square()
        x[24:30] = 0.8 * x[24:30] + 0.2 * clean[24:30] + amp * n
        if flat:
            # Mix line fluctuations and sparse single-pixel defects.
            a = torch.rand((4, 1, 1, 1), device="cuda")
            v = torch.rand_like(x[26:30])
            bad = (v < 0.006).float() - (v > 0.994).float()
            x[26:30] = clean[26:30] + (0.011 + 0.083 * a.square()) * n[2:]
            x[26:30] += bad * (0.04 + 0.11 * a)
    return x.clamp(0, 1), t


def step(model, opt, bank, stage, noise, flat):
    opt.zero_grad(set_to_none=True)
    x, t = sample(bank, stage, noise, flat)
    with torch.autocast("cuda", dtype=torch.bfloat16):
        y = model(x)
    err = y - t
    # Match signed gradients and local contrast without sharpening the target.
    grad = sum(err.diff(dim=i).abs().mean() for i in (2, 3))
    band = err - F.avg_pool2d(err, 5, 1, 2, count_include_pad=False)
    loss = (err.square() + 1e-6).sqrt().mean() + 0.21 * grad + 0.28 * band.abs().mean()
    if stage:
        local = t - F.avg_pool2d(t, 9, 1, 4, count_include_pad=False)
        weight = (local.abs() * 15).clamp(max=1)
        loss = loss + ((1.4 * err.abs() + 1.1 * band.abs()) * weight).mean()
    if stage == 2:
        region = (slice(8, 21), slice(None), slice(24, -24), slice(24, -24))
        e = err[region]
        contrast = (local_deviation(y[region]) - local_deviation(t[region])).abs()
        loss = (
            loss
            + (
                weight[region] * (1.1 * e.abs() + 5 * e.square() + band[region].abs())
            ).mean()
        )
        loss = (
            loss
            + 1.1 * contrast.mean()
            + 0.25 * (local_deviation(y) - local_deviation(t)).abs().mean()
        )
    if flat:
        loss = loss + 2.0 * err[26:30].square().mean() + 0.09 * band[26:30].abs().mean()
    loss.backward()
    opt.step()
    return loss.detach()


def train(width, depth, steps, parent=None, peaks=False, sensor=None, flat=False):
    stage = 2 if peaks else int(parent is not None)
    start = time.perf_counter()
    torch.manual_seed(2309)
    torch.backends.cudnn.allow_tf32 = True
    model = MobileSR(width, depth).to("cuda", memory_format=torch.channels_last)
    if parent:
        model.load_state_dict(torch.load(parent, map_location="cpu", weights_only=True))
        torch.manual_seed(75117 if peaks else 48152)
    bank = patches()
    noise = torch.from_numpy(noise_bank(sensor)).cuda()[:, None] if sensor else None
    print(
        "bank",
        bank.shape,
        "params",
        sum(p.numel() for p in model.parameters()),
        flush=True,
    )
    lr = torch.tensor(0.00014 if parent else 0.0006, device="cuda")
    opt = torch.optim.AdamW(model.parameters(), lr=lr, fused=True, capturable=True)
    stream = torch.cuda.Stream()
    stream.wait_stream(torch.cuda.current_stream())
    with torch.cuda.stream(stream):
        for _ in range(8):
            step(model, opt, bank, stage, noise, flat)
    torch.cuda.current_stream().wait_stream(stream)
    g = torch.cuda.CUDAGraph()
    with torch.cuda.graph(g):
        loss = step(model, opt, bank, stage, noise, flat)
    floor, amplitude = (0.000008, 0.000085) if parent else (0.000018, 0.00039)
    for i in range(9, steps + 1):
        lr.fill_(floor + amplitude * (1 + math.cos(i * math.pi / steps)))
        g.replay()
        if i % 500 == 0 or i == 10 or i == steps:
            print(
                i,
                round(loss.item(), 7),
                round(time.perf_counter() - start, 2),
                flush=True,
            )
            if not torch.isfinite(loss):
                raise ValueError("Nonfinite loss")
        if i % 4000 == 0 or i == steps:
            tag = ("f" if flat else "s") if sensor else ("m", "d", "p")[stage]
            torch.save(model.state_dict(), OUT / f"{tag}{width}x{depth}_{i}.pth")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--width", type=int, default=16)
    parser.add_argument("--depth", type=int, default=7)
    parser.add_argument("--steps", type=int, default=16000)
    parser.add_argument("--parent", type=Path)
    parser.add_argument("--peaks", action="store_true")
    parser.add_argument("--sensor", type=Path, help="Static StarThermal BTPK video")
    parser.add_argument("--flat", action="store_true")
    args = parser.parse_args()
    if args.flat and not args.sensor:
        parser.error("--flat requires --sensor")
    if args.sensor and not args.peaks:
        parser.error("--sensor requires --peaks and its parent checkpoint")
    if args.peaks and not args.parent:
        parser.error("--peaks requires a detail checkpoint via --parent")
    if args.steps < 9 or args.depth < 2 or args.width < 1:
        parser.error("Need steps >= 9, depth >= 2 and width >= 1")
    OUT.mkdir(parents=True, exist_ok=True)
    train(
        args.width,
        args.depth,
        args.steps,
        args.parent,
        args.peaks,
        args.sensor,
        args.flat,
    )
