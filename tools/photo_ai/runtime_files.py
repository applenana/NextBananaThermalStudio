"""Portable inference bundle contract. This module must stay stdlib-only."""
import hashlib
import json
from pathlib import Path

RUNTIME_ID = 'thermal-sr-v2'
MODELS = ('calibrated_live', 'calibrated', 'inspect')
MODULES = ('thermal_sr.py', 'deep_sr.py', 'mix4.py', 'refined_sr.py',
           'spatial_sr.py', 'stripe.py', 'correction.py', 'calibrated_sr.py')
WORKER_FILES = ('runtime_files.py', 'engine.py', 'worker.py', 'check_runtime.py', 'MODELS.md')
WEIGHTS = ('calibrate.pth', 'trace.pth', 'contacts.pth', 'still.pth', 'field.pth',
           'peaks.pth', 'guard.pth', 'grating.pth', 'periodic.pth', 'spatial.pth',
           'stripe.pth', 'gate.pth', 'correct.pth')
HERE = Path(__file__).resolve().parent
LAB = HERE.parent / 'sr_lab'


def validate(weights, manifest):
    data = json.loads(manifest.read_text(encoding='utf8'))
    if (data.get('runtime') != RUNTIME_ID or data.get('models') != list(MODELS)
            or set(data.get('weights', {})) != set(WEIGHTS)):
        raise ValueError('Incompatible thermal SR manifest')
    for name in WEIGHTS:
        with (weights / name).open('rb') as stream:
            digest = hashlib.file_digest(stream, 'sha256').hexdigest()
        if data['weights'][name] != digest:
            raise ValueError('Model checksum mismatch: ' + name)


if __name__ == '__main__':
    validate(LAB / 'weights', HERE / 'weights-manifest.json')
    print(RUNTIME_ID, 'verified', len(WEIGHTS), 'checkpoints')
