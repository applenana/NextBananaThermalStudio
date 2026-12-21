"""Score cropped references and render same-range review sheets."""

import argparse
import csv
import json
from pathlib import Path

import cv2
import numpy as np

ROOT = Path("build/srlab")


def load(d, name):
    return np.load(d / (name + ".npy"))


def ssim(a, b):
    def smooth(x):
        return cv2.GaussianBlur(x, (11, 11), 1.5)[5:-5, 5:-5]

    x, y = smooth(a), smooth(b)
    num = (2 * x * y + 0.01**2) * (2 * (smooth(a * b) - x * y) + 0.03**2)
    den = (x * x + y * y + 0.01**2) * (
        smooth(a * a) + smooth(b * b) - x * x - y * y + 0.03**2
    )
    return (num / den).mean()


def grad(x):
    return np.stack([cv2.Sobel(x, -1, i, 1 - i, scale=1 / 8) for i in range(2)])


def scores(d, name):
    out = load(d, name)
    x = load(d, "input")
    back = cv2.resize(out, x.shape[::-1], interpolation=cv2.INTER_AREA)
    if (d / "ref.npy").exists():
        a, b = [v[3:-3, 3:-3].astype("d") for v in (out, load(d, "ref"))]
        return {
            "psnr": -10 * np.log10(np.mean((a - b) ** 2)),
            "ssim": ssim(a, b),
            "gradient_rmse": 255 * np.sqrt(np.mean((grad(a) - grad(b)) ** 2)),
        }
    return {
        "roundtrip_mae": 255 * np.abs(back - x).mean(),
        "gradient_rms": 255 * np.sqrt(np.mean(grad(out) ** 2)),
    }


def sheet(rows, filename, root=ROOT):
    def cell(d, n, label):
        a = load(d, n)
        a = cv2.resize(a, (360, 270), interpolation=cv2.INTER_NEAREST)
        b = cv2.copyMakeBorder(
            np.uint8(np.rint(255 * a)), 30, 5, 4, 4, cv2.BORDER_CONSTANT, value=22
        )
        return cv2.putText(
            b, label, (10, 21), cv2.FONT_HERSHEY_SIMPLEX, 0.55, 240, 1, cv2.LINE_AA
        )

    cv2.imwrite(
        str(root / filename),
        np.vstack([np.hstack([cell(*c) for c in row]) for row in rows]),
    )


