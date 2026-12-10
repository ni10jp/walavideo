"""Compare native runtimes sequentially with identical float32 fixtures."""

import argparse
import hashlib
import json
import subprocess
from pathlib import Path
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("root", type=Path)
parser.add_argument("--binary", required=True, type=Path)
args = parser.parse_args()
root, binary = args.root, args.binary
pairs = [('step', 'walavideo-step-trained', 'walavideo-step-coreml'), ('text', 'walavideo-t5-coreai', 'walavideo-t5-coreml'), ('encoder', 'walavideo-encoder-coreai', 'walavideo-encoder-coreml'), ('decoder', 'walavideo-decoder-coreai', 'walavideo-decoder-coreml')]
records = []
for component, ai, ml in pairs:
    manifests = [json.loads((root / folder / 'walavideo-component.json').read_text()) for folder in (ai, ml)]
    for left, right in zip(manifests[0]['inputs'], manifests[1]['inputs'], strict=True):
        assert left['name'] == right['name'] and left['shape'] == right['shape'] and left['dtype'] == right['dtype']
        assert hashlib.sha256((root / ai / left['file']).read_bytes()).digest() == hashlib.sha256((root / ml / right['file']).read_bytes()).digest()
    assert hashlib.sha256((root / ai / manifests[0]['reference']).read_bytes()).digest() == hashlib.sha256((root / ml / manifests[1]['reference']).read_bytes()).digest()
    for folder, compute in [(ai, 'gpu'), (ml, 'gpu'), (ml, 'all'), (ai, 'neural'), (ml, 'neural')]:
        log = root / f'{folder}-{compute}.log'
        metric_file = root / folder / f'walavideo-{compute}-metrics.json'
        metric_file.unlink(missing_ok=True)
        print(f'Starting {folder} {compute}', flush=True)
        with log.open('w') as output:
            try:
                result = subprocess.run([str(binary), 'component', str(root / folder), compute], stdout=output, stderr=subprocess.STDOUT, timeout=180)
                code = result.returncode
            except subprocess.TimeoutExpired:
                code = 'timeout180s'
        record = {'component': component, 'folder': folder, 'compute': compute, 'exitCode': code}
        if metric_file.exists():
            record['metrics'] = json.loads(metric_file.read_text())
        records.append(record)
        (root / 'walavideo-benchmark-components.json').write_text(json.dumps(records, indent=2) + '\n')
        print(json.dumps(record), flush=True)
