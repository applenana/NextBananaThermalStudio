"""Run the frozen targets and pin-count controls, independently of natural image scoring."""

import numpy as np
import torch
from bench import cubic
from contacts_test import report
from frames5 import OUT
from points import run
from refined_sr import RefinedSR
from report import load
from spatial_sr import SpatialSR
from targets4 import trial


def main():
    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    old = RefinedSR(device="cuda")
    sr = SpatialSR("cuda")
    methods = {
        "cubic": cubic,
        "resolve": old,
        "fine": lambda x: old(x, "fine"),
        "precision": sr,
        "inspect": lambda x: sr(x, "inspect"),
    }
    run(methods, root=OUT)
    print("2D hit percentages, blank single ellipse 4 5 6 7 8 10")
    trial({"reference": None, **methods}, repeats=120, seed=183605)
    print("Pin contrast, detected, false, blank std, RMSE")
    report(
        {"reference": None, **methods, "board": lambda x: old(x, "board")},
        144,
        30586,
        True,
        root=OUT,
    )
    for name in ["pft_tv_default", "board", *methods]:
        z = load(OUT / "native_00000004", name)
        print(
            name,
            "pins / flat rows",
            np.round(
                [
                    z[35:44, :71].mean(0).std() * 255,
                    z[64:100, 270:330].mean(1).std() * 255,
                ],
                3,
            ),
        )


if __name__ == "__main__":
    main()
