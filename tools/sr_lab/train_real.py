"""Train on real 16-bit frames plus procedurally generated structure patches."""

import sys
import time

import cv2
import numpy as np
import torch
from thermal_sr import Degradation, ThermalSR
from vivid import ROOT


def targets(rng, extended):
    files = sorted((ROOT / "vivid").glob("*.png"))
    if len(files) != 399:
        raise ValueError("Run vivid.py first")
    for f in files:
        im = cv2.imread(str(f), -1)
        if im.dtype != np.uint16 or im.ndim != 2:
            raise ValueError(f)
        im = im.astype("f")
        lo, hi = np.percentile(im, [0.2, 99.8])
        im = ((im - lo) / max(hi - lo, 1)).clip(0, 1)
        for _ in range(48):
            y, x = rng.integers(0, np.array(im.shape) - 95)
            t = im[y : y + 96, x : x + 96]
            contrast = (
                rng.uniform(0.7, 1.5)
                if rng.random() < 0.65
                else min(4, 0.7 / (np.ptp(t) + 0.03))
            )
            yield ((t - t.mean()) * contrast + rng.uniform(0.2, 0.8)).clip(0, 1)
    if extended:
        files = sorted((ROOT / "m3fd").glob("*.png"))
        if len(files) != 50:
            raise ValueError("Run vivid.py --m3fd first")
        for f in files:
            im = cv2.imread(str(f), 0).astype("f") / 255
            for _ in range(384):
                w = int(rng.choice([96, 144, 192, 240]))
                y, x = rng.integers(0, np.array(im.shape) - w + 1)
                t = cv2.resize(
                    im[y : y + w, x : x + w], (96, 96), interpolation=cv2.INTER_AREA
                )
                yield (
                    (t - t.mean()) * rng.uniform(0.6, 1.9) + rng.uniform(0.2, 0.8)
                ).clip(0, 1)
    for _ in range(6144):
        t = cv2.resize(
            rng.uniform(0.15, 0.65, (4, 4)).astype("f"),
            (96, 96),
            interpolation=cv2.INTER_CUBIC,
        )
        for _ in range(8):
            x, y = rng.integers(0, 96, 2).tolist()
            color = float(rng.random())
            if rng.random() < 0.35:
                cv2.circle(t, (x, y), int(rng.integers(1, 10)), color, -1)
            else:
                dx, dy = rng.integers(-50, 51, 2).tolist()
                width = int(rng.integers(1, 8))
                for j in range(int(rng.integers(1, 7))):
                    cv2.line(t, (x, y), (x + dx, y + dy), color, width)
                    x += width * 2 + 1
        yield cv2.GaussianBlur(t, (0, 0), rng.uniform(0.45, 1.2)).clip(0, 1)


def dataset(extended, sensor):
    rng = np.random.default_rng(921 if sensor else (785 if extended else 287))
    xs, ys, conditions = [], [], []
    for t in targets(rng, extended):
        blur = rng.uniform(0.45, 1.85) if rng.random() < 0.6 else 0.0
        noise = 0.032 * rng.random() ** 2 if rng.random() < 0.85 else 0.0
        if sensor:
            if rng.random() < 0.6:
                noise = rng.uniform(0.008, 0.033)
                blur = rng.uniform(0.7, 1.8)
            # Break the axis-aligned prior and model smooth thermal gradients.
            if rng.random() < 0.4:
                t = cv2.warpAffine(
                    t,
                    cv2.getRotationMatrix2D((48.0, 48.0), rng.uniform(-45, 45), 1.0),
                    (96, 96),
                    borderMode=cv2.BORDER_REFLECT,
                )
            if rng.random() < 0.55:
                t = cv2.GaussianBlur(t, (0, 0), rng.uniform(0.55, 1.6))
            if rng.random() < 0.4:
                t = (
                    t
                    + cv2.resize(
                        rng.normal(0, 0.05, (5, 5)).astype("f"),
                        (96, 96),
                        interpolation=cv2.INTER_CUBIC,
                    )
                ).clip(0, 1)
        a = cv2.GaussianBlur(t, (0, 0), blur) if blur else t
        low = cv2.resize(a, (32, 32), interpolation=cv2.INTER_AREA)
        low += rng.normal(0, noise, low.shape)
        low += rng.normal(0, noise * rng.uniform(0, 0.25), (1, 32))
        if sensor:
            low += rng.normal(0, noise * rng.uniform(0, 0.3), (32, 1))
            low += rng.normal(0, noise * rng.uniform(0, 0.3), (1, 32))
        xs.append(low.clip(0, 1))
        ys.append(t)
        conditions.append([blur, noise])
    return [
        torch.as_tensor(np.array(v, dtype="f"), device="cuda").reshape(-1, 1, w, w)
        for v, w in [(xs, 32), (ys, 96)]
    ], torch.tensor(conditions, device="cuda", dtype=torch.float32)


