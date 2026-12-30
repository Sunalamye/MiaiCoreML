"""Load only the three published Miai 2613 checkpoints. No pickle or model code."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import stat
from release_io import staged_directory

RELEASE = json.loads(Path(__file__).with_name("release.json").read_text())
MODELS = {"3p": "Miai3P", "4p": "Miai4P", "4p-H": "Miai4PH"}


def read_verified(path):
    if path.name not in RELEASE["sha256"] or not path.is_file():
        raise ValueError(f"Expected a regular pinned file: {path}")
    with open(path, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > 128 * 1024 * 1024:
            raise ValueError("Invalid pinned file")
        raw = f.read(128 * 1024 * 1024 + 1)
    digest = hashlib.sha256(raw).hexdigest()
    if digest != RELEASE["sha256"][path.name]:
        raise ValueError(f"SHA-256 mismatch: {path.name}")
    return raw, digest


def verify(path):
    return read_verified(path)[1]


def fetch(destination):
    with staged_directory(destination) as stage:
        for name in RELEASE["sha256"]:
            url = f"https://github.com/nanomena/mikiri/releases/download/v2613/{name}"
            subprocess.run(["curl", "-qfsSL", "--retry", "3", "--proto", "=https",
                            "--proto-redir", "=https", "--max-time", "300", "-o", stage/name, url], check=True)
            verify(stage/name)


def load(folder, variant):
    import numpy as np
    path = folder / f"riichi-{variant}-2613.safetensors"
    raw, digest = read_verified(path)
    length = int.from_bytes(raw[:8], 'little')
    if not 0 < length <= len(raw) - 8:
        raise ValueError("Missing tensor header")
    header = json.loads(raw[8:8+length])
    manifest = json.loads(header.pop("__metadata__")["mikiri"])
    if manifest["release"] != f"Miai-{variant}-2613" or manifest["schema"] != "mikiri_v1":
        raise ValueError("Miai 2613 checkpoint required")
    weights = {}
    intervals = []
    for name, entry in header.items():
        lo, hi = entry["data_offsets"]
        if not 0 <= lo < hi <= len(raw) - 8 - length or any(d <= 0 for d in entry["shape"]):
            raise ValueError(f"Invalid tensor layout: {name}")
        intervals.append((lo, hi))
        data = memoryview(raw)[8+length+lo:8+length+hi]
        if entry["dtype"] == "BF16":
            # Widen exactly. Float16 has a different exponent and is not interchangeable.
            values = (np.frombuffer(data, "<u2").astype("<u4") << 16).view("<f4")
        elif entry["dtype"] == "F32":
            values = np.frombuffer(data, "<f4")
        else:
            raise ValueError(entry["dtype"])
        weights[name] = values.reshape(entry["shape"])
    end = 0
    for lo, hi in sorted(intervals):
        if lo != end:
            raise ValueError("Overlapping or missing tensor data")
        end = hi
    if not weights or end != len(raw) - 8 - length:
        raise ValueError("Unexpected trailing data")
    return manifest, weights, digest


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Fetch and verify release files in a new directory")
    parser.add_argument("output", type=Path)
    fetch(parser.parse_args().output)
