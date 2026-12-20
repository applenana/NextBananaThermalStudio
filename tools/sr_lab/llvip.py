"""Download the fixed, evaluation-only LLVIP subset from LEDFusion."""

from concurrent.futures import ThreadPoolExecutor
from urllib.request import urlopen

import cv2
import numpy as np
from vivid import ROOT

BASE = "https://raw.githubusercontent.com/Pipipitwo/LEDFusion-main/9e3fe4d9d10566b931058cb9cd2abe3ba3a0cb4f/test/LLVIP/ir/"


def get(i):
    dest = ROOT / "blind" / f"{i}.jpg"
    data = (
        dest.read_bytes()
        if dest.exists()
        else urlopen(BASE + dest.name, timeout=45).read()
    )
    a = cv2.imdecode(np.frombuffer(data, "u1"), 0)
    if a is None or a.shape[0] < 270 or a.shape[1] < 360:
        raise ValueError(dest)
    if not dest.exists():
        dest.write_bytes(data)
    return a.shape


if __name__ == "__main__":
    (ROOT / "blind").mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(6) as pool:
        sizes = list(pool.map(get, range(1, 51)))
    print(len(sizes), set(sizes))
