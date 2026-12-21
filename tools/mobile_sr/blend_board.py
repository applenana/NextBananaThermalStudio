"""Interpolate two fine-tunes of the same mobile SR network."""

import argparse
from pathlib import Path

import torch
from train_board import board_model


def blend(first, second, fraction, output):
    if not 0 <= fraction <= 1:
        raise ValueError("Expected a fraction between 0 and 1")
    a, b = [
        torch.load(p, map_location="cpu", weights_only=True) for p in (first, second)
    ]
    model = board_model(a)
    for state in (a, b):
        model.load_state_dict(state, strict=True)
    result = {key: torch.lerp(a[key], b[key], fraction) for key in a}
    if not all(torch.isfinite(x).all() for x in result.values()):
        raise ValueError("Non-finite weight in blended model")
    with output.open("xb") as f:
        torch.save(result, f)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("first", type=Path)
    parser.add_argument("second", type=Path)
    parser.add_argument("fraction", type=float, help="Weight of the second checkpoint")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    blend(args.first, args.second, args.fraction, args.output)
