import hashlib
import io
import json
import shutil
import tempfile
import unittest
import zipfile
from pathlib import Path

from package_runtime import MANIFEST, package
from runtime_files import HERE, LAB, MODULES, RUNTIME_ID, WEIGHTS, WORKER_FILES


class PackageTests(unittest.TestCase):
    def test_split_reassemble_and_extract(self):
        with tempfile.TemporaryDirectory() as temp:
            source, output = Path(temp)/'input', Path(temp)/'output'
            for name in ['python/python.exe', *WORKER_FILES, *MODULES]:
                path = source/name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(name.encode()*10)
            (source/'weights').mkdir()
            shutil.copyfile(HERE/'weights-manifest.json', source/'weights/manifest.json')
            for name in WEIGHTS:
                shutil.copyfile(LAB/'weights'/name, source/'weights'/name)
            checkpoint = source/'weights'/WEIGHTS[-1]
            checkpoint.write_bytes(b'corrupt')
            with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                package(source, output, 'v0.5.6.2')
            self.assertFalse(output.exists())
            shutil.copyfile(LAB/'weights'/checkpoint.name, checkpoint)
            checksum = package(source, output, 'v0.5.6.2', part_size=131072)
            raw = (output/MANIFEST).read_bytes()
            self.assertEqual(hashlib.sha256(raw).hexdigest(), checksum)
            manifest = json.loads(raw)
            self.assertEqual(manifest['runtime'], RUNTIME_ID)
            data = b''
            for part in manifest['parts']:
                content = (output/part['name']).read_bytes()
                self.assertLessEqual(len(content), 131072)
                self.assertEqual(len(content), part['size'])
                self.assertEqual(hashlib.sha256(content).hexdigest(), part['sha256'])
                data += content
            self.assertGreater(len(manifest['parts']), 1)
            with zipfile.ZipFile(io.BytesIO(data)) as z:
                self.assertEqual(len(z.infolist()), manifest['fileCount'])
                self.assertEqual(sum(x.file_size for x in z.infolist()), manifest['expandedBytes'])
                self.assertIsNone(z.testzip())
                for name in z.namelist():
                    self.assertEqual(z.read(name), (source/name).read_bytes())

    def test_incomplete_runtime_fails_before_publishing(self):
        with tempfile.TemporaryDirectory() as temp, self.assertRaisesRegex(ValueError, 'Missing runtime file'):
            package(Path(temp), Path(temp)/'out', 'v0.5.6.2')


if __name__ == '__main__':
    unittest.main()
