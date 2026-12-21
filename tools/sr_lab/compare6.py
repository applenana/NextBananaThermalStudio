"""Independent full-frame comparison for the calibrated model."""

import torch
from bench import cubic
from calibrated_sr import CalibratedSR
from compare5 import compare, patterns, validation
from frames5 import OUT as PREVIOUS
from frames6 import OUT, verify
from refined_sr import RefinedSR
from report import load
from spatial_sr import SpatialSR


def cases():
    verify()
    for name in (PREVIOUS / "cases.txt").read_text(encoding="utf8").splitlines():
        if name.split("_")[0] not in ("native", "small", "chart", "stress", "soft"):
            continue
        d = PREVIOUS / name
        yield (
            name,
            load(d, "input"),
            None if name.startswith("native_") else load(d, "ref"),
        )
    yield from validation(OUT, 9703, 54802)
    yield from patterns(950138, 48)


def run():
    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    old = RefinedSR(device="cuda")
    five = SpatialSR("cuda")
    new = CalibratedSR("cuda")
    methods = {
        "cubic": cubic,
        "resolve": old,
        "precision": five,
        "inspect": lambda x: five(x, "inspect"),
        "calibrated": new,
    }
    compare(OUT, cases(), methods, 144)


if __name__ == "__main__":
    run()
