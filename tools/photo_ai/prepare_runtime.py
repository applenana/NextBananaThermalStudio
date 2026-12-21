"""Prepare the optional, portable Windows CUDA/CPU photo-AI bundle.

Run with Python 3.13 on Windows. No globally installed packages are changed.
The output is gitignored and can be copied beside banana_thermal.exe as photo_ai.
"""
import argparse
import hashlib
import shutil
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path

from runtime_files import HERE, LAB, MODULES, WEIGHTS, WORKER_FILES, validate

ROOT = HERE.parent.parent
PYTHON_URL = 'https://www.python.org/ftp/python/3.13.3/python-3.13.3-embed-amd64.zip'
PYTHON_HASH = '59ff76e16e6597de47474fb22be69e7191a89116910d728ab735079b078e52db'


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def fetch(target, url, expected):
    if target.exists() and digest(target) == expected:
        return
    temp = target.with_suffix('.partial')
    urllib.request.urlretrieve(url, temp)
    if digest(temp) != expected:
        raise ValueError('Checksum mismatch: ' + str(target))
    temp.replace(target)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, default=ROOT/'build/photo-ai-runtime')
    parser.add_argument('--backend', choices=['cuda', 'cpu'], default='cuda')
    parser.add_argument('--runtime-site', type=Path,
                        help='Reuse a prepared, compatible site-packages directory (offline packaging)')
    args = parser.parse_args()
    if sys.platform != 'win32' or sys.version_info[:2] != (3, 13):
        raise RuntimeError('Use Windows Python 3.13 to prepare this bundle')
    target = args.output.resolve()
    validate(LAB/'weights', HERE/'weights-manifest.json')
    if target.exists() and any(p.name not in (*WORKER_FILES, *MODULES, 'python', 'weights', '__pycache__')
                               for p in target.iterdir()):
        raise ValueError('Unrelated files or legacy runtime found; use a fresh --output directory')
    if any(p.name not in (*WEIGHTS, 'manifest.json') for p in (target/'weights').glob('*')):
        raise ValueError('Unexpected weights; use a fresh --output directory')
    cache = ROOT/'build/thermal-models'
    cache.mkdir(parents=True, exist_ok=True)
    (target/'python').mkdir(parents=True, exist_ok=True)
    archive = cache/'python-3.13.3-embed-amd64.zip'
    fetch(archive, PYTHON_URL, PYTHON_HASH)
    with zipfile.ZipFile(archive) as z:
        z.extractall(target/'python')
    (target/'python/python313._pth').write_text('python313.zip\n.\nLib/site-packages\n..\nimport site\n')
    site = target/'python/Lib/site-packages'
    if args.runtime_site:
        if args.runtime_site.resolve() != site.resolve():
            shutil.copytree(args.runtime_site, site, dirs_exist_ok=True)
    elif not (site/'torch').exists():
        torch_args = ['torch==2.11.0+cu128', '--index-url', 'https://download.pytorch.org/whl/cu128'] if args.backend == 'cuda' else ['torch==2.11.0+cpu', '--index-url', 'https://download.pytorch.org/whl/cpu']
        subprocess.run([sys.executable, '-m', 'pip', 'install', '--no-cache-dir', '--target', str(site), *torch_args], check=True)
        subprocess.run([sys.executable, '-m', 'pip', 'install', '--no-cache-dir', '--target', str(site),
                        'numpy==2.5.5'], check=True)
    subprocess.run([str(target/'python/python.exe'), '-c',
                    'import torch; assert bool(torch.version.cuda) == '+repr(args.backend == 'cuda')+
                    ', "Existing runtime backend mismatch; use a fresh --output directory"'], check=True)
    (target/'weights').mkdir(exist_ok=True)
    for name in WEIGHTS:
        shutil.copy2(LAB/'weights'/name, target/'weights'/name)
    shutil.copy2(HERE/'weights-manifest.json', target/'weights/manifest.json')
    for name in WORKER_FILES:
        shutil.copy2(HERE/name, target/name)
    for name in MODULES:
        shutil.copy2(LAB/name, target/name)
    validate(target/'weights', target/'weights/manifest.json')
    subprocess.run([str(target/'python/python.exe'), '-c',
                    'import torch,numpy; print(torch.__version__, "portable runtime ready")'], check=True)
    print('Prepared:', target)


if __name__ == '__main__':
    main()
