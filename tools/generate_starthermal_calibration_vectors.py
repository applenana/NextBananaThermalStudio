"""Regenerate non-hardware parity vectors from the reference CB360 Python tools.

Usage: python tools/generate_starthermal_calibration_vectors.py D:/Github_project/CB360
Does not open a USB/serial device or modify the reference repository.
"""
import hashlib
import json
from pathlib import Path
import sys

root = Path(sys.argv[1]) / "work"
sys.path.insert(0, str(root))
from cb360_vendor_nuc_math import calculate_vendor_gain_map
from cb360_manual_bad_pixels import calibrate_bad_pixels, detect_corrected_outliers
from cb360_bad_pixel_tool import repair_bad_pixel_pixels, median_frame
from cb360_nuc_math import calculate_nuc
from cb360_reference_preview import auto_display_range
from assemble_cb360_calibration import select_change_r_index

preview = []
for seed in range(24):
    source = [((i * 7919 + seed * 911) % 65536) - 32768 for i in range(15)]
    reference = [((i * 3571 + seed * 919) % 65536) - 32768 for i in range(15)]
    coefficients = [((i * 997 + seed * 193) % 32768) |
                    (0x8000 if (i + seed) % 3 == 0 or seed == 23 else 0)
                    for i in range(15)]
    result, _ = calculate_nuc(source, reference, coefficients, 5, 3)
    preview.append(dict(source=source, reference=reference, coefficients=coefficients,
                        expected=result, displayRange=auto_display_range(result, 5, 3)))
knots = [1000, 2000, 3000, 4000]
selection = [dict(fpa=fpa, current=current,
                  expected=select_change_r_index(fpa, knots, current))
             for fpa in [9, 10, 10.49, 10.5, 19.5, 19.51, 20, 20.49, 20.5,
                         29.51, 30, 39.51, 40, 50]
             for current in [-1, 0, 1, 2, 3]]
median_frames = [[(pixel * 17 + frame * 31) % 101 - 50 for pixel in range(15)]
                for frame in range(12)]
median_reference = []
for pixel in range(15):
    samples = sorted(frame[pixel] for frame in median_frames)
    median_reference.append((samples[5] + samples[6]) // 2)

nuc = []
for seed in range(16):
    low = [((i * 137 + seed * 911) % 4000) - 2000 for i in range(15)]
    high = [v + ((i * 43 + seed * 19) % 1300) - 50 for i, v in enumerate(low)]
    nuc.append(dict(low=low, high=high, expected=calculate_vendor_gain_map(low, high, 5, 3)))

closed = [[1000 + ((i * 7 + f * 3) % 11) for i in range(11040)] for f in range(8)]
for f in range(8):
    closed[f][500] += 1000  # persistent
    closed[f][600] += 1000 if f < 5 else 0  # below persistence threshold
    closed[f][240] += 900  # boundary
opened = [[v + 300 + (800 if i == 700 else 0) for i, v in enumerate(frame)] for frame in closed]
bad = []
for known in [(), ((20, 4),)]:
    corrected = [repair_bad_pixel_pixels(f, known) for f in closed]
    points, threshold = calibrate_bad_pixels(corrected)
    response, response_threshold, _ = detect_corrected_outliers(
        [repair_bad_pixel_pixels(f, known) for f in opened], median_frame(corrected))
    bad.append(dict(known=[y * 120 + x for x, y in known],
                    expected=sorted(y * 120 + x for x, y in points), threshold=threshold,
                    response=sorted(y * 120 + x for x, y in response), responseThreshold=response_threshold))

files = ["cb360_vendor_nuc_math.py", "cb360_manual_bad_pixels.py", "cb360_bad_pixel_tool.py",
         "cb360_nuc_math.py", "cb360_reference_preview.py", "assemble_cb360_calibration.py"]
files.append("cb360_nuc_calibrate.py")
payload = dict(sources={f: hashlib.sha256((root / f).read_bytes()).hexdigest() for f in files},
               nuc=nuc, bad=bad, preview=preview, selection=selection, knots=knots,
               medianFrames=median_frames, medianReference=median_reference)
destination = Path(__file__).resolve().parents[1] / "test/fixtures/starthermal_calibration_vectors.json"
destination.write_text(json.dumps(payload, indent=2), encoding="utf-8")
print(destination)
