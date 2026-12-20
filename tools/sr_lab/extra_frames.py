"""Obtain a disjoint, fixed set of additional thermal frames from the pinned M3FD revision."""

import hashlib
import json
import time
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPException
from pathlib import Path
from urllib.parse import urlparse
from urllib.request import urlopen

import numpy as np

OUT = Path("build/sr3")
REPO = "WhaleSea00/M3FD_Yolo"
REV = "0ab911c13561c4b87c9fa06661736a42c7622f32"


def listing(split):
    url = f"https://huggingface.co/api/datasets/{REPO}/tree/{REV}/M3FD_IR_YOLO/{split}/images"
    items = []
    while url:
        with urlopen(url, timeout=30) as r:
            items.extend(json.load(r))
            link = r.headers.get("link", "")
        url = link.split(">")[0].strip("<") if 'rel="next"' in link else ""
        if url and urlparse(url).netloc != "huggingface.co":
            raise ValueError(url)
    return sorted(items, key=lambda d: d["path"])


def download(pair, root=OUT):
    subset, item = pair
    path = root / subset / Path(item["path"]).name
    for i in range(4):
        try:
            data = (
                path.read_bytes()
                if path.exists()
                else urlopen(
                    f"https://huggingface.co/datasets/{REPO}/resolve/{REV}/"
                    + item["path"],
                    timeout=65,
                ).read()
            )
            if hashlib.sha256(data).hexdigest() != item["lfs"]["oid"]:
                raise ValueError(path)
            if not path.exists():
                path.write_bytes(data)
            return
        except (OSError, HTTPException):
            if i == 3:
                raise
            time.sleep(2 + i * 4)


def main():
    rng = np.random.default_rng(602)
    jobs = []
    seen = set()
    for subset, split, count in [("extra", "train", 320), ("final", "val", 64)]:
        base = OUT / subset
        base.mkdir(parents=True, exist_ok=True)
        items = listing(split)
        print(split, len(items), flush=True)
        previous = (
            items[:1000:20]
            if split == "train"
            else items[:: max(1, len(items) // 32)][:32]
        )
        seen.update(d["lfs"]["oid"] for d in previous)
        kept = 0
        for i in rng.permutation(len(items)):
            d = items[i]
            if d["lfs"]["oid"] in seen:
                continue
            jobs.append((subset, d))
            seen.add(d["lfs"]["oid"])
            kept += 1
            if kept == count:
                break
        if kept != count:
            raise ValueError(kept)
    (OUT / "manifest.json").write_text(json.dumps(jobs))
    with ThreadPoolExecutor(10) as pool:
        for i, _ in enumerate(pool.map(download, jobs), 1):
            if i % 20 == 0:
                print(i, flush=True)
    print("verified", len(jobs))


if __name__ == "__main__":
    main()
