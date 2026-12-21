"""Local thermal display SR. No temperature calibration or network access here."""
import os
import sys
import time
from pathlib import Path

import numpy as np
import torch
from runtime_files import HERE, LAB, MODELS, validate

if not (HERE / 'calibrated_sr.py').is_file() and (HERE / 'weights-manifest.json').is_file():
    sys.path.insert(0, str(LAB))

SCALES = dict.fromkeys(MODELS, 3)


class Engine:
    def __init__(self, weights, device='auto'):
        self.weights = Path(weights)
        if device not in ('auto', 'cpu', 'cuda'):
            raise ValueError('Unknown execution device')
        self.allow_fallback = device == 'auto'
        self.device = torch.device('cuda' if device == 'auto' and torch.cuda.is_available()
                                   else 'cpu' if device == 'auto' else device)
        self.fallback_reason = None
        # Use the trained CUDA autocast policy, without TF32.
        torch.backends.cuda.matmul.allow_tf32 = False
        torch.backends.cudnn.allow_tf32 = False
        torch.backends.cudnn.benchmark = False
        torch.set_num_threads(min(8, os.cpu_count() or 1))
        self.model = None
        self.model_id = None
        validate(self.weights, self.weights / 'manifest.json')

    def load(self, model_id, progress):
        if model_id == self.model_id:
            return self.model
        from calibrated_sr import CalibratedSR, LiveSR
        from spatial_sr import SpatialSR
        progress('loading', None, None)
        self.model = None
        self.model_id = None
        if self.device.type == 'cuda':
            torch.cuda.empty_cache()
        net = {'calibrated_live': LiveSR, 'calibrated': CalibratedSR, 'inspect': SpatialSR}[model_id]
        self.model = net(device=self.device, weights=self.weights, base_weights=self.weights)
        self.model_id = model_id
        return self.model

    @torch.inference_mode()
    def infer(self, model_id, source, progress=None):
        if model_id not in SCALES:
            raise ValueError('Unknown model')
        scale = SCALES[model_id]
        if source.ndim != 2 or min(source.shape) < 1 or max(source.shape)*scale > 1024:
            raise ValueError('Invalid dimensions (maximum output axis 1024)')
        if not np.isfinite(source).all() or source.min() < 0 or source.max() > 1:
            raise ValueError('Expected finite normalized display intensity')
        def report(stage, completed=None, total=None):
            if progress:
                progress({'stage': stage, 'completed': completed, 'total': total,
                          'device': str(self.device), 'fallback': self.fallback_reason})
        try:
            return self._infer(model_id, source, report)
        except (torch.cuda.OutOfMemoryError, RuntimeError) as exc:
            message = str(exc).lower()
            is_cuda_failure = isinstance(exc, torch.cuda.OutOfMemoryError) or any(
                term in message for term in ('cuda', 'cudnn', 'cublas', 'nvidia', 'driver'))
            if not self.allow_fallback or self.device.type != 'cuda' or not is_cuda_failure:
                raise
            self.model = None
            self.model_id = None
            self.device = torch.device('cpu')
            self.fallback_reason = str(exc)[:300]
            report('fallback')
        # Outside the exception scope: release its CUDA tensor traceback before retry.
        return self._infer(model_id, source, report)

    def _infer(self, model_id, source, progress):
        scale = SCALES[model_id]
        progress('preparing', None, None)
        clock = time.perf_counter()
        model = self.load(model_id, progress)
        if self.device.type == 'cuda':
            torch.cuda.synchronize()
        load_ms = (time.perf_counter() - clock)*1000
        h, w = source.shape
        clock = time.perf_counter()
        # Keep small crops valid for the downsampling layers and reflection padding.
        if min(h, w) < 8:
            source = np.pad(source, ((0, max(0, 8-h)), (0, max(0, 8-w))), mode='edge')
        progress('inference', 0, 1)
        mode = 'inspect' if model_id == 'inspect' else 'calibrated'
        result = model(source, mode)[:h*scale, :w*scale].astype('<f4', copy=False)
        progress('inference', 1, 1)
        if result.shape != (h*scale, w*scale) or not np.isfinite(result).all():
            raise ValueError('Invalid model output')
        return result, {'model': model_id, 'scale': scale, 'device': str(self.device),
                        'fallback': self.fallback_reason, 'loadMs': round(load_ms), 'inferMs': round((time.perf_counter()-clock)*1000)}