def train_estimator(inputs, params):
    model = Degradation().to("cuda", memory_format=torch.channels_last)
    opt = torch.optim.AdamW(model.parameters(), lr=0.0008, fused=True)
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, 6000, eta_min=0.00002)
    for i in range(6000):
        idx = torch.randint(len(inputs), (96,), device="cuda")
        x = inputs[idx]
        if i % 2:
            x = x.transpose(2, 3)
        if i % 4 < 2:
            x = x.flip(2)
        if i % 8 < 4:
            x = 1 - x
        pred = model(x)
        err = pred - params[idx] * params.new_tensor([1, 65])
        loss = (err.abs() + 0.3 * err.square()).mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        opt.step()
        lr.step()
        if (i + 1) % 500 == 0:
            print("estimator", i + 1, loss.item(), flush=True)
    torch.save(model.state_dict(), ROOT / "estimate.pth")


def train():
    sensor = "--sensor" in sys.argv
    extended = sensor or "--extended" in sys.argv
    stage = "sensor" if sensor else ("extended" if extended else "vivid")
    torch.manual_seed(287)
    torch.backends.cudnn.allow_tf32 = True
    start = time.monotonic()
    model = ThermalSR().to("cuda", memory_format=torch.channels_last)
    if extended:
        model.load_state_dict(
            torch.load(
                ROOT / ("extended_9600.pth" if sensor else "vivid_9600.pth"),
                weights_only=True,
                map_location="cpu",
            )
        )
    opt = torch.optim.AdamW(
        model.parameters(),
        lr=0.00016 if sensor else (0.00025 if extended else 0.0006),
        fused=True,
    )
    steps = 9600
    lr = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=0.000015)
    (inputs, targets_hr), params = dataset(extended, sensor)
    if extended and not sensor:
        train_estimator(inputs, params)
    print("patches", len(inputs), "seconds", time.monotonic() - start)
    for step in range(1, steps + 1):
        idx = torch.randint(len(inputs), (32,), device="cuda")
        x, y = inputs[idx], targets_hr[idx]
        if step % 2:
            x, y = x.transpose(2, 3), y.transpose(2, 3)
        if step % 4 < 2:
            x, y = x.flip(2), y.flip(2)
        if step % 8 < 4:
            x, y = 1 - x, 1 - y
        s, n = params[idx].view(-1, 2, 1, 1).chunk(2, dim=1)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            err = (model(x, s, n) - y)[:, :, 9:-9, 9:-9].float()
        loss = err.abs().mean() + 0.4 * (
            err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
        )
        if sensor:
            loss = loss + 2.5 * err.square().mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 0.1)
        opt.step()
        lr.step()
        if step % 400 == 0 or step == 1:
            print(step, loss.item(), round(time.monotonic() - start, 1), flush=True)
            if not torch.isfinite(loss):
                raise ValueError("Training diverged")
            if step % 2400 == 0:
                torch.save(model.state_dict(), ROOT / f"{stage}_{step}.pth")


if __name__ == "__main__":
    train()
