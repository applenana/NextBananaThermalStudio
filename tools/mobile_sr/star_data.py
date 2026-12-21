"""Read 120x90 StarThermal recordings locally, skipping RGB and duplicate frames."""

import json
import struct

import numpy as np


def recording(path):
    with path.open("rb") as f:
        magic, version, kind, _, length = struct.unpack("<4sHBBI", f.read(12))
        if (magic, version, kind) != (b"BTPK", 2, 1) or length > 1048576:
            raise ValueError("Expected a BTPK v2 video")
        meta = json.loads(f.read(length))
        if (meta["thermalW"], meta["thermalH"]) != (120, 90):
            raise ValueError("Expected a 120x90 recording")
        frames = []
        seen = set()
        for _ in range(meta["frameCount"]):
            mask, _ts = struct.unpack("<HQ", f.read(10))
            if mask & ~3:
                raise ValueError("Unknown frame slot")
            if mask & 1:
                if struct.unpack("<I", f.read(4))[0] != 43200:
                    raise ValueError("Invalid thermal length")
                data = f.read(43200)
                if data not in seen:
                    seen.add(data)
                    frames.append(np.frombuffer(data, "<f4").reshape(90, 120))
            if mask & 2:
                f.seek(struct.unpack("<I", f.read(4))[0], 1)
        if f.read(8) != b"BTPK_END" or not frames or not np.isfinite(frames).all():
            raise ValueError("Invalid recording")
    return np.stack(frames)


def noise_bank(path):
    # Only use consecutive differences from a static shot. Remove global drift
    # but retain the sensor's spatial correlations, including line noise.
    diff = np.diff(recording(path), axis=0)
    diff -= diff.mean(axis=(1, 2), keepdims=True)
    sd = diff.std(axis=(1, 2), keepdims=True)
    keep = ((sd > 0.03) & (sd < 0.32)).ravel()
    if keep.sum() < 8:
        raise ValueError("Need more stationary frames")
    z = (diff[keep] / sd[keep]).clip(-4, 4)
    return np.stack(
        [a[y : y + 48, x : x + 48] for a in z for y in (0, 21, 42) for x in (0, 36, 72)]
    )
