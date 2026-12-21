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


class TestRefinedSR(unittest.TestCase):
    test_invalid_input = TestAdaptiveSR.test_invalid_input
    test_noisy_structure = TestAdaptiveSR.test_noisy_structure

    @classmethod
    def setUpClass(cls):
        from refined_sr import RefinedSR

        torch.set_num_threads(2)
        cls.model = RefinedSR()

    def test_flat_and_small(self):
        for mode in ["resolve", "fine", "board"]:
            flat = np.full((8, 11), 0.39, "f")
            np.testing.assert_array_equal(
                self.model(flat, mode), np.full((24, 33), 0.39, "f")
            )
            x = np.random.default_rng(809).random((10, 13), dtype="f")[:, ::-1]
            before = x.copy()
            y = self.model(x, mode)
            self.assertEqual(y.shape, (30, 39))
            self.assertTrue(np.isfinite(y).all())
            self.assertTrue(0 <= y.min() <= y.max() <= 1)
            np.testing.assert_array_equal(x, before)

    def test_fusion_bound(self):
        x = torch.rand(1, 3, 27, 30)
        y = self.model.mixer(x)
        self.assertTrue((y <= x.amax(1, keepdim=True) + 1e-6).all())
        self.assertTrue((y >= x.amin(1, keepdim=True) - 1e-6).all())

    def test_target_control(self):
        from targets4 import evaluate, target

        ref, labels, coords = target(np.random.default_rng(95))
        scores = evaluate(ref, labels, coords)
        self.assertEqual(scores[:3], [0, 0, 0])
        self.assertEqual(scores[4:], [100] * 5)
        self.assertEqual(evaluate(np.full_like(ref, 0.5), labels, coords), [0] * 9)

    def test_pair_separation(self):
        import cv2
        from bench import resize
        from points import point_scores, points

        rng = np.random.default_rng(5143)
        res = []
        for _ in range(3):
            ref, coords = points(rng)
            low = resize(cv2.GaussianBlur(ref, (0, 0), 1.2))
            low += rng.normal(0, 0.008, low.shape)
            res.append(point_scores(self.model(low, "fine"), coords))
        self.assertLess(np.mean(res, 0)[0], 5)
        self.assertGreater(np.mean(res, 0)[2], 35)


class TestSpatialSR(unittest.TestCase):
    test_invalid_input = TestAdaptiveSR.test_invalid_input
    test_noisy_structure = TestAdaptiveSR.test_noisy_structure

    @classmethod
    def setUpClass(cls):
        from spatial_sr import SpatialSR

        torch.set_num_threads(2)
        cls.model = SpatialSR()

    def test_modes(self):
        for mode in self.model.modes:
            flat = np.full((8, 12), 0.27, "f")
            np.testing.assert_array_equal(
                self.model(flat, mode), np.full((24, 36), 0.27, "f")
            )
            x = np.random.default_rng(559).random((19, 14), dtype="f")[::-1]
            before = x.copy()
            y = self.model(x, mode)
            self.assertEqual(y.shape, (57, 42))
            self.assertTrue(0 <= y.min() <= y.max() <= 1)
            np.testing.assert_array_equal(x, before)

    def test_estimated_line_correction(self):
        rng = np.random.default_rng(289)
        flat = np.full((90, 120), 0.45, "f")
        flat[:, 40:81] = 0.62
        bias = rng.normal(0, 0.009, (90, 1)) + rng.normal(0, 0.005, (1, 120))
        x = flat + bias + rng.normal(0, 0.015, flat.shape)
        with torch.inference_mode():
            a = torch.from_numpy(x.astype("f"))[None, None]
            corrected, weight = self.model.correct(a, 0.015)
            self.assertGreater(float(weight), 0.5)
            self.assertLess(
                float((corrected[0, 0] - torch.from_numpy(flat)).square().mean()),
                np.mean((x - flat) ** 2) * 0.86,
            )
            self.assertLess(abs(float(corrected.mean() - a.mean())), 1e-5)
            tiny = a[:, :, :35, :35]
            self.assertTrue(torch.equal(tiny, self.model.correct(tiny, 0.015)[0]))

    def test_gratings(self):
        from compare5 import patterns
        from refined_sr import RefinedSR

        old = RefinedSR()
        _, x, ref = next(patterns(4359, 1))
        err = lambda out: np.mean((out - ref) ** 2)
        self.assertLess(err(self.model(x)), err(old(x)))

    def test_pair_versus_single(self):
        import cv2
        from bench import resize
        from targets4 import evaluate, target

        scores = []
        rng = np.random.default_rng(252)
        for _ in range(6):
            y, labels, coords = target(rng)
            x = resize(cv2.GaussianBlur(y, (0, 0), 1.2))
            x += rng.normal(0, 0.008, x.shape)
            scores.append(evaluate(self.model(x, "inspect"), labels, coords))
        s = np.mean(scores, 0)
        self.assertLess(max(s[:3]), 7)
        self.assertGreater(s[4], 60)
        self.assertGreater(s[5], 90)


class TestCalibratedSR(unittest.TestCase):
    test_invalid_input = TestAdaptiveSR.test_invalid_input
    test_noisy_structure = TestAdaptiveSR.test_noisy_structure
    test_modes = TestSpatialSR.test_modes

    @classmethod
    def setUpClass(cls):
        from calibrated_sr import CalibratedSR

        torch.set_num_threads(2)
        cls.model = CalibratedSR()

    @torch.inference_mode()
    def test_classifier(self):
        from spatial_sr import SpatialSR

        x = np.tile(np.linspace(0.29, 0.64, 120, dtype="f"), (90, 1))
        x[24:62, 30:64] += 0.22
        self.assertLess(self.model.input(x)[-1], 0.1)
        x += np.random.default_rng(256).normal(0, 0.014, x.shape)
        self.assertGreater(self.model.input(x)[-1], 0.9)
        small = x[::3, ::3]
        self.assertEqual(
            self.model.input(small)[1:], SpatialSR.input(self.model, small)[1:]
        )

    @torch.inference_mode()
    def test_bounded_residual(self):
        a = torch.rand(1, 1, 8, 11)
        y = torch.rand(24, 33)
        z = self.model.refine(a, y, 1.2, 0.013)
        self.assertLessEqual((z - y).abs().max().item(), 0.060001)
        other = self.model.refine(a + 0.03, y + 0.03, 1.2, 0.013)
        self.assertTrue(torch.allclose(other, z + 0.03, atol=3e-6))