def main():
    parser = argparse.ArgumentParser()
    methods = parser.add_mutually_exclusive_group()
    methods.add_argument(
        "--real", action="store_true", help="Report compare_real.py results"
    )
    methods.add_argument(
        "--deep", action="store_true", help="Report compare_deep.py results"
    )
    methods.add_argument(
        "--refined", action="store_true", help="Report compare4.py results"
    )
    methods.add_argument(
        "--spatial", action="store_true", help="Report compare5.py results"
    )
    methods.add_argument(
        "--calibrated", action="store_true", help="Report compare6.py results"
    )
    args = parser.parse_args()
    root = Path("build/sr2") if args.real else ROOT
    if args.deep:
        root = Path("build/sr3")
    if args.refined:
        root = Path("build/sr4")

    if args.spatial:
        root = Path("build/sr5")
    if args.calibrated:
        root = Path("build/sr6")
    index = (root / "cases.txt").read_text(encoding="utf8").splitlines()
    catalog = {}
    for group in [
        "native",
        "newplain",
        "newnoisy",
        "newembedded",
        "stripes",
        "bars",
        "area",
        "blur",
        "chart",
        "small",
        "test",
        "soft",
        "noise",
        "val",
        "stress",
        "fresh",
        "random",
        "motion",
        "handheld",
        "plain",
        "noisy",
        "embedded",
    ]:
        folders = [root / d for d in index if d.startswith(group + "_")]
        if not folders:
            continue
        names = sorted(
            set.intersection(*[{p.stem for p in d.glob("*.npy")} for d in folders])
            - {"input", "ref", "chas"}
        )
        for d in folders:
            catalog[d.name] = ["input"] + names + (["ref"] if group != "native" else [])
            for n in catalog[d.name]:
                a = load(d, n)
                if not np.isfinite(a).all():
                    raise ValueError((d, n))
                if not cv2.imwrite(str(d / (n + ".png")), np.uint8(np.rint(a * 255))):
                    raise OSError(d)
        rows = []
        print(group, len(folders))
        for name in names:
            res = [scores(d, name) for d in folders]
            print(
                name, {k: round(float(np.mean([v[k] for v in res])), 5) for k in res[0]}
            )
            rows.extend(
                dict(sample=d.name, model=name, **v) for d, v in zip(folders, res)
            )
        with (root / (group + ".csv")).open("w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=rows[0])
            w.writeheader()
            w.writerows(rows)
        if group == "native":
            columns = (
                ("input", "projected", "auto", "crisp")
                if args.real
                else ("input", "pft_tv_default", "pft_l1", "projected")
            )
            if args.deep:
                columns = ("input", "crisp", "deep", "focus")
            if args.refined:
                columns = ("input", "focus", "resolve", "fine")
                if "board" in names:
                    columns = ("input", "focus", "fine", "board")
            if args.spatial:
                columns = ("input", "pft_tv_default", "fine", "inspect")
            if args.calibrated:
                columns = ("input", "pft_tv_default", "inspect", "calibrated")
            sheet(
                [[(d, n, d.name[-2:] + "  " + n) for n in columns] for d in folders],
                "all.png",
                root,
            )
        for d in folders:
            if args.calibrated:
                cells = [("input", "Input / nearest")]
                if group == "native":
                    cells.append(("pft_tv_default", "PFT TV + default filter"))
                cells.extend(
                    [
                        ("resolve", "Resolve"),
                        ("precision", "Precision"),
                        ("inspect", "Inspect"),
                        ("calibrated", "Calibrated"),
                    ]
                )
                if group != "native":
                    cells.append(("ref", "Reference"))
            elif args.spatial:
                cells = [
                    (
                        "input",
                        "Sensor / nearest" if group == "native" else "Input / nearest",
                    ),
                    ("pft_tv_default", "PFT TV + default filter")
                    if group == "native"
                    else ("resolve", "Resolve / previous"),
                    ("fine", "Fine / previous"),
                ]
                if group == "native":
                    cells.append(("board", "Board / previous"))
                cells.extend([("precision", "Precision"), ("inspect", "Inspect")])
                if group != "native":
                    cells.append(("ref", "Reference"))
            elif args.refined:
                cells = [
                    ("input", "Input / nearest"),
                    ("deep", "Deep / previous"),
                    ("focus", "Focus / previous"),
                    ("resolve", "Resolve"),
                    ("fine", "Fine"),
                    ("pft_tv_default", "PFT TV + default filter")
                    if group == "native"
                    else ("ref", "Reference"),
                ]
                if group == "native" and "board" in names:
                    cells[1] = cells[-1]
                    cells[-1] = ("board", "Board / contacts")
            elif args.deep:
                cells = [
                    ("input", "Input / nearest"),
                    ("pft_tv_default", "PFT TV + default filter")
                    if group == "native"
                    else ("auto", "Previous adaptive"),
                    ("crisp", "Previous contrast"),
                    ("deep", "Deep / reconstruction"),
                    ("motion", "Motion / deblur")
                    if group in ("motion", "handheld")
                    else ("focus", "Focus / display"),
                    ("texture", "Previous texture")
                    if group == "native"
                    else ("ref", "Reference"),
                ]
            elif args.real:
                cells = [
                    (
                        "input",
                        "Sensor / nearest" if group == "native" else "Input / nearest",
                    ),
                    ("pft_tv_default", "PFT TV + default filter")
                    if group == "native"
                    else ("pft_l1", "PFT L1"),
                    ("projected", "Previous CNN + projection"),
                    ("auto", "Adaptive SR"),
                    ("crisp", "Adaptive SR + contrast"),
                    ("texture", "Texture fine-tune")
                    if group == "native"
                    else ("ref", "Reference"),
                ]
            elif group == "native":
                cells = [
                    ("input", "Sensor / nearest"),
                    ("cubic", "Bicubic"),
                    ("pft_tv_default", "PFT TV + default filter"),
                    ("pft_tv_preset", "PFT TV + preset filter"),
                    ("pft_l1", "PFT L1 / raw"),
                    ("projected", "Detail CNN + back-projection"),
                ]
            else:
                cells = [
                    ("input", "Input / nearest"),
                    ("cubic", "Bicubic"),
                    ("pft_tv", "PFT TV"),
                    ("pft_l1", "PFT L1"),
                    ("projected", "Detail CNN + back-projection"),
                    ("ref", "Reference"),
                ]
            sheet(
                [[(d, *v) for v in cells[i : i + 3]] for i in (0, 3)],
                d.name + ".png",
                root,
            )

    template = Path(__file__).with_name("compare.html").read_text(encoding="utf8")
    if args.calibrated:
        from audit5 import main as audit

        audit(
            root, comparisons=(("resolve", "calibrated"), ("precision", "calibrated"))
        )
        template = template.replace("第五轮", "第六轮")
    payload = json.dumps(catalog).replace("<", r"\u003c")
    (root / "compare.html").write_text(
        template.replace("/*DATA*/{}", payload), encoding="utf8"
    )


if __name__ == "__main__":
    main()
