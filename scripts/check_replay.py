#!/usr/bin/env python3
"""Cross-check Swift MJAI projection and action decoding against native Mikiri."""
import argparse
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from checkpoints import MODELS
from measure import evaluate


def check(args, folder, variant):
    ref = json.loads((args.samples/f"{variant}.json").read_text())
    capture = folder / f"{variant}.out"
    result = json.loads(subprocess.check_output([
        args.executable, args.store, variant, "fp32", "cpuOnly",
        args.fixtures/ref["fixture"], capture, "review"]))
    if result["frames"] != len(ref["frames"]) or len(result["decisions"]) != len(ref["choices"]):
        raise ValueError("Missing review frames or choices")
    for actual, expected in zip(result["decisions"], ref["choices"]):
        actions = dict(expected["actions"])
        if actual["line"] != expected["line"] or len(actual["options"]) != min(3, len(actions)):
            raise ValueError("Mismatched decision line or choice count")
        for option in actual["options"]:
            if json.loads(option["actionJSON"]) != actions[option["id"]]:
                raise ValueError("Wrong action mapping")
    stats = evaluate(args.samples, variant, capture)
    if stats["mismatchLines"] or any(stats["errors"][key]["maxAbs"] > 0.005 for key in ("policy", "danger")):
        raise ValueError(f"Native review discrepancy for {variant}: {stats}")
    print(variant, result["hands"], "hands,", result["frames"], "frames,",
          len(result["decisions"]), "decisions, top 3 labels checked,", stats["matching"], "top-1 matches")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("executable", "store", "samples", "fixtures"):
        parser.add_argument(key, type=Path)
    options = parser.parse_args()
    with TemporaryDirectory() as tmp:
        for key in MODELS:
            check(options, Path(tmp), key)
