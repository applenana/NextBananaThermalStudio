"""Exercise each packaged pipeline on non-constant thermal intensities offline."""
import json
from pathlib import Path

import numpy as np
import torch
from engine import Engine
from runtime_files import MODELS

if __name__ == '__main__':
    engine = Engine(Path(__file__).parent/'weights', device='cpu')
    rng = np.random.default_rng(42)
    ramp = np.linspace(0.1, 0.9, 64*81, dtype=np.float32).reshape(64, 81)
    for model in MODELS:
        for source in (ramp, ramp + rng.normal(0, 0.012, ramp.shape).astype('f')):
            out, _ = engine.infer(model, source)
            if out.shape != (192, 243) or not (0 <= out.min() < out.max() <= 1):
                raise ValueError('Invalid result for ' + model)
    print(json.dumps({'ok': True, 'cudaAvailable': torch.cuda.is_available()}))
