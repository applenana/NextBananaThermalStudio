"""Regression checks for the standalone display experiment."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import torch
from bench import cubic
from report import ssim
from thermal_sr import AdaptiveSR
from upscale import WEIGHTS, Upscaler, project, read_csv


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


class TestAdaptiveSR(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.set_num_threads(2)
        cls.model = AdaptiveSR(WEIGHTS)

    def test_source_and_output(self):
        x = np.random.default_rng(10).random((90, 120), dtype="f")
        before = x.copy()
        for mode in ("clean", "auto", "crisp"):
            out = self.model(x, mode)
            self.assertEqual(out.shape, (270, 360))
            self.assertTrue(np.isfinite(out).all())
            self.assertGreaterEqual(out.min(), 0)
            self.assertLessEqual(out.max(), 1)
        np.testing.assert_array_equal(x, before)

    def test_flat_and_clean_gate(self):
        flat = np.full((30, 40), 0.44, "f")
        np.testing.assert_allclose(self.model(flat, "crisp"), 0.44)
        flat[:, 20:] = 0.65
        np.testing.assert_array_equal(self.model(flat), self.model(flat, "clean"))

    def test_texture_checkpoint(self):
        t = AdaptiveSR(WEIGHTS, "cpu", "texture")
        x = np.random.default_rng(27).random((24, 32), dtype="f")
        result = t(x)
        self.assertEqual(result.shape, (72, 96))
        self.assertTrue(np.isfinite(result).all())
        self.assertGreater(np.abs(result - self.model(x)).mean(), 1e-5)

    def test_invalid_input(self):
        for x in [
            np.zeros((2, 8)),
            np.zeros((8, 8, 3)),
            np.full((8, 8), np.nan),
            np.full((8, 8), 1.1),
        ]:
            with self.assertRaises(ValueError):
                self.model(x)
        with self.assertRaises(ValueError):
            self.model(np.zeros((30, 40)), "typo")

    def test_noisy_structure(self):
        y, x = np.indices((270, 360))
        ref = (0.35 + 0.3 * ((x > 65) & (x < 265) & (y > 50) & (y < 200))).astype("f")
        import cv2

        low = cv2.resize(
            cv2.GaussianBlur(ref, (0, 0), 1.25), (120, 90), interpolation=cv2.INTER_AREA
        )
        low += np.random.default_rng(17).normal(0, 0.016, low.shape)
        out = self.model(low)
        self.assertLess(np.mean((out - ref) ** 2), np.mean((cubic(low) - ref) ** 2))
        self.assertLess(out[20:200, 15:45].std(), low[7:66, 5:15].std())


class TestDeepSR(unittest.TestCase):
    test_noisy_structure = TestAdaptiveSR.test_noisy_structure
    test_invalid_input = TestAdaptiveSR.test_invalid_input

    @classmethod
    def setUpClass(cls):
        from deep_sr import DeepSR

        torch.set_num_threads(2)
        cls.model = DeepSR(WEIGHTS)

    def test_source_and_output(self):
        x = np.random.default_rng(127).random((30, 40), dtype="f")[:, ::-1]
        before = x.copy()
        for mode in ("deep", "focus", "motion"):
            out = self.model(x, mode)
            self.assertEqual(out.shape, (90, 120))
            self.assertTrue(np.isfinite(out).all())
            self.assertGreaterEqual(out.min(), 0)
            self.assertLessEqual(out.max(), 1)
        np.testing.assert_array_equal(x, before)

    def test_flat_and_clean_gate(self):
        from deep_sr import strength

        flat = np.full((30, 40), 0.61, "f")
        for mode in ("deep", "focus", "motion"):
            np.testing.assert_array_equal(
                self.model(flat, mode), np.full((90, 120), 0.61, "f")
            )
        self.assertEqual(strength(0.5, 0, 0.18), 0)
        self.assertEqual(strength(1, 0.02, 0.18), 1)
        self.assertAlmostEqual(strength(1, 0.0065, 0.18), 0.5)

    def test_line_retention(self):
        import cv2
        from bench import resize
        from lines import line_scores, line_target

        ref = line_target()
        low = resize(cv2.GaussianBlur(ref, (0, 0), 1.2))
        low += np.random.default_rng(1478).normal(0, 0.018, low.shape)
        retention, gap, blank, rmse = line_scores(self.model(low, "focus"), ref)
        self.assertGreater(retention, 72)
        self.assertLess(retention, 120)
        self.assertLess(max(gap, blank), 1)
        self.assertLess(rmse, 2.9)

    def test_motion(self):
        import cv2
        from bench import resize
        from lines import line_target

        ref = line_target()
        x = resize(cv2.blur(ref, (1, 7)))
        noise = np.random.default_rng(712).normal(0, 0.015, x.shape).astype("f")
        x += cv2.GaussianBlur(noise, (3, 3), 0.6)
        mse = np.mean((self.model(x, "motion") - ref) ** 2)
        self.assertLess(mse, 0.8 * np.mean((self.model(x) - ref) ** 2))
