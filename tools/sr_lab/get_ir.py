from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.request import urlopen

root = "https://raw.githubusercontent.com/Linfeng-Tang/SeAFusion/f217e1cd4b1cda8ca505d70cfb98481fac552408/test_imgs/ir/"


def get(f):
    p = Path("build/srlab/ir") / (f + ".png")
    p.parent.mkdir(parents=True, exist_ok=True)
    if not p.exists():
        data = urlopen(root + p.name, timeout=45).read()
        assert data.startswith(b"\x89PNG")
        p.write_bytes(data)
    print(p.name, p.stat().st_size)


with ThreadPoolExecutor(6) as pool:
    list(
        pool.map(
            get,
            [
                "00537D",
                "00556D",
                "00633D",
                "00858N",
                "00881N",
                "01023N",
                "049",
                "108",
                "17",
                "175",
                "21",
                "36",
            ],
        )
    )
