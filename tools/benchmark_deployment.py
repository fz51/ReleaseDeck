"""Time the packaged local core on synthetic ZIPs, including process startup."""

import argparse
import hashlib
import json
from pathlib import Path
import random
import statistics
import subprocess
import tempfile
import time
import zipfile


def measure(core, root, method):
    path = root / 'sample.zip'
    # Half random, half repetitive. Both methods decode the same 16 MiB.
    chunk = random.Random(51).randbytes(64 * 1024) + bytes(64 * 1024)
    with zipfile.ZipFile(path, 'w', compression=method) as out:
        for index in range(128):
            out.writestr(zipfile.ZipInfo(f'site/{index}.bin'), chunk, compress_type=method)
    data = path.read_bytes()
    size = len(data)
    digest = hashlib.sha256(data).hexdigest()
    del data
    expanded = 128 * len(chunk)
    timings = {'first': [], 'repeat': []}
    for i in range(6):  # Alternate order and discard the first pair.
        for verify in ([True, False] if i % 2 == 0 else [False, True]):
            request = json.dumps(dict(v=1, op='deployment', paths=[str(path)],
                                      sizes=[size], archives=[verify])).encode()
            start = time.perf_counter_ns()
            proc = subprocess.run([str(core)], input=request, capture_output=True,
                                  timeout=60, check=True)
            elapsed = time.perf_counter_ns() - start
            inspection = dict(expandedBytes=expanded, files=128, problem='') if verify else None
            expected = dict(v=1, ok=True, sha256=[digest], sizes=[size], inspections=[inspection])
            if proc.stderr or json.loads(proc.stdout) != expected:
                raise RuntimeError('Deployment inspection did not match the reference.')
            if i:
                timings['first' if verify else 'repeat'].append(round(elapsed / 1e6, 3))
    return dict(size=size, expanded=expanded, files=128, sha256=digest, roundsMs=timings,
                medianMs={k: statistics.median(v) for k, v in timings.items()})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('core', type=Path, help='trusted ReleaseDeckCore executable')
    binary = parser.parse_args().core.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix='rd-zip-bench-') as workspace:
        print(json.dumps({label: measure(binary, Path(workspace).resolve(), method)
                          for label, method in [('store', zipfile.ZIP_STORED),
                                                ('deflate', zipfile.ZIP_DEFLATED)]}, indent=2))
