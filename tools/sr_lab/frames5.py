"""Disjoint fifth-round infrared frames."""

from pathlib import Path

import frames4

OUT = Path("build/sr5")

if __name__ == "__main__":
    frames4.main(OUT, 85197, 128, 384, (frames4.OUT / "train", frames4.OUT / "holdout"))
