import sys
from pathlib import Path

import cv2
import numpy as np
import torch
import torch.nn.functional as F
from torch import nn


def net():
    layers = []
    for i in range(7):
        layers += [
            nn.Conv2d(1 if i == 0 else 32, 32, 3, padding=1, bias=False),
            nn.LeakyReLU(0.1),
        ]
    return nn.Sequential(
        *layers, nn.Conv2d(32, 9, 3, padding=1, bias=False), nn.PixelShuffle(3)
    )


def predict(model, x):
    a = F.pad(x, (8,) * 4, "replicate")
    base = F.interpolate(a, scale_factor=3, mode="bicubic", align_corners=False)
    # The 8 convolutions see the edge of the halo. Do not pool in zeros there.
    high = a - F.avg_pool2d(a, 3, 1, 1, count_include_pad=False)
    return (base + model(high))[..., 24:-24, 24:-24]


def patches(detail, seed=417):
    rng = np.random.default_rng(seed)
    for _ in range(4096):
        t = cv2.resize(
            rng.uniform(0.15, 0.85, (4, 4)).astype("f"),
            (96, 96),
            interpolation=cv2.INTER_CUBIC,
        )
        for _ in range(18):
            p = tuple(rng.integers(0, 96, 2).tolist())
            color = float(rng.uniform())
            sz = tuple(rng.integers(2, 50, 2).tolist())
            angle = float(rng.uniform(0, 180.0))
            if rng.random() < 0.3:
                cv2.ellipse(t, p, sz, angle, 0, 360, color, -1)
            else:
                corners = cv2.boxPoints((p, sz, angle))
                cv2.fillConvexPoly(t, np.int32(corners), color)
        t = cv2.GaussianBlur(t, (0, 0), rng.uniform(0.45, 2.2)).clip(0, 1)
        s = rng.choice(
            [0.0, 0.0, 0.0, 0.45, 0.75, 0.95]
            if detail
            else [0.0, 0.0, 0.6, 1.0, 1.35, 1.65]
        )
        a = cv2.GaussianBlur(t, (0, 0), s) if s else t
        a = cv2.resize(a, (32, 32), interpolation=cv2.INTER_AREA)
        a += rng.normal(0, rng.uniform(0, 0.003 if detail else 0.012), a.shape)
        yield a.clip(0, 1), t


if __name__ == "__main__":
    Path("build/srlab").mkdir(parents=True, exist_ok=True)
    detail = "--detail" in sys.argv
    torch.manual_seed(417)
    print(torch.cuda.get_device_name())
    torch.backends.cudnn.allow_tf32 = True
    model = net().to("cuda", memory_format=torch.channels_last)
    optim = torch.optim.AdamW(model.parameters(), lr=0.001, fused=True)
    steps = 5600
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(optim, steps, eta_min=0.00005)
    inputs, targets = [
        torch.tensor(np.stack(t), device="cuda")[:, None] for t in zip(*patches(detail))
    ]
    for i in range(steps):
        idx = torch.randint(len(inputs), (48,), device="cuda")
        x, y = inputs[idx], targets[idx]
        if i % 2:
            x, y = x.transpose(2, 3), y.transpose(2, 3)
        if i % 4 < 2:
            x, y = x.flip(2), y.flip(2)
        err = (predict(model, x) - y)[:, :, 6:-6, 6:-6]
        loss = err.abs().mean() + 0.25 * (
            err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        )
        optim.zero_grad(set_to_none=True)
        loss.backward()
        optim.step()
        lr.step()
        if (i + 1) % 400 == 0 or i == 0:
            print(i + 1, float(loss.detach()))
            torch.save(
                model.state_dict(),
                "build/srlab/detail.pth" if detail else "build/srlab/local.pth",
            )
