"""Regression checks for the standalone display experiment."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import torch
from bench import cubic
from report import ssim
from upscale import Upscaler, project, read_csv


class TestSuperResolution(unittest.TestCase):
    def test_csv(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "test.csv"
            y, x = np.indices((90, 120))
            data = np.stack((x, y, y * 120 + x), axis=-1).reshape(-1, 3)[::-1].copy()

            def save():
                np.savetxt(path, data, delimiter=",", header="x,y,temperature_c")

            save()
            np.testing.assert_array_equal(read_csv(path), y * 120 + x)
            data[0] = data[1]
            save()
            with self.assertRaises(ValueError):
                read_csv(path)

    def test_constant(self):
        torch.set_num_threads(2)
        for name in ("local", "detail"):
            model = Upscaler(name, "cpu")
            x = np.full((90, 120), 0.43, "f")
            y = model(x)
            self.assertEqual(y.shape, (270, 360))
            np.testing.assert_allclose(y, 0.43, atol=2e-6)
            np.testing.assert_allclose(project(x, y), 0.43, atol=2e-6)
            np.testing.assert_allclose(x, 0.43)

    def test_reference(self):
        x = np.random.default_rng(42).random((30, 40), dtype="f")
        np.testing.assert_allclose(cubic(x)[1::3, 1::3], x)
        self.assertAlmostEqual(ssim(x, x), 1, places=5)
        self.assertLess(ssim(x, 1 - x), 0.5)
