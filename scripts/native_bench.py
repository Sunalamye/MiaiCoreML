#!/usr/bin/env python3
"""Compile the standalone Mikiri reference timer and validate every output byte."""
import argparse
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from checkpoints import MODELS, verify

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
for key in ("source", "build", "weights", "samples", "output"):
    parser.add_argument(key, type=Path)
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=False)
footprint = ROOT/"Benchmarks/Sources/Footprint"
with TemporaryDirectory() as d:
    compiler = ["xcrun", "clang", "-O3", "-Wall", "-Wextra", "-Werror", "-I", footprint/"include"]
    obj = Path(d)/"memory.o"
    exe = Path(d)/"native"
    subprocess.run(compiler + ["-c", footprint/"Footprint.c", "-o", obj], check=True)
    compiler[1] = "clang++"
    subprocess.run(compiler + ["-std=c++17", "-I", args.source/"src", ROOT/"Benchmarks/native.cpp", obj,
                              "-L", args.build, "-lmikiri_c", "-Wl,-rpath," + str(args.build.resolve()),
                              "-o", exe], check=True)
    for index in range(2):
        for v in list(MODELS)[::1 if index == 0 else -1]:
            weights = args.weights/f"riichi-{v}-2613.safetensors"
            verify(weights)
            report = subprocess.check_output([exe, weights, args.samples/f"{v}.in", args.samples/f"{v}.out"])
            metrics = json.loads(report)
            print(index, v, len(metrics["elapsedNS"]), "frames", metrics["peakBytes"], "bytes", flush=True)
            (args.output/f"{v}-{index}.json").write_bytes(report)
