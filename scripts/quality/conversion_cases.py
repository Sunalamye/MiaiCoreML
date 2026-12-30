"""Exercise a freshly converted model in Core ML against the Accelerate reference."""
from contextlib import redirect_stderr
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

import coremltools as ct
import numpy as np

sys.path.insert(0, str(Path.cwd()/"scripts"))
from convert import convert
from checkpoints import MODELS, RELEASE
from measure import read

# Absolute errors vs Accelerate. The history test separately requires bit-exact
# per-frame delta from an independent, previously validated Core ML conversion.
ERR = {"logits": 0.015, "policy": 0.002, "endings": 0.001, "danger": 0.001,
       "values": 0.001, "temperature": 0.00001}


def compare(model, variant):
    references = Path(os.environ["MIAI_REFERENCES"])
    original = Path(os.environ["MIAI_PROGRAMS"])/"fp32"/(MODELS[variant]+".mlpackage")
    oracle = ct.models.MLModel(str(original), compute_units=ct.ComputeUnit.CPU_ONLY)
    frames = json.loads((references/f"{variant}.json").read_text())["frames"]
    native = read(references/f"{variant}.out", variant, len(frames))
    keys, slots, actions = (31, 60, 409) if variant == "3p" else (39, 72, 684)
    dtype = np.dtype([("pos", "<u4"), ("cells", "<i4", (keys, slots)), ("mask", "u1", (actions,))])
    cases = np.fromfile(references/f"{variant}.in", dtype=dtype)
    history = np.zeros((12, keys * 2, 127, 64), dtype=np.float32)
    if len(cases) != len(frames):
        raise RuntimeError("Missing native projection")
    print("CHECK_STARTED", variant, flush=True)
    meta = model.user_defined_metadata
    assert model.version == "2613" and model.license == "Miai Model License 1.0", "release / license"
    assert "nanomena" in model.author and "Modified" in model.short_description, "origin / modification notice"
    assert meta["miai.precision"] == "fp32" and meta["miai.variant"] == variant, "precision / variant"
    assert meta["miai.sha256"] == RELEASE["sha256"][f"riichi-{variant}-2613.safetensors"], "origin digest"
    assert meta["miai.encoding"] == oracle.user_defined_metadata["miai.encoding"], "encoding"
    assert meta["miai.contract"] == "1", "model contract"
    checked = 0
    for i, row in enumerate(cases):
        pos = int(row["pos"])
        if i > 0 and pos == 0:
            break
        inp = dict(history=history, position=np.array([pos], np.float32),
                   legal=row["mask"].astype(np.float32), cells=row["cells"].copy())
        actual = model.predict(inp)
        expected = oracle.predict(inp)
        assert set(actual) == set(expected) == set(ERR) | {"delta"}, "output names"
        for field, budget in ERR.items():
            v = actual[field].ravel()
            tag = f"{variant} frame {pos} {field}"
            assert np.isfinite(v).all(), f"{tag} finite"
            assert v.shape == native[field][i].shape, f"{tag} size"
            diff = float(np.abs(v - native[field][i]).max())
            assert diff <= budget, f"{tag} abs diff {diff} > {budget}"
            if field == "policy":
                assert v.argmax() == native[field][i].argmax(), f"{tag} top action"
            assert np.allclose(v, expected[field].ravel(), rtol=1e-6, atol=1e-6), f"{tag} CPU parity"
        delta = actual["delta"]
        assert np.isfinite(delta).all() and np.array_equal(delta, expected["delta"]), f"{variant} frame {pos} K/V"
        history[:, :, pos % 127, :] = delta
        checked += 1
    assert checked == (70 if variant == "3p" else 150), "incomplete reference hand"
    print(f"CHECK_PASSED {variant} {checked} frames", flush=True)


def run(variant):
    with TemporaryDirectory(dir=Path.cwd()) as d:
        folder = Path(d)
        with open(os.devnull, "w") as sink, redirect_stderr(sink):
            convert(Path(os.environ["MIAI_WEIGHTS"]), folder, variant)
        path = folder/(MODELS[variant]+".mlpackage")
        model = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_ONLY)
        compare(model, variant)


if __name__ == "__main__":
    for key in sys.argv[1:]:
        run(key)
