"""Per-scene paired bootstrap for the fifth-round comparisons."""

import csv

import numpy as np
from frames5 import OUT


def summarize(
    group, rng, root=OUT, comparisons=(("resolve", "precision"), ("fine", "inspect"))
):
    with (root / (group + ".csv")).open(newline="") as f:
        rows = list(csv.DictReader(f))
    paired = group == "paired"
    keys = (
        ("target_rmse", "outside_rmse", "gain")
        if paired
        else ("psnr", "ssim", "gradient_rmse")
    )
    for old, new in comparisons:

        def by_model(model):
            return {
                r["sample"]: np.array([float(r[k]) for k in keys])
                for r in rows
                if r["model"] == model
            }

        a, b = by_model(old), by_model(new)
        if not a or a.keys() != b.keys():
            raise ValueError(group)
        names = sorted(a)
        before, after = [np.stack([d[n] for n in names]) for d in (a, b)]
        diff = (after - before)[:, 0]
        ci = np.percentile(rng.choice(diff, (10000, len(names))).mean(1), [2.5, 97.5])
        benefit = -diff if paired else diff
        yield dict(
            group=group,
            previous=old,
            model=new,
            count=len(names),
            **{"old_" + k: v for k, v in zip(keys, before.mean(0))},
            **dict(zip(keys, after.mean(0))),
            wins=int(np.sum(benefit > 0)),
            delta=diff.mean(),
            lower=ci[0],
            upper=ci[1],
            worst=names[benefit.argmin()],
            worst_delta=diff[benefit.argmin()],
            median_sample=names[benefit.argsort()[len(names) // 2]],
        )


def main(root=OUT, **kwargs):
    rng = np.random.default_rng(5610)
    cases = (root / "cases.txt").read_text().splitlines()
    groups = sorted({n.split("_")[0] for n in cases} - {"native"})
    results = [
        r for g in [*groups, "paired"] for r in summarize(g, rng, root, **kwargs)
    ]
    with (root / "summary.csv").open("w", newline="") as f:
        writer = csv.DictWriter(
            f, fieldnames=list(dict.fromkeys(k for r in results for k in r))
        )
        writer.writeheader()
        writer.writerows(results)
    for r in results:
        print(
            r["group"],
            r["model"],
            r["wins"],
            r["count"],
            np.round([r["delta"], r["lower"], r["upper"]], 4),
        )


if __name__ == "__main__":
    main()
