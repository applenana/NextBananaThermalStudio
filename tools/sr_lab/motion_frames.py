"""Additional unseen motion validation. Obtain frames after the first frozen evaluation."""

import json
from concurrent.futures import ThreadPoolExecutor

import numpy as np
from extra_frames import OUT, download, listing


def acquire():
    rng = np.random.default_rng(4727)
    files = listing("val")
    seen = {d["lfs"]["oid"] for _, d in json.loads((OUT / "manifest.json").read_text())}
    seen.update(d["lfs"]["oid"] for d in files[:: max(1, len(files) // 32)][:32])
    (OUT / "unseen").mkdir(exist_ok=True)
    jobs = []
    for i in rng.permutation(len(files)):
        d = files[i]
        if d["lfs"]["oid"] in seen:
            continue
        jobs.append(("unseen", d))
        seen.add(d["lfs"]["oid"])
        if len(jobs) == 48:
            break
    if len(jobs) != 48:
        raise ValueError(len(jobs))
    (OUT / "motion_manifest.json").write_text(json.dumps(jobs))
    with ThreadPoolExecutor(8) as pool:
        for i, _ in enumerate(pool.map(download, jobs), 1):
            if i % 8 == 0:
                print(i, flush=True)


if __name__ == "__main__":
    acquire()
