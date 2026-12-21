"""Replay the six rounds on frozen M3FD measurements and export an offline viewer."""

import argparse
import base64
import csv
import hashlib
import json
import sys
from pathlib import Path

import cv2
import numpy as np
import torch
from bench import cubic
from calibrated_sr import CalibratedSR, LiveSR
from deep_sr import DeepSR
from frames6 import OUT
from refined_sr import RefinedSR
from report import ssim
from spatial_sr import SpatialSR
from thermal_sr import WEIGHTS, AdaptiveSR
from upscale import Upscaler, project

# Columns are not independently normalized. All models share the exact
# floating-point observations from compare6.py, before display quantization.
CASES = {
    "newnoisy_01770": "c97b6c35aafc96af36b219a47b3036e47f723c3dc4b45ba78ebad32040005fcb",
    "newnoisy_00863": "1f125049b872a62ed70e022fa14148427a01b7b5721992357aa353a198b3116f",
    "newnoisy_01518": "f52ba4bd78742711e63844c98deace13d3e6a5ec402e4a512e174ae7feab115c",
    "newnoisy_02875": "1b193bb821396a5b712b9720e8456a153d6d29f6747994a4f95b9e09e7e59b24",
    "stripes_02654": "b07e88ba5c56953cb82f3ecf8549f67f8899e5f15dbeddb6da5764e555a09ab6",
    "stripes_02124": "7287a8941f09bd0aed7a268a91dfee19c473a935151b5f227e5e51a8f20d5500",
}


def methods(device, pft):
    detail = Upscaler("detail", device)
    auto = AdaptiveSR(WEIGHTS, device)
    deep = DeepSR(WEIGHTS, device)
    refined = RefinedSR(device=device)
    spatial = SpatialSR(device)
    models = {
        "Bicubic": cubic,
        "Local": Upscaler("local", device),
        "Detail": detail,
        "Projected": lambda x: project(x, detail(x)),
        "Clean": lambda x: auto(x, "clean"),
        "Crisp": lambda x: auto(x, "crisp"),
        "Texture": AdaptiveSR(WEIGHTS, device, "texture"),
        "Auto": auto,
        "Motion": lambda x: deep(x, "motion"),
        "Focus": lambda x: deep(x, "focus"),
        "Deep": deep,
        "Board": lambda x: refined(x, "board"),
        "Fine": lambda x: refined(x, "fine"),
        "Resolve": refined,
        "Precision": spatial,
        "Inspect": lambda x: spatial(x, "inspect"),
        "Live": LiveSR(device),
        "Calibrated": CalibratedSR(device),
    }
    if pft:
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "photo_ai"))
        from legacy_pft import Engine

        engine = Engine(pft, device)
        models["PFT TV"] = lambda x: engine.infer("pft_tv", x)[0]
    return models


def pack(values):
    if not 0 <= values.min() <= values.max() <= 1:
        raise ValueError("Invalid intensity")
    return base64.b64encode(np.rint(255 * values).astype("u1").tobytes()).decode(
        "ascii"
    )


def observations():
    files = json.loads((OUT / "manifest.json").read_text(encoding="utf8"))
    hashes = {Path(d["path"]).stem: d["lfs"]["oid"] for _, d in files}
    for name, digest in CASES.items():
        key = name.split("_")[1]
        raw = (OUT / "holdout" / (key + ".png")).read_bytes()
        if hashlib.sha256(raw).hexdigest() != hashes[key]:
            raise ValueError("Unexpected M3FD file " + key)
        full = cv2.imdecode(np.frombuffer(raw, "u1"), cv2.IMREAD_GRAYSCALE)
        y, x = (np.array(full.shape) - [270, 360]) // 2
        ref = np.load(OUT / name / "ref.npy")
        obs = np.load(OUT / name / "input.npy")
        np.testing.assert_array_equal(
            ref, full[y : y + 270, x : x + 360].astype("f") / 255
        )
        if (
            obs.shape != (90, 120)
            or hashlib.sha256(obs.tobytes()).hexdigest() != digest
        ):
            raise ValueError("Observation changed. Reproduce compare6.py for " + key)
        yield name, obs, ref


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=Path("build/sr-atlas"))
    parser.add_argument(
        "--pft", type=Path, help="Optional historical PFT weight folder"
    )
    args = parser.parse_args()
    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    device = "cuda" if torch.cuda.is_available() else "cpu"
    models = methods(device, args.pft)
    rows, scores = [], []
    for name, obs, ref in observations():
        print(device, name, flush=True)
        row = {
            "id": name,
            "pixels": {"ref": pack(ref), "input": pack(obs)},
            "scores": {},
        }
        a = ref[3:-3, 3:-3].astype("d")
        for label, model in models.items():
            out = model(obs.copy())
            if out.shape != ref.shape:
                raise ValueError(label)
            row["pixels"][label] = pack(out)
            b = out[3:-3, 3:-3].astype("d")
            psnr = -10 * np.log10(np.mean((a - b) ** 2))
            pair = [round(float(psnr), 5), round(float(ssim(a, b)), 6)]
            row["scores"][label] = pair
            scores.append([name, label, *pair])
        rows.append(row)
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output / "metrics.csv").open("w", newline="", encoding="utf8") as f:
        csv.writer(f).writerows([["sample", "model", "psnr_db", "ssim"], *scores])
    template = Path(__file__).with_suffix(".html").read_text(encoding="utf8")
    (args.output / "index.html").write_text(
        template.replace("/*DATA*/[]", json.dumps(rows)), encoding="utf8"
    )


if __name__ == "__main__":
    main()
