"""Train the conditioned mobile network from the repository root."""

import argparse
import math
import sys
import time
from pathlib import Path

import torch
from torch import nn
from torch.nn import functional as F

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sr_lab"))
from train_contacts import contacts
from train_deep import degrade
from train_grating import patterns
from train_mobile import OUT, noise_bank, patches
from train_peaks import objects
from train_trace import lines


class BoardSR(nn.Module):
    def __init__(self, w=48, blocks=12):
        super().__init__()
        self.head = nn.Conv2d(3, w, 3, padding=1)
        self.body = nn.ModuleList(
            nn.Sequential(
                nn.Conv2d(w, w, 3, padding=1),
                nn.LeakyReLU(0.1),
                nn.Conv2d(w, w, 3, padding=1),
            )
            for _ in range(blocks)
        )
        self.tail = nn.Sequential(
            nn.Conv2d(w, w, 3, padding=1),
            nn.LeakyReLU(0.1),
            nn.Conv2d(w, 9, 3, padding=1),
        )
        self.stats = nn.Sequential(
            nn.Conv2d(3, 24, 3, padding=1),
            nn.ReLU(),
            nn.Conv2d(24, 24, 3, padding=1),
            nn.ReLU(),
            nn.Conv2d(24, 24, 3, padding=1),
            nn.ReLU(),
        )
        self.cond = nn.Sequential(nn.Conv2d(24, 32, 1), nn.ReLU(), nn.Conv2d(32, w, 1))
        self.row = nn.Conv2d(24, w, 1)
        self.col = nn.Conv2d(24, w, 1)
        self.tag = nn.Conv2d(w, 1, 1)

    def forward(self, x):
        def high(k):
            return x - F.avg_pool2d(x, k, 1, k // 2, count_include_pad=False)

        features = torch.cat([high(3) * 24, high(5) * 12, high(9) * 6], 1)
        h = self.stats(features)
        r = h.mean(3, keepdim=True)
        c = h.mean(2, keepdim=True)
        cond = self.cond(r.mean(2, keepdim=True))
        a = self.head(features) + cond + self.row(r) + self.col(c)
        for block in self.body:
            a = a + 0.2 * block(a)
        y = x + 0.1 * self.tail(a).float()
        return F.pixel_shuffle(y, 3), self.tag(cond).float()


def board_model(state):
    depth = sum(key.startswith("body.") and key.endswith(".0.weight") for key in state)
    model = BoardSR(blocks=depth)
    if depth == 16:
        for i, dilation in enumerate((2, 3, 2), start=6):
            for conv in (model.body[i][0], model.body[i][2]):
                conv.padding = conv.dilation = (dilation, dilation)
    return model


def batch(bank, noise):
    n = 16
    t = bank[torch.randint(len(bank), (n,), device="cuda")].float() / 255
    z = torch.rand(n, 4, 1, 1, device="cuda")
    t = torch.where(z[:, :1] < 0.5, t.transpose(2, 3), t)
    t = torch.where(z[:, 1:2] < 0.5, t.flip(2), t)
    t = torch.where(z[:, 2:3] < 0.5, 1 - t, t)
    t[:2] = patterns(t[:2])
    t[2:3] += lines(1, "cuda")
    t[3:6, :, 24:-24, 24:-24] += (
        torch.cat([contacts(1, "cuda"), objects(2, "cuda", guard=True)]) - 0.5
    )
    t[6:7] = 0.5
    t[6:7, :, 24:-24, 24:-24] += objects(1, "cuda") - 0.5
    t = t.clamp(0, 1)
    x, _, _ = degrade(t, jitter=False, noisy=True)
    line = torch.rand(n, 1, 1, 1, device="cuda") < 0.38
    x = x + line * (
        0.006 * torch.randn_like(x[:, :, :, :1])
        + 0.005 * torch.randn_like(x[:, :, :1, :])
    )
    if noise is not None:
        a = noise[torch.randint(len(noise), (2,), device="cuda")]
        x[14:] += a * (0.008 + 0.082 * z[14:, 3:].square())
    clean = z[:, 3:] < 0.35
    clean[:2] = True
    clean[4:7] = False
    clean[14:] = False
    return torch.where(clean, F.avg_pool2d(t, 3), x).clamp(0, 1), t, clean.float()


def connectors(count):
    """Offset and damaged pad rows with thin traces, mixed polarities and thermal spread."""
    p = torch.rand(14, count, 1, 1, 1, device="cuda")
    (
        angle,
        phase,
        pitch,
        gain,
        bg,
        spread,
        aspect,
        turn,
        offset,
        w,
        tilt,
        cut,
        route,
        amp,
    ) = p
    grid = torch.arange(144, device="cuda") - 71.5
    a = torch.where(
        angle < 0.5,
        torch.round(turn * 4) * 1.570796327 + (tilt - 0.5) * 0.35,
        turn * 3.14159,
    )
    u = grid * a.cos() + grid[:, None] * a.sin() + phase * 16
    v = grid[:, None] * a.cos() - grid * a.sin() + offset * 25
    pitch = 4.2 + pitch * 10
    idx = (u / pitch).round()
    rnd = torch.rand(count, 5, 65, device="cuda")
    r = rnd.gather(2, (idx + 32).long().clamp(0, 64).flatten(2).expand(-1, 5, -1)).view(
        count, 5, 144, 144
    )
    present, shift, length, bright, thick = r.chunk(5, dim=1)
    x = u - idx * pitch + (shift - 0.5) * 1.8
    y = v + aspect * 25 - 15
    valid = (present > 0.16) & (idx.abs() < 2 + gain * 6)
    pad = (x.abs() < pitch * (0.105 + 0.14 * w + 0.07 * thick)) & (
        y.abs() < 7 + 26 * cut + 5 * length
    )
    dx = x - (y - 22).clamp(0, 11) * 0.65
    wire = (dx.abs() < 0.6 + 0.7 * thick) & (y > 4) & (y < 41) & (route < 0.58)
    holes = (dx.square() + (y - 41).square() < 5) & (route < 0.58)
    mask = valid * (pad.float() + wire.float() * 0.52 + holes.float()).clamp(0, 1)
    z = mask * (0.58 + 0.42 * bright) * (0.11 + 0.57 * amp)
    f = torch.arange(-4, 5, device="cuda")
    k = torch.exp(
        -0.5 * (f.square() + f[:, None].square()) / (0.4 + spread * 0.82).square()
    )
    smooth = F.conv2d(
        z.transpose(0, 1), k / k.sum((2, 3), keepdim=True), padding=4, groups=count
    ).transpose(0, 1)
    return 0.12 + 0.3 * bg + smooth


def tuned_batch(bank, noise):
    n = 16
    t = bank[torch.randint(len(bank), (n,), device="cuda")].float() / 255
    z = torch.rand(n, 5, 1, 1, device="cuda")
    t = torch.where(z[:, :1] < 0.5, t.transpose(2, 3), t)
    t = torch.where(z[:, 1:2] < 0.5, t.flip(2), t)
    t[0:3] = connectors(3)
    t[3:4] = patterns(t[3:4])
    t[4:5] += lines(1, "cuda")
    t[5:8, :, 24:-24, 24:-24] += (
        torch.cat([contacts(1, "cuda"), objects(2, "cuda", guard=True)]) - 0.5
    )
    t = torch.where(z[:, 2:3] < 0.5, 1 - t, t).clamp(0, 1)
    x, _, _ = degrade(t, jitter=False, noisy=True)
    line = torch.rand(n, 1, 1, 1, device="cuda") < 0.42
    x = x + line * (
        0.006 * torch.randn_like(x[:, :, :, :1])
        + 0.005 * torch.randn_like(x[:, :, :1, :])
    )
    if noise is not None:
        a = noise[torch.randint(len(noise), (1,), device="cuda")]
        x[15:] += a * (0.008 + 0.07 * z[15:, 4:].square())
    # Preserve fine sensor noise at weak or zero optical blur.
    x[13:15] = F.avg_pool2d(t[13:15], 3) + 0.004 * torch.randn_like(x[13:15])
    clean = z[:, 3:4] < 0.41
    clean[:2] = True
    clean[2:3] = False
    clean[3:4] = True
    clean[6:8] = False
    clean[13:] = False
    return torch.where(clean, F.avg_pool2d(t, 3), x).clamp(0, 1), t, clean.float()


def full_batch(bank, noise):
    n = 6
    t = bank[torch.randint(len(bank), (n,), device="cuda")].float() / 255
    z = torch.rand(n, 6, 1, 1, device="cuda")
    t = torch.where(z[:, :1] < 0.5, t.transpose(2, 3), t)
    t = torch.where(z[:, 1:2] < 0.5, t.flip(2), t)
    # Dense natural and engineered layouts at different temperatures.
    tile = connectors(4)
    tile = torch.where(
        torch.rand(4, 1, 1, 1, device="cuda") < 0.32, patterns(tile), tile
    )
    t[0, 0] = tile.reshape(2, 2, 144, 144).transpose(1, 2).reshape(288, 288)
    marks = objects(4, "cuda", guard=True) - 0.5
    t[1:2, :, 48:240, 48:240] += (
        marks.reshape(2, 2, 96, 96).transpose(1, 2).reshape(192, 192)
    )
    t[2:3, :, 72:216, 72:216] += lines(1, "cuda")
    t = torch.where(z[:, 2:3] < 0.5, 1 - t, t).clamp(0, 1)
    x, _, _ = degrade(t, jitter=False, noisy=True)
    line = z[:, 4:5] < 0.38
    x = x + line * (
        0.006 * torch.randn_like(x[:, :, :, :1])
        + 0.005 * torch.randn_like(x[:, :, :1, :])
    )
    # Include weak row noise and wide sensor noise without conditioning on scene labels.
    if noise is not None:
        patch = noise[torch.randint(len(noise), (4,), device="cuda")]
        patch = patch.reshape(2, 2, 48, 48).transpose(1, 2).reshape(96, 96)
        x[5] += patch * (0.008 + 0.065 * z[5, 5:].square()) * (z[5, 4:5] < 0.28)
    clean = z[:, 3:4] < 0.29
    clean[0:1] = z[0:1, 3:4] < 0.67
    clean[1:2] = False
    clean[3:4] = True
    clean[5:] = False
    return torch.where(clean, F.avg_pool2d(t, 3), x).clamp(0, 1), t, clean.float()


def precise_batch(bank, noise):
    n = 6
    t = bank[torch.randint(len(bank), (n,), device="cuda")].float() / 255
    z = torch.rand(n, 7, 1, 1, device="cuda")
    t = torch.where(z[:, :1] < 0.5, t.transpose(2, 3), t)
    t = torch.where(z[:, 1:2] < 0.5, t.flip(2), t)
    tile = connectors(4)
    tile = torch.where(
        torch.rand(4, 1, 1, 1, device="cuda") < 0.24, patterns(tile), tile
    )
    t[0, 0] = tile.reshape(2, 2, 144, 144).transpose(1, 2).reshape(288, 288)
    marks = objects(4, "cuda", guard=True) - 0.5
    t[1:2, :, 48:240, 48:240] += (
        marks.reshape(2, 2, 96, 96).transpose(1, 2).reshape(192, 192)
    )
    t[2:3, :, 72:216, 72:216] += lines(1, "cuda") * (z[2, 5:] < 0.33).float()[0]
    t = torch.where(z[:, 2:3] < 0.5, 1 - t, t).clamp(0, 1)
    # Mix in smooth, low dynamic range targets with native-like fine noise.
    s = F.avg_pool2d(t[5:], 3, 1, 1, count_include_pad=False)
    s = s + (0.008 + 0.027 * z[5:, 5:6]) * torch.randn_like(s)
    t[5:] = torch.where(z[5:, 4:5] < 0.45, s, t[5:]).clamp(0, 1)
    # Vary optical blur independently from pixel noise and row/column offsets.
    sigma = 0.72 + 0.97 * z[:, 3:4]
    k = torch.arange(-5, 6, device="cuda")
    ker = torch.softmax(-0.5 * (k / sigma).square(), dim=-1)
    a = F.conv2d(F.pad(t, (5, 5, 5, 5), "reflect").transpose(0, 1), ker, groups=n)
    a = F.conv2d(a, ker.transpose(2, 3), groups=n).transpose(0, 1)
    x = F.avg_pool2d(a, 3)
    x = x + (0.005 + 0.018 * z[:, 5:6]) * torch.randn_like(x)
    level = (z[:, 6:] < 0.35).float()
    x = (
        x
        + (0.002 + 0.005 * level) * torch.randn_like(x[:, :, :, :1])
        + 0.005 * level * torch.randn_like(x[:, :, :1, :])
    )
    if noise is not None:
        patch = noise[torch.randint(len(noise), (4,), device="cuda")]
        patch = patch.reshape(2, 2, 48, 48).transpose(1, 2).reshape(96, 96)
        x[4] += patch * (0.006 + 0.065 * z[4, 5:6].square()) * (z[4, 4:5] < 0.35)
    clean = z[:, 4:5] < 0.23
    clean[0:1] = z[0:1, 4:5] < 0.55
    clean[1:2] = False
    clean[3:4] = True
    clean[4:5] = False
    clean[5:] = z[5:, 4:5] < 0.45
    return torch.where(clean, F.avg_pool2d(t, 3), x).clamp(0, 1), t, clean.float()


def refined_batch(bank, noise, adapt=False):
    t = bank[torch.randint(len(bank), (6,), device="cuda")].float() / 255
    z = torch.rand(6, 9, 1, 1, device="cuda")
    t = torch.where(z[:, :1] < 0.5, t.transpose(2, 3), t)
    t = torch.where(z[:, 1:2] < 0.5, t.flip(2), t)
    tile = connectors(4)
    tile = torch.where(
        torch.rand(4, 1, 1, 1, device="cuda") < 0.20, patterns(tile), tile
    )
    t[0, 0] = tile.reshape(2, 2, 144, 144).transpose(1, 2).reshape(288, 288)
    for j in [1, 2]:
        q = objects(9, "cuda", guard=True) - 0.5
        t[j, 0] += q.reshape(3, 3, 96, 96).transpose(1, 2).reshape(288, 288) * (
            z[j, 6] < (0.82 if j == 1 else 0.16)
        )
    t[1:2, :, 72:216, 72:216] += lines(1, "cuda")
    t = torch.where(z[:, 2:3] < 0.5, 1 - t, t).clamp(0, 1)
    # Use a mixture of native texture, simulated sensor data and clean references.
    sim = z[5:, 6:7] < 0.35
    blur = F.avg_pool2d(t[5:], 3, 1, 1, count_include_pad=False)
    simref = (
        blur
        + (0.009 + 0.036 * z[5:, 5:6]) * torch.randn_like(blur)
        + 0.006 * torch.randn_like(blur[:, :, :, :1])
    )
    t[5:] = torch.where(sim, simref, t[5:]).clamp(0, 1)
    sigma = 0.75 + 0.96 * z[:, 3:4]
    k = torch.arange(-5, 6, device="cuda")
    ker = torch.softmax(-0.5 * (k / sigma).square(), dim=-1)
    a = F.conv2d(F.pad(t, (5, 5, 5, 5), "reflect").transpose(0, 1), ker, groups=6)
    a = F.conv2d(a, ker.transpose(2, 3), groups=6).transpose(0, 1)
    x = F.avg_pool2d(a, 3) + (0.005 + 0.018 * z[:, 5:6]) * torch.randn_like(
        t[:, :, ::3, ::3]
    )
    level = (z[:, 7:8] < (0.53 if adapt == "balanced" else 0.4)).float()
    x = (
        x
        + 0.002 * torch.randn_like(x[:, :, :, :1])
        + level
        * (
            (0.003 + 0.007 * z[:, 8:]) * torch.randn_like(x[:, :, :, :1])
            + (0.002 + 0.006 * z[:, 6:7]) * torch.randn_like(x[:, :, :1, :])
        )
    )
    if noise is not None:
        patch = noise[torch.randint(len(noise), (4,), device="cuda")]
        patch = patch.reshape(2, 2, 48, 48).transpose(1, 2).reshape(96, 96)
        x[4] += patch * (0.008 + 0.07 * z[4, 5:6].square()) * (z[4, 4:5] < 0.3)
    clean = z[:, 4:5] < 0.21
    clean[0:1] = z[0:1, 4:5] < 0.45
    clean[1:2] = False
    clean[3:4] = True
    clean[4:5] = False
    clean[5:] = sim
    if adapt == "sensor":
        # Sensor-like HR references include weak fluctuations. Train the network
        # to discriminate them from independent noise introduced after binning.
        noise_map = torch.randn_like(t[5:])
        soft = F.avg_pool2d(noise_map, 3, 1, 1, count_include_pad=False)
        scene = F.avg_pool2d(t[5:], 5, 1, 2, count_include_pad=False)
        t[5:] = (
            scene
            + (0.007 + 0.036 * z[5:, 3:4]) * (noise_map + soft)
            + 0.008 * torch.randn_like(scene[:, :, :, :1])
        ).clamp(0, 1)
        clean[5:] = True
        clean[2:3] = z[2:3, 4:5] < 0.38
    if adapt in ("detail", "thermal", "balanced"):
        # Treat smooth surfaces and thin features equally, avoiding a bias
        # toward the brightest edges. Include gently textured sensor images.
        clean[2:3] = z[2:3, 4:5] < 0.50
        real = F.avg_pool2d(t[5:], 7, 1, 3, count_include_pad=False)
        v = (0.01 + 0.023 * z[5:, 4:5]) * torch.randn_like(real)
        v = (
            v
            + 0.011 * torch.randn_like(real[:, :, :, :1])
            + 0.01 * torch.randn_like(real[:, :, :1, :])
        )
        t[5:] = torch.where(sim, (real + v).clamp(0, 1), t[5:])
        if adapt in ("thermal", "balanced"):
            # Train both polarities of binned sensor data with correlated
            # fluctuations. The clean input here has no additional LR noise.
            u = t[5:]
            s = F.avg_pool2d(u, 3, 1, 1, count_include_pad=False)
            weight = z[5:, 7:8]
            signal = weight * s + (1 - weight) * u
            level = 0.013 + 0.023 * z[5:, 8:]
            v = torch.randn_like(signal)
            v = (
                v
                + 0.37 * torch.randn_like(v[:, :, :, :1])
                + 0.33 * torch.randn_like(v[:, :, :1, :])
            )
            if adapt == "balanced":
                # Keep native-resolution noise separate from post-sampling stripes.
                keep = z[5:, 3:4] < 0.36
                t[5:] = torch.where(keep, (signal + level * v).clamp(0, 1), t[5:])
                clean[5:] = sim | keep
                clean[2:3] = z[2:3, 4:5] < 0.23
            else:
                t[5:] = (signal + level * v).clamp(0, 1)
                clean[5:] = True
    return torch.where(clean, F.avg_pool2d(t, 3), x).clamp(0, 1), t, clean.float()


def step(net, opt, bank, noise, tune, precise, refine, adapt):
    opt.zero_grad(set_to_none=True)
    if refine:
        x, t, clean = refined_batch(bank, noise, adapt)
    else:
        x, t, clean = (
            precise_batch
            if precise
            else full_batch
            if bank.shape[-1] == 288
            else tuned_batch
            if tune
            else batch
        )(bank, noise)
    with torch.autocast("cuda", dtype=torch.bfloat16):
        y, logit = net(x)
    p = 3 if adapt in ("detail", "thermal", "balanced") else 6
    err = (y - t)[:, :, p:-p, p:-p]
    hp = err - F.avg_pool2d(err, 7, 1, 3, count_include_pad=False)
    grad = err.diff(dim=2).abs().mean() + err.diff(dim=3).abs().mean()
    data = (err.square() + 1e-7).sqrt() + 10 * err.square() + 0.22 * hp.abs()
    loss = (
        (data * (1 + clean * 0.6)).mean()
        + 0.26 * grad
        + 0.005 * F.binary_cross_entropy_with_logits(logit, clean)
    )
    loss = loss + 0.25 * (clean * F.avg_pool2d(err, 3).abs()).mean()
    if bank.shape[-1] == 288:
        # Normalize per scene rather than over-weighting high-contrast patterns.
        loss = 0.62 * loss + 0.012 * (err.square().mean((1, 2, 3)) + 1e-6).log().mean()
    if refine:
        loss = (
            0.45 * loss
            + 0.02 * (err.square().mean((1, 2, 3)) + 1e-6).log().mean()
            + 0.17 * grad
        )
    if adapt in ("detail", "thermal", "balanced"):
        loss = loss + 0.014 * (err[2:4].square().mean((1, 2, 3)) + 1e-6).log().mean()
    loss.backward()
    torch.nn.utils.clip_grad_norm_(net.parameters(), 0.12)
    opt.step()
    return loss.detach()


def originals(size):
    """Preserve native contrast at two receptive field sizes."""
    from concurrent.futures import ThreadPoolExecutor

    import cv2
    import numpy as np

    count = 22 if size == 144 else 6
    output = OUT / ("native.npy" if size == 144 else "large.npy")
    if not output.exists():
        folders = ["sr2/m3fd", "sr3/extra", "sr4/train", "sr5/train"]
        files = [p for d in folders for p in sorted((Path("build") / d).glob("*.png"))]
        if len(files) != 1234:
            raise ValueError("Incomplete M3FD training set")

        def read(item):
            i, path = item
            rng = np.random.default_rng(i + 8721)
            t = cv2.imread(str(path), 0)
            if min(t.shape) < size:
                t = cv2.resize(t, (360, 288))
            tiles = []
            for _ in range(count):
                y, x = rng.integers(0, np.array(t.shape) - size + 1)
                tiles.append(t[y : y + size, x : x + size].copy())
            return np.stack(tiles)

        with ThreadPoolExecutor(6) as pool:
            np.save(output, np.concatenate(list(pool.map(read, enumerate(files)))))
    a = np.load(output)
    if a.dtype != np.uint8 or a.shape != (count * 1234, size, size):
        raise ValueError("Invalid sensor crop cache")
    return torch.from_numpy(a).cuda()[:, None]


def train(args):
    torch.manual_seed(9271)
    torch.backends.cudnn.allow_tf32 = True
    state = (
        torch.load(args.parent, map_location="cpu", weights_only=True)
        if args.parent
        else None
    )
    net = (board_model(state) if state else BoardSR()).to(
        "cuda", memory_format=torch.channels_last
    )
    if state:
        net.load_state_dict(state)
    if args.dense:
        from copy import deepcopy

        if len(net.body) != 16:
            raise ValueError("Dense conversion needs the dilated checkpoint")
        for block in net.body[6:9]:
            for conv in (block[0], block[2]):
                conv.dilation = conv.padding = (1, 1)
        extra = deepcopy(net.body[9])
        nn.init.zeros_(extra[2].weight)
        nn.init.zeros_(extra[2].bias)
        net.body.insert(9, extra)
    if args.refine and len(net.body) == 12:
        from copy import deepcopy

        for pos, d in [(6, 2), (7, 3), (8, 2), (9, 1)]:
            block = deepcopy(net.body[0])
            for conv in (block[0], block[2]):
                conv.dilation = conv.padding = (d, d)
            nn.init.zeros_(block[2].weight)
            nn.init.zeros_(block[2].bias)
            net.body.insert(pos, block)
    if args.full or args.precise or args.refine:
        bank = originals(288)
    elif args.tune:
        orig = originals(144)
        bank = torch.cat([orig, orig, orig, patches()])
    else:
        bank = patches()
    noise = (
        torch.from_numpy(noise_bank(args.sensor)).cuda()[:, None]
        if args.sensor
        else None
    )
    print(sum(p.numel() for p in net.parameters()), flush=True)
    lr = torch.tensor(args.lr * 0.4, device="cuda")
    opt = torch.optim.AdamW(net.parameters(), lr=lr, capturable=True, fused=True)
    stream = torch.cuda.Stream()
    stream.wait_stream(torch.cuda.current_stream())
    with torch.cuda.stream(stream):
        for _ in range(8):
            step(
                net, opt, bank, noise, args.tune, args.precise, args.refine, args.adapt
            )
    torch.cuda.current_stream().wait_stream(stream)
    g = torch.cuda.CUDAGraph()
    with torch.cuda.graph(g):
        loss = step(
            net, opt, bank, noise, args.tune, args.precise, args.refine, args.adapt
        )
    start = time.perf_counter()
    for i in range(9, args.steps + 1):
        lr.fill_(0.000008 + args.lr * (1 + math.cos(i * math.pi / args.steps)) * 0.5)
        g.replay()
        if i % 500 == 0 or i == 10:
            print(i, loss.item(), round(time.perf_counter() - start, 2), flush=True)
            if not torch.isfinite(loss):
                raise ValueError("Nonfinite loss")
        if i % 4000 == 0 or i == args.steps:
            torch.save(net.state_dict(), OUT / f"{args.tag}_{i}.pth")


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--sensor", type=Path)
    p.add_argument("--parent", type=Path)
    p.add_argument("--lr", type=float, default=0.00044)
    p.add_argument("--steps", type=int, default=32000)
    p.add_argument("--refine", action="store_true")
    p.add_argument("--dense", action="store_true")
    p.add_argument("--adapt", choices=["detail", "sensor", "thermal", "balanced"])
    p.add_argument("--precise", action="store_true")
    p.add_argument("--full", action="store_true")
    p.add_argument("--tune", action="store_true")
    p.add_argument("--tag", default="board")
    OUT.mkdir(exist_ok=True, parents=True)
    train(p.parse_args())
