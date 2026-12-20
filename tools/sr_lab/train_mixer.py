"""Train a spatial mixer on rendered estimates of the training set only."""

import time

import numpy as np
import torch
from frames4 import OUT
from mix4 import Mix
from refined_sr import RefinedSR
from train_deep import degrade
from train_spots import emitters
from train_texture import local_deviation
from train_trace import lines, scenes


@torch.no_grad()
def bank(sr):
    samples = np.stack(list(scenes(np.random.default_rng(557))), dtype="f")
    dst = torch.empty((21600, 4, 66, 66), device="cuda", dtype=torch.float16)
    for step in range(900):
        t = torch.as_tensor(samples[step * 14 : (step + 1) * 14], device="cuda")[
            :, None
        ]
        extra = emitters(10, "cuda")
        extra[:3] += t[:3, :, 24:-24, 24:-24] - 0.5
        t[:4] += lines(4, "cuda")
        t = torch.cat([t[:, :, 24:-24, 24:-24], extra]).clamp(0, 1)
        x, s, n = degrade(t, noisy=True)
        with torch.autocast("cuda", dtype=torch.float16):
            a = sr.wide(x, s, n)
            b = sr.trace(x, s.clamp_min(1.12), n)
            c = sr.spots(x, s.clamp_min(1.24), n)
        dst[step * 24 : (step + 1) * 24] = torch.cat([a, b, c, t], 1)[
            :, :, 15:-15, 15:-15
        ]
        if step % 150 == 0:
            print("bank", step, flush=True)
    return dst


def train():
    torch.manual_seed(1228)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    sr = RefinedSR(
        OUT, "cuda", "spots_8000", "trace_9000", "wide_6000", None, None, None
    )
    data = bank(sr)
    net = Mix().to("cuda", memory_format=torch.channels_last)
    opt = torch.optim.AdamW(net.parameters(), lr=0.001, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, 8500, eta_min=0.000015)
    for i in range(1, 8501):
        batch = data[torch.randint(len(data), (40,), device="cuda")].float()
        if i % 2:
            batch = batch.flip(2)
        if i % 4 < 2:
            batch = batch.transpose(2, 3)
        if i % 8 < 4:
            batch = 1 - batch
        with torch.autocast("cuda", dtype=torch.bfloat16):
            pred = net(batch[:, :3])[:, :, 6:-6, 6:-6]
        y = batch[:, 3:, 6:-6, 6:-6]
        err = pred - y
        tex = (local_deviation(pred) - local_deviation(y)).abs().mean()
        grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        loss = err.abs().mean() + 0.42 * grad + 7 * err.square().mean() + 0.23 * tex
        opt.zero_grad(set_to_none=True)
        loss.backward()
        opt.step()
        lr.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError("Training diverged")
    torch.save(net.state_dict(), OUT / "mixer.pth")


if __name__ == "__main__":
    train()
