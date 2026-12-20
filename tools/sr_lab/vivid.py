"""Download only real thermal images. Verify each file against the pinned HF tree."""

import hashlib
import json
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPException
from pathlib import Path
from urllib.request import urlopen

ROOT = Path("build/sr2")
REPO = "robotflowlabs/anima-thermal-synthetic"
SHA = "4436fe909bdd5971810f900dfe142e54e3bb87c3"
VALIDATION = "--validation" in sys.argv
EXTRA = VALIDATION or "--m3fd" in sys.argv
if EXTRA:
    REPO = "WhaleSea00/M3FD_Yolo"
    SHA = "0ab911c13561c4b87c9fa06661736a42c7622f32"
subset = "validation" if VALIDATION else ("m3fd" if EXTRA else "vivid")


def fetch(d):
    p = ROOT / subset / Path(d["path"]).name
    for i in range(3):
        try:
            data = (
                p.read_bytes()
                if p.exists()
                else urlopen(
                    f"https://huggingface.co/datasets/{REPO}/resolve/{SHA}/"
                    + d["path"],
                    timeout=70,
                ).read()
            )
            if hashlib.sha256(data).hexdigest() != d["lfs"]["oid"]:
                raise ValueError(p)
            if not p.exists():
                p.write_bytes(data)
            return True
        except (OSError, HTTPException) as err:
            if i == 2:
                print(p, err, flush=True)
            else:
                time.sleep(2 + i * 2)
    return False


if __name__ == "__main__":
    (ROOT / subset).mkdir(parents=True, exist_ok=True)
    url = f"https://huggingface.co/api/datasets/{REPO}/tree/{SHA}/train/vivid/thermal_real"
    if EXTRA:
        url = f"https://huggingface.co/api/datasets/{REPO}/tree/{SHA}/M3FD_IR_YOLO/train/images"
    if VALIDATION:
        url = url.replace("/train/", "/val/")
    files = json.load(urlopen(url, timeout=25))
    if not VALIDATION and len(files) != (1000 if EXTRA else 399):
        raise ValueError(len(files))
    files.sort(key=lambda d: d["path"])
    if VALIDATION:
        files = files[:: max(1, len(files) // 32)][:32]
    elif EXTRA:
        files = files[::20]
    with ThreadPoolExecutor(10) as pool:
        count = 0
        for i, ok in enumerate(pool.map(fetch, files), 1):
            count += ok
            if i % 25 == 0:
                print(i, count, flush=True)
    print("verified", count)
    if count != len(files):
        raise RuntimeError("Incomplete dataset, rerun to resume")
