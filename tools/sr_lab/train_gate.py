"""Noise presence, level and blur on full-frame thermal crops with a hard clean class."""

import time

import cv2
import numpy as np
import torch
from frames4 import OUT as FOUR
from frames4 import PREVIOUS, ROOT
from frames5 import OUT as FIVE
from frames6 import OUT
from thermal_sr import Degradation
from torch.nn import functional as F
from train_deep import degrade
from upscale import WEIGHTS


def frames(rng):
    for folder in (ROOT / "m3fd", PREVIOUS / "extra", FOUR / "train", FIVE / "train"):
        for p in sorted(folder.glob("*.png")):
            im = cv2.imread(str(p), 0).astype("f") / 255
            for _ in range(6):
                w = min(
                    im.shape[1],
                    4 * im.shape[0] // 3,
                    int(rng.choice([360, 360, 400, 480, 560])),
                )
                h = 3 * w // 4
                y, x = rng.integers(0, np.array(im.shape) - [h, w] + 1)
                yield cv2.resize(
                    im[y : y + h, x : x + w], (360, 270), interpolation=cv2.INTER_AREA
                )


def train():
    start = time.monotonic()
    torch.manual_seed(4963)
    torch.backends.cudnn.allow_tf32 = True
    model = Degradation()
    model.load_state_dict(
        torch.load(WEIGHTS / "calibrate.pth", weights_only=True, map_location="cpu")
    )
    model.body[-1] = torch.nn.Conv2d(32, 3, 1)
    model.to("cuda", memory_format=torch.channels_last)
    data = torch.tensor(
        np.stack(list(frames(np.random.default_rng(5931)))), device="cuda"
    )[:, None]
    steps = 9000
    opt = torch.optim.AdamW(model.parameters(), lr=0.00038, fused=True)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.00001)
    print(len(data), time.monotonic() - start, flush=True)
    for i in range(1, steps + 1):
        t = data[torch.randint(len(data), (16,), device="cuda")]
        if i % 2:
            t = t.transpose(2, 3)
        if i % 4 < 2:
            t = t.flip(2)
        if i % 8 < 4:
            t = 1 - t
        gain, offset, mode, r, c = torch.rand((16, 5, 1, 1), device="cuda").chunk(5, 1)
        t = (
            (t - t.mean((2, 3), keepdim=True)) * (0.65 + 1.1 * gain)
            + 0.18
            + 0.64 * offset
        ).clamp(0, 1)
        x, s, n = degrade(t, jitter=False, noisy=True)
        line = mode > 0.76
        row = (0.002 + r * 0.008) * line
        col = (0.002 + c * 0.006) * line
        x = (
            x
            + row * torch.randn_like(x[:, :, :, :1])
            + col * torch.randn_like(x[:, :, :1, :])
        ).clamp(0, 1)
        clean = mode < 0.32
        x = torch.where(clean, F.avg_pool2d(t, 3), x)
        s = s * (~clean)
        n = (n.square() + row.square() + col.square()).sqrt() * (~clean)
        out = model(x)
        loss = 0.4 * F.smooth_l1_loss(out[:, 0], s.flatten(), beta=0.15)
        loss = loss + F.smooth_l1_loss(out[:, 1], 65 * n.flatten(), beta=0.05)
        loss = loss + 0.30 * F.binary_cross_entropy_with_logits(
            out[:, 2], (~clean).flatten().float()
        )
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.4)
        opt.step()
        schedule.step()
        if i % 500 == 0 or i == 1:
            print(i, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError(i)
        if i % 3000 == 0:
            torch.save(model.state_dict(), OUT / f"gate_{i}.pth")


if __name__ == "__main__":
    train()
