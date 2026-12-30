#!/usr/bin/env python3
"""Run identical native-projected hands in isolated processes with CPU fallback disabled."""
import argparse
from itertools import product
import json
from pathlib import Path
import subprocess
import time

import numpy as np
from checkpoints import MODELS

HARDWARE = ("all", "cpuOnly", "cpuAndGPU", "cpuAndNeuralEngine")
CONFIGS = list(product(MODELS, ("fp32", "mixed"), HARDWARE))
FIELDS = ("logits", "policy", "endings", "danger", "values", "temperature")


def dimensions(v):
    players = int(v[0])
    actions, tiles = (409, 29) if players == 3 else (684, 37)
    return [actions, actions, actions * 32, tiles * (players-1) * 7, 64, 1]


def read(path, variant, count):
    widths = dimensions(variant)
    data = np.memmap(path, mode="r", dtype="<f4")
    if len(data) != count * sum(widths):
        raise ValueError(f"Output length mismatch for {path.name}")
    return dict(zip(FIELDS, np.hsplit(data.reshape(count, -1), np.cumsum(widths)[:-1])))


def evaluate(folder, variant, output):
    cases = json.loads((folder/f"{variant}.json").read_text())["frames"]
    multi = np.array([i["legal"] > 1 for i in cases])
    n = len(cases)
    reference = read(folder / f"{variant}.out", variant, n)
    ml = read(output, variant, n)
    errors = {}
    for name in FIELDS:
        delta = np.abs(reference[name] - ml[name])
        if not np.isfinite(delta).all():
            raise ValueError(f"Nonfinite error in {name}")
        errors[name] = dict(maxAbs=float(delta.max()), meanAbs=float(delta.mean(dtype=np.float64)))
    mismatch = reference["policy"].argmax(1) != ml["policy"].argmax(1)
    if np.any(mismatch & ~multi) or not np.any(multi):
        raise ValueError("Incorrect forced action or empty reference")
    return dict(errors=errors, decisions=int(multi.sum()), matching=int((multi & ~mismatch).sum()),
                mismatchLines=[cases[i]["line"] for i in np.flatnonzero(mismatch)])


def measure(executable, store, samples, work, repeat):
    work.mkdir(exist_ok=False, parents=True)
    # Reverse on alternate passes to reduce fixed-order and thermal effects.
    for index in range(repeat):
        for variant, precision, hardware in CONFIGS[::1 if index % 2 == 0 else -1]:
            key = f"{variant}-{precision}-{hardware}-{index}"
            out = work / f"{key}.out"
            cmd = [executable, store, variant, precision, hardware, samples/f"{variant}.in", out, "measure"]
            started = time.monotonic()
            proc = subprocess.run(cmd, capture_output=True, timeout=300, check=False)
            if proc.returncode != 0:
                (work/f"{key}.log").write_bytes(proc.stderr)
                raise RuntimeError(f"{key} failed with code {proc.returncode}. See {work.name}/{key}.log")
            data = json.loads(proc.stdout)
            if data["configuration"] != hardware or data["frames"] != len(data["elapsedNS"]):
                raise ValueError(f"{key}: wrong configuration or measurement count")
            data.update(evaluate(samples, variant, out))
            if data["frames"] != len(json.loads((samples/f"{variant}.json").read_text())["frames"]):
                raise ValueError("Incomplete recording")
            data.update(variant=variant, precision=precision, passIndex=index)
            (work/f"{key}.json").write_text(json.dumps(data, indent=2, sort_keys=True))
            out.unlink()
            ms = np.asarray(data["elapsedNS"]) / 1e6
            print(key, f"{time.monotonic()-started:.1f}s", f"{ms.mean():.2f}/{np.percentile(ms,95):.2f}ms",
                  f'{data["matching"]}/{data["decisions"]}', data["preferredOps"],
                  f'Δp={data["errors"]["policy"]["maxAbs"]:.5f}', flush=True)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for key in ("executable", "store", "samples", "output"):
        cli.add_argument(key, type=Path)
    cli.add_argument("--repeat", type=int, default=2, choices=range(1, 11))
    args = cli.parse_args()
    measure(args.executable, args.store, args.samples, args.output, args.repeat)
