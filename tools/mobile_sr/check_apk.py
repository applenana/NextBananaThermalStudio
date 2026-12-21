"""Verify the Android ARM64 super-resolution payload without training dependencies."""

import argparse
import hashlib
from pathlib import Path
from zipfile import ZIP_STORED, ZipFile

# Update alongside the evaluated weights, never from the APK being checked.
MODELS = {
    "board3x.tflite": "63dd78f1b3d692fcdf377d323206115948588ffdec73e3c467b7d09a5bef8e00",
    "tiny3x.tflite": "95cd84678a38ce042f8a4623c46e6be25e6f8f63dff9a7aa66fa012d101db590",
}
LIBRARIES = ("libLiteRt.so", "liblitert_jni.so", "libLiteRtClGlAccelerator.so")


def check_apk(path: Path):
    with ZipFile(path) as apk:
        names = apk.namelist()
        for name, expected in MODELS.items():
            asset = f"assets/{name}"
            if names.count(asset) != 1:
                raise ValueError(f"{path}: expected exactly one {asset}")
            if apk.getinfo(asset).compress_type != ZIP_STORED:
                raise ValueError(f"{path}: compressed model {asset}")
            digest = hashlib.sha256(apk.read(asset)).hexdigest()
            if digest != expected:
                raise ValueError(f"{path}: unexpected {asset} SHA-256 {digest}")
        for name in LIBRARIES:
            lib = f"lib/arm64-v8a/{name}"
            if names.count(lib) != 1 or not apk.getinfo(lib).file_size:
                raise ValueError(f"{path}: missing or invalid {lib}")
    print(f"{path}: verified both 3x models and ARM64 LiteRT CPU/GPU libraries")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path, nargs="+")
    for path in parser.parse_args().apk:
        check_apk(path)
