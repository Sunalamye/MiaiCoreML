#!/usr/bin/env python3
"""Build temporary native references from completed, seat-limited regression fixtures."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import time

import numpy as np
from checkpoints import MODELS, RELEASE, verify

FIXTURES = {3: "replay-sanma-20261009-164439.mjai.jsonl", 4: "replay-20260803-020304.mjai.jsonl"}


def chronological(events):
    """Old seat-limited exports omit the concealed dealer draw. Keep source line numbers."""
    hand = None
    seat = events[0]["id"]
    for line, event in enumerate(events, 1):
        kind = event["type"]
        if kind == "start_kyoku":
            hand = event
        elif hand is not None and kind != "dora":
            dealer = hand["oya"]
            if kind == "tsumo":
                if event["actor"] != dealer:
                    raise ValueError("Opening draw by a non-dealer")
            elif kind in {"dahai", "reach", "ankan", "kita", "nukidora", "hora"}:
                if event["actor"] != dealer or dealer == seat:
                    raise ValueError("Cannot reconstruct a missing private draw")
                yield line, {"type": "tsumo", "actor": dealer, "pai": "?"}
            hand = None
        yield line, event


def render(library, weights, fixtures, destination, variant):
    players = int(variant[0])
    path = weights / f"riichi-{variant}-2613.safetensors"
    verify(path)
    model = library.load_file(path)
    fixture = fixtures / FIXTURES[players]
    events = [json.loads(line) for line in fixture.read_bytes().splitlines()]
    if events[0]["type"] != "start_game" or events[-1]["type"] != "end_game":
        raise ValueError("Expected a complete game")
    projector = library.new_projector(players=players, seat=events[0]["id"],
                                      bot="H" if variant == "4p-H" else "A", east_only=False)
    frames = []
    choices = []
    samples = []
    ring = model.new_ring()
    pos = 0
    with (destination/f"{variant}.in").open("xb") as inputs, \
            (destination/f"{variant}.out").open("xb") as outputs:
        for line, event in chronological(events):
            if event["type"] in ("start_game", "start_kyoku"):
                ring.reset()
                pos = 0
            if event["type"] == "nukidora":
                event.update(type="kita", pai="N")
            frame = projector.apply(event)
            if frame is None:
                continue
            if not frames:
                for _ in range(8):
                    model.advance(ring, frame.cells, frame.mask, with_outcome=True)
                ring.reset()
            inputs.write(struct.pack("<I", pos))
            inputs.write(frame.cells.astype("<i4").tobytes())
            inputs.write(frame.mask.astype("u1").tobytes())
            begin = time.perf_counter_ns()
            ref = model.advance(ring, frame.cells, frame.mask, with_outcome=True)
            samples.append(time.perf_counter_ns() - begin)
            for field in (ref.logits, ref.probabilities, ref.outcome_action_probs,
                          ref.outcome_tile_danger, ref.outcome_value_probs, ref.outcome_temperature):
                if not np.isfinite(field).all():
                    raise ValueError("Invalid native output")
                outputs.write(field.astype("<f4").tobytes())
            count = int(frame.mask.sum())
            frames.append({"line": line, "pos": pos, "legal": count})
            if frame.actions:
                choices.append({"line": line, "actions": frame.actions})
            pos += 1
    summary = {"variant": variant, "frames": frames, "choices": choices, "elapsedNS": samples,
               "fixture": fixture.name, "fixtureSHA256": hashlib.sha256(fixture.read_bytes()).hexdigest()}
    (destination/f"{variant}.json").write_text(json.dumps(summary))
    print(variant, len(frames), "frames,", sum(i["legal"] > 1 for i in frames), "multi-choice,",
          "longest hand", 1 + max(i["pos"] for i in frames), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("source", "library", "weights", "fixtures", "output"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=args.source, text=True).strip()
    if revision != RELEASE["revision"] or subprocess.check_output(
            ["git", "status", "--porcelain", "--untracked-files=no"], cwd=args.source):
        raise ValueError("Use a clean Mikiri v2613 source checkout")
    if "Accelerate.framework" not in subprocess.check_output(["otool", "-L", args.library], text=True):
        raise ValueError("Reference must link Accelerate")
    sys.path.insert(0, str(args.source / "bindings/python"))
    from mikiri import MikiriLibrary
    library = MikiriLibrary(args.library)
    args.output.mkdir(parents=True, exist_ok=False)
    for variant in MODELS:
        render(library, args.weights, args.fixtures, args.output, variant)


if __name__ == "__main__":
    main()
