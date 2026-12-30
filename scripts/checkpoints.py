"""Load only the three published Miai 2613 checkpoints. No pickle or model code."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

RELEASE = json.loads(Path(__file__).with_name("release.json").read_text())
MODELS = {"3p": "Miai3P", "4p": "Miai4P", "4p-H": "Miai4PH"}


def verify(path):
    if path.is_symlink() or not path.is_file() or path.name not in RELEASE["sha256"]:
        raise ValueError(f"Expected a regular pinned file: {path}")
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if digest != RELEASE["sha256"][path.name]:
        raise ValueError(f"SHA-256 mismatch: {path.name}")
    return digest


def fetch(destination):
    destination = destination.absolute()
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Use a new directory: {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=destination.parent) as d:
        stage = Path(d) / "download"
        stage.mkdir()
        for name in RELEASE["sha256"]:
            url = f"https://github.com/nanomena/mikiri/releases/download/v2613/{name}"
            subprocess.run(["curl", "-qfsSL", "--retry", "3", "--proto", "=https",
                            "--proto-redir", "=https", "--max-time", "300", "-o", stage/name, url], check=True)
            verify(stage/name)
        if destination.exists() or destination.is_symlink():
            raise FileExistsError(destination)
        os.rename(stage, destination)


def load(folder, variant):
    import numpy as np
    path = folder / f"riichi-{variant}-2613.safetensors"
    digest = verify(path)
    raw = path.read_bytes()
    length = int.from_bytes(raw[:8], 'little')
    header = json.loads(raw[8:8+length])
    manifest = json.loads(header.pop("__metadata__")["mikiri"])
    if manifest["release"] != f"Miai-{variant}-2613" or manifest["schema"] != "mikiri_v1":
        raise ValueError("Miai 2613 checkpoint required")
    weights = {}
    for name, entry in header.items():
        lo, hi = entry["data_offsets"]
        data = memoryview(raw)[8+length+lo:8+length+hi]
        if entry["dtype"] == "BF16":
            # Widen exactly. Float16 has a different exponent and is not interchangeable.
            values = (np.frombuffer(data, "<u2").astype("<u4") << 16).view("<f4")
        elif entry["dtype"] == "F32":
            values = np.frombuffer(data, "<f4")
        else:
            raise ValueError(entry["dtype"])
        weights[name] = values.reshape(entry["shape"])
    return manifest, weights, digest


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Fetch and verify release files in a new directory")
    parser.add_argument("output", type=Path)
    fetch(parser.parse_args().output)
