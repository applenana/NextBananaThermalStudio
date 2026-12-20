"""Extra train and validation images, excluding earlier draws from M3FD."""

import hashlib
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import cv2
import numpy as np
from extra_frames import OUT as PREVIOUS
from extra_frames import download, listing
from vivid import ROOT

OUT = Path("build/sr4")


def verify():
    seen = set()
    for folder, count in [
        (ROOT / "m3fd", 50),
        (ROOT / "validation", 32),
        (PREVIOUS / "extra", 320),
        (PREVIOUS / "final", 64),
        (PREVIOUS / "unseen", 48),
        (OUT / "train", 480),
        (OUT / "holdout", 96),
    ]:
        files = sorted(folder.glob("*.png"))
        if len(files) != count:
            raise ValueError(folder)
        for path in files:
            im = cv2.imread(str(path), 0)
            digest = hashlib.sha256(im.tobytes()).digest()
            if digest in seen:
                raise ValueError(path)
            seen.add(digest)
    print("distinct", len(seen))


def main():
    rng = np.random.default_rng(51423)
    seen = {
        hashlib.sha256(p.read_bytes()).hexdigest()
        for folder in [
            ROOT / "m3fd",
            ROOT / "validation",
            PREVIOUS / "extra",
            PREVIOUS / "final",
            PREVIOUS / "unseen",
        ]
        for p in folder.glob("*.png")
    }
    jobs = []
    for split, folder, count in [("val", "holdout", 96), ("train", "train", 480)]:
        (OUT / folder).mkdir(parents=True, exist_ok=True)
        files = listing(split)
        kept = 0
        for i in rng.permutation(len(files)):
            d = files[i]
            if d["lfs"]["oid"] in seen:
                continue
            jobs.append((folder, d))
            seen.add(d["lfs"]["oid"])
            kept += 1
            if kept == count:
                break
        if kept != count:
            raise ValueError(kept)
    (OUT / "manifest.json").write_text(json.dumps(jobs))
    with ThreadPoolExecutor(10) as pool:
        for i, _ in enumerate(pool.map(lambda j: download(j, OUT), jobs), 1):
            if i % 24 == 0:
                print(i, flush=True)
    verify()


if __name__ == "__main__":
    main()
