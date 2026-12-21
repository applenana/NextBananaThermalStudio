"""Repeat the same two-dimensional and axial tests with the additional model."""

import torch
from calibrated_sr import CalibratedSR
from contacts_test import report
from frames6 import OUT
from points import run
from spatial_sr import SpatialSR
from targets4 import trial

if __name__ == "__main__":
    torch.set_num_threads(4)
    torch.backends.cudnn.allow_tf32 = False
    sr = SpatialSR("cuda")
    models = {
        "precision": sr,
        "inspect": lambda x: sr(x, "inspect"),
        "calibrated": CalibratedSR("cuda"),
    }
    run(models, root=OUT)
    trial(models, repeats=120, seed=183605)
    report(models, 144, 30586, True, root=OUT)
