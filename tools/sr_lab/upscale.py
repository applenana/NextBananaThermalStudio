"""Single-frame display prototype. Never interpret its output as temperature."""

import argparse
from pathlib import Path

import cv2
import numpy as np
import torch
from train import net, predict

WEIGHTS = Path(__file__).with_name("weights")


def read_csv(path):
    data = np.loadtxt(path, delimiter=",", skiprows=1, dtype="f", ndmin=2)
    if data.shape != (10800, 3) or not np.isfinite(data).all():
        raise ValueError("Expected one complete 120x90 temperature frame")
    x, y = data[:, :2].T
    if (
        np.any(x < 0)
        or np.any(x >= 120)
        or np.any(y < 0)
        or np.any(y >= 90)
        or np.any(data[:, :2] % 1)
        or len(np.unique(y * 120 + x)) != 10800
    ):
        raise ValueError("Invalid or duplicate sensor coordinates")
    t = np.empty((90, 120), "f")
    t[y.astype(int), x.astype(int)] = data[:, 2]
    return t


def project(x, y):
    # One damped back-projection step under an area-sampling assumption.
    low = cv2.resize(y, x.shape[::-1], interpolation=cv2.INTER_AREA)
    return (
        y + 0.65 * cv2.resize(x - low, y.shape[::-1], interpolation=cv2.INTER_CUBIC)
    ).clip(0, 1)


class Upscaler:
    def __init__(self, variant, device, weights=WEIGHTS):
        self.device = device
        self.model = net()
        state = torch.load(
            weights / (variant + ".pth"), map_location="cpu", weights_only=True
        )
        self.model.load_state_dict(state, strict=True)
        self.model.eval().to(device)

    @torch.inference_mode()
    def __call__(self, x):
        a = torch.from_numpy(x).to(self.device)[None, None]
        return predict(self.model, a)[0, 0].clamp(0, 1).cpu().numpy()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("csv", type=Path)
    p.add_argument("png", type=Path)
    modes = p.add_mutually_exclusive_group()
    modes.add_argument(
        "--mode",
        choices=(
            "calibrated",
            "precision",
            "inspect",
            "resolve",
            "fine",
            "board",
            "deep",
            "focus",
            "motion",
            "auto",
            "clean",
            "crisp",
            "texture",
            "previous",
        ),
        default="resolve",
    )
    modes.add_argument(
        "--denoise",
        action="store_true",
        help="Use the stronger noise suppression model",
    )
    args = p.parse_args()
    if args.png.suffix.lower() != ".png" or args.png.exists():
        p.error("Choose a new .png file")
    t = read_csv(args.csv)
    x = (t - t.min()) / max(float(np.ptp(t)), 1.0e-6)
    torch.backends.cudnn.allow_tf32 = False
    device = "cuda" if torch.cuda.is_available() else "cpu"
    if not args.denoise and args.mode == "calibrated":
        from calibrated_sr import CalibratedSR

        y = CalibratedSR(device)(x)
    elif not args.denoise and args.mode in ("precision", "inspect"):
        from spatial_sr import SpatialSR

        y = SpatialSR(device)(x, args.mode)
    elif not args.denoise and args.mode in ("resolve", "fine", "board"):
        from refined_sr import RefinedSR

        y = RefinedSR(WEIGHTS, device)(x, args.mode)
    elif not args.denoise and args.mode in ("deep", "focus", "motion"):
        from deep_sr import DeepSR

        y = DeepSR(WEIGHTS, device)(x, args.mode)
    elif args.denoise or args.mode == "previous":
        model = Upscaler("local" if args.denoise else "detail", device)
        y = model(x)
        if not args.denoise:
            y = project(x, y)
    else:
        from thermal_sr import AdaptiveSR

        if args.mode == "texture":
            y = AdaptiveSR(WEIGHTS, device, "texture")(x)
        else:
            y = AdaptiveSR(WEIGHTS, device)(x, args.mode)
    if not np.isfinite(y).all():
        raise ValueError("Invalid output")
    args.png.write_bytes(cv2.imencode(".png", np.uint8(np.rint(y * 255)))[1].tobytes())


if __name__ == "__main__":
    main()
