"""Optional ChaSNet test. Supply the three upstream files in build/srlab."""

import hashlib
import time
from pathlib import Path

import cv2
import numpy as np
import torch
from torch.nn import functional as F

root = Path("build/srlab")
checks = {
    "block.py": "f8ad9827ed6cd5cde3676fefacc611aa7f231090b81e6100bd7273fbde15e2cf",
    "196000_G.pth": "0e4542642f185c21ec6a58910ca32ef695edd70acf2cb3429213acf949377f00",
    "68000_G.pth": "47199edf100aee66b9f645d91770ba16e19099aadb9fc0929c1e9ccf36f0d8f7",
}


def checked(file):
    data = (root / file).read_bytes()
    if hashlib.sha256(data).hexdigest() != checks[file]:
        raise ValueError("Unexpected upstream file: " + file)
    return data


@torch.inference_mode()
def main():
    # Pinned upstream module. The torchvision.ops import is unused.
    scope = {}
    exec(checked("block.py").replace(b"import torchvision.ops as ops", b""), scope)  # noqa: S102 - hash pinned above
    models = []
    for cls, file in [("VKGen", "196000_G.pth"), ("VKGen2", "68000_G.pth")]:
        import io

        state = torch.load(
            io.BytesIO(checked(file)), map_location="cpu", weights_only=True
        )
        m = scope[cls](3, 64)
        m.load_state_dict(
            {k.removeprefix("model."): v for k, v in state.items()}, strict=True
        )
        models.append(m.eval().cuda())
    # OUR_model.test switches only the first generator to eval mode.
    models[1].train()
    times = []
    for d in sorted((root / "cases.txt").read_text().splitlines()):
        f = root / d / "input.npy"
        x = np.load(f)
        h, w = x.shape
        start = time.perf_counter()
        a = torch.from_numpy(x)[None, None].cuda().repeat(1, 3, 1, 1)
        a = F.pad(a, (0, -w % 4, 0, -h % 4), "reflect")
        y = (models[0](a) + models[1](a)) * 0.5
        out = y[0, :, : 2 * h, : 2 * w].mean(0).clamp(0, 1).cpu().numpy()
        if x.shape == (90, 120):
            times.append((time.perf_counter() - start) * 1000)
        if not np.isfinite(out).all():
            raise ValueError(f)
        np.save(
            f.parent / "chas_author.npy",
            cv2.resize(out, (3 * w, 3 * h), interpolation=cv2.INTER_CUBIC).clip(0, 1),
        )
    print("ChaSNet median ms", np.median(times[2:]))


if __name__ == "__main__":
    main()
