"""Fresh validation set for the residual refinement."""

import hashlib
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import frames4
import frames5
import numpy as np
from extra_frames import download, listing

OUT = Path("build/sr6")


def verify():
    frames4.verify(
        [
            (frames5.OUT / "train", 384),
            (frames5.OUT / "holdout", 128),
            (OUT / "holdout", 144),
        ]
    )


def main():
    folders = [
        frames4.ROOT / "m3fd",
        frames4.ROOT / "validation",
        frames4.PREVIOUS / "extra",
        frames4.PREVIOUS / "final",
        frames4.PREVIOUS / "unseen",
        frames4.OUT / "train",
        frames4.OUT / "holdout",
        frames5.OUT / "train",
        frames5.OUT / "holdout",
    ]
    seen = {
        hashlib.sha256(p.read_bytes()).hexdigest()
        for f in folders
        for p in f.glob("*.png")
    }
    files = listing("val")
    jobs = []
    for i in np.random.default_rng(61240).permutation(len(files)):
        d = files[i]
        if d["lfs"]["oid"] in seen:
            continue
        seen.add(d["lfs"]["oid"])
        jobs.append(("holdout", d))
        if len(jobs) == 144:
            break
    (OUT / "holdout").mkdir(parents=True, exist_ok=True)
    (OUT / "manifest.json").write_text(json.dumps(jobs))
    with ThreadPoolExecutor(10) as pool:
        for i, _ in enumerate(pool.map(lambda j: download(j, OUT), jobs), 1):
            if i % 24 == 0:
                print(i, flush=True)
    verify()


if __name__ == "__main__":
    main()
