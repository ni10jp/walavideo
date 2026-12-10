#!/usr/bin/env python3
"""Build the app's Swift encoder and compare independently decoded pixels."""
import os
from pathlib import Path
import random
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parent
workspace = root.parents[2]
env = os.environ.copy()
env["SWIFT_MODULECACHE_PATH"] = "/private/tmp/walavideo-swift-module-cache"
env["CLANG_MODULE_CACHE_PATH"] = "/private/tmp/walavideo-clang-module-cache"

with tempfile.TemporaryDirectory(prefix="walavideo-webp-") as tmp:
    tmp = Path(tmp)
    executable = tmp / "walavideo-webp"
    main = tmp / "main.swift"
    main.write_text('''import Foundation
import CoreGraphics
let args = CommandLine.arguments
let width = Int(args[1])!
let height = Int(args[2])!
let pixels = Array(try Data(contentsOf: URL(fileURLWithPath: args[3])))
let profile = CGColorSpace(name: CGColorSpace.displayP3)!.copyICCData()! as Data
let data = try WalavideoWebPEncoder.encode(width: width, height: height, rgba: pixels, iccProfile: profile)
try data.write(to: URL(fileURLWithPath: args[4]))
''')
    encoder = workspace / "Packages/WalavideoCore/Sources/WalavideoCore/WalavideoWebPEncoder.swift"
    subprocess.run(["swiftc", "-O", str(encoder), str(main), "-o", str(executable)], check=True, env=env)
    rng = random.Random(67)
    cases = [
        ("single", 1, 1, bytes([23, 88, 201, 0])),
        ("transparent", 67, 31, bytes(rng.randrange(256) for _ in range(67 * 31 * 4))),
        ("one-column", 1, 4110, bytes([42, 5, 70, 130]) * 4110),
        ("repeated", 4097, 3, bytes([4, 150, 39, 255]) * (4097 * 3)),
        ("alternating", 133, 23, bytes([2, 50, 200, 0, 1, 255, 43, 128]) * (133 * 23 // 2) + bytes([2, 50, 200, 0])),
    ]
    row = bytes(v for x in range(3840) for v in (x % 256, (x // 5) % 256, (x // 15) % 256, x % 256))
    cases.append(("4k", 3840, 2160, row * 2160))
    for name, width, height, rgba in cases:
        source, output, decoded = (tmp / f"walavideo-{name}.{extension}" for extension in ("rgba", "webp", "decoded"))
        source.write_bytes(rgba)
        started = time.monotonic()
        subprocess.run([str(executable), str(width), str(height), str(source), str(output)], check=True)
        elapsed = time.monotonic() - started
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(output), "-f", "rawvideo", "-pix_fmt", "rgba", str(decoded)], check=True)
        if decoded.read_bytes() != rgba:
            raise AssertionError(f"{name}: pixels differ")
        subprocess.run(["dwebp", str(output), "-o", str(tmp / "walavideo-decoded.png")], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        print(f"{name}: pixel-identical; {output.stat().st_size} bytes; process {elapsed:.3f} s", flush=True)
