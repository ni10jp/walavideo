"""Fetch reviewed SAM Audio or DAC-VAE sources, without models or dependencies."""

import argparse
import hashlib
import json
import urllib.request
from pathlib import Path

REVISION = "bb4c6999d2677c7402360e426afc01ddfad6dce0"
FILES = ["LICENSE", "README.md", "pyproject.toml", "sam_audio/model/config.py",
         "sam_audio/model/model.py", "sam_audio/model/transformer.py", "sam_audio/model/align.py",
         "sam_audio/model/patcher.py", "sam_audio/model/rope.py", "sam_audio/model/codec.py",
         "sam_audio/model/text_encoder.py", "sam_audio/processor.py"]

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("destination", type=Path)
parser.add_argument("--codec", action="store_true")
args = parser.parse_args()
repository = "facebookresearch/sam-audio"
revision, files = REVISION, FILES
if args.codec:
    repository = "facebookresearch/dacvae"
    revision = "414c20785fc3a28373073ea8ef7a1316eeeaca6e"
    files = ["LICENSE", "dacvae/model/dacvae.py", "dacvae/nn/layers.py", "dacvae/nn/bottleneck.py"]
records = []
for filename in files:
    url = f"https://raw.githubusercontent.com/{repository}/{revision}/{filename}"
    with urllib.request.urlopen(url, timeout=30) as response:
        data = response.read()
    path = args.destination / filename
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    records.append({"path": filename, "url": url, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
manifest = {"repository": repository, "revision": revision, "files": records}
(args.destination / "walavideo-source-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(json.dumps({"revision": revision, "files": len(records), "bytes": sum(item["bytes"] for item in records)}))
