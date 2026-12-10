"""Install validated native assets locally; no download, authentication or overwrite."""
import argparse
import json
import shutil
import tempfile
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("source", type=Path, help="Root used for the conversion and conformance checks")
parser.add_argument("--destination", required=True, type=Path, help="The app's Application Support model directory")
args = parser.parse_args()
if args.destination.exists():
    raise FileExistsError(args.destination)
args.destination.parent.mkdir(parents=True, exist_ok=True)
staging = Path(tempfile.mkdtemp(prefix="walavideo-model-install-", dir=args.destination.parent))
try:
    components = [("walavideo-encoder-10s", "encoder"), ("walavideo-text-dynamic", "text"),
                  ("walavideo-step-dynamic", "step"), ("walavideo-decoder-10s", "decoder")]
    for folder, name in components:
        source = next((args.source / folder).glob("*.aimodel"))
        shutil.copytree(source, staging / (name + ".aimodel"))
    for source, name in [("weights/t5-base/tokenizer.json", "tokenizer.json"),
                         ("weights/t5-base/README.md", "walavideo-T5-README.md"),
                         ("weights/sam-audio-small/LICENSE", "walavideo-SAM-LICENSE.txt"),
                         ("walavideo-dacvae-source/LICENSE", "walavideo-DACVAE-LICENSE.txt")]:
        shutil.copy2(args.source / source, staging / name)
    record = {"runtime": "Core AI float32", "sampleRate": 48000, "windowSamples": 480000,
              "textTokens": {"minimum": 1, "maximum": 512, "padding": "longest"}}
    for folder, key in [("sam-audio-small", "samWeights"), ("t5-base", "textWeights")]:
        record[key] = json.loads((args.source / "weights" / folder / "walavideo-weights-manifest.json").read_text())
    (staging / "walavideo-model.json").write_text(json.dumps(record, indent=2) + "\n")
    staging.rename(args.destination)
finally:
    if staging.exists():
        shutil.rmtree(staging)
print(args.destination)
