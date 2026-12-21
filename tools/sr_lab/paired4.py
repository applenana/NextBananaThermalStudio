"""Compare recovered hot/cold signals with the same scene without the inserted objects."""

import csv

import numpy as np
from frames4 import OUT


def main(
    root=OUT,
    count=96,
    prefix="",
    methods=("cubic", "deep", "focus", "motion", "resolve", "fine"),
):
    results = []
    samples = sorted(d for d in root.glob(prefix + "embedded_*") if d.is_dir())
    if len(samples) != count:
        raise ValueError("Expected a complete --final comparison")
    for d in samples:
        other = root / d.name.replace("embedded_", "noisy_")
        ref = np.load(d / "ref.npy") - np.load(other / "ref.npy")
        affected = np.abs(ref) > 0.015
        flat = np.abs(ref) < 1e-6
        for method in methods:
            dy = np.load(d / (method + ".npy")) - np.load(other / (method + ".npy"))
            error = (dy - ref) * 255
            gain = np.sum(dy * ref) / np.sum(ref * ref)
            results.append(
                {
                    "sample": d.name,
                    "model": method,
                    "gain": float(gain),
                    "target_rmse": float(np.sqrt(np.mean(error[affected] ** 2))),
                    "outside_rmse": float(np.sqrt(np.mean(error[flat] ** 2))),
                }
            )
    with (root / "paired.csv").open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=results[0])
        writer.writeheader()
        writer.writerows(results)
    for model in sorted({x["model"] for x in results}):
        rows = [x for x in results if x["model"] == model]
        print(
            model,
            {
                key: round(float(np.mean([x[key] for x in rows])), 4)
                for key in ["gain", "target_rmse", "outside_rmse"]
            },
        )


if __name__ == "__main__":
    main()
