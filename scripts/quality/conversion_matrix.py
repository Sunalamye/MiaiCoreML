#!/usr/bin/env python3
"""Execute one semantic change per graph. A graph that fails to compile is inconclusive."""
import json
from pathlib import Path
import shutil
import sys
from engine import ROOT, arguments, classify_python, edit, execute, process

CASES = Path(__file__).with_name("conversion_cases.py")
VARIANTS = ("3p", "4p", "4p-H")


def plan():
    for i, (key, before, after) in enumerate([
        ("rms", "mb.square(x=x)", "mb.abs(x=x)"),
        ("epsilon", "1.0e-6", "1.0e-3"),
        ("scale", "mb.mul(x=y, y=gain)", "mb.add(x=y, y=gain)"),
        ("frequency", "10000.0", "1000.0"),
        ("phase-left", "mb.sub(x=mb.mul(x=a", "mb.add(x=mb.mul(x=a"),
        ("phase-right", "mb.add(x=mb.mul(x=b", "mb.sub(x=mb.mul(x=b"),
        ("grid", "x=exponent, y=7.", "x=exponent, y=6."),
        ("exponent", "mb.floor(", "mb.ceil("),
        ("round", "mb.round(", "mb.floor("),
        ("attention-scale", "y=0.125", "y=0.25"),
        ("attention-bias", "mb.add(x=score, y=bias)", "score"),
        ("attention-axis", "x=score, axis=-1", "x=score, axis=-2"),
        ("padding", "np.pad(table, ((1, 0), (0, 0)))", "np.pad(table, ((1, 0), (0, 0)), mode='edge')"),
        ("token", "x=cells, y=1", "x=mb.abs(x=cells), y=0"),
        ("summation", "mb.reduce_sum(x=tokens", "mb.reduce_mean(x=tokens"),
        ("key", 'y=weight(prefix + ".embed.key")', 'y=-weight(prefix + ".embed.key")'),
        ("embedding-phase", "math.log(0.003)", "math.log(0.03)"),
        ("ffn-activation", "mb.relu(x=linear", "mb.abs(x=linear"),
        ("ffn-power", "mb.square(x=hidden)", "hidden"),
        ("ffn-skip", "mb.add(x=x, y=linear", "mb.sub(x=x, y=linear"),
        ("spatial-split", "q, k, v = mb.split(x=linear(norm(x), path + \".qkv\"), num",
         "q, v, k = mb.split(x=linear(norm(x), path + \".qkv\"), num"),
        ("spatial-source", "k, v = tapped", "v, k = tapped"),
        ("spatial-query", "q = norm(spatial_heads(q)", "q = norm(spatial_heads(mb.reverse(x=q, axes=[-1]))"),
        ("spatial-skip", "mb.add(x=x, y=mixed), (k, v)", "mb.sub(x=x, y=mixed), (k, v)"),
        ("read-tiles", "begin=[0, 0], size=[tiles", "begin=[1, 0], size=[tiles"),
        ("read-state", "keys - 1, 0", "keys - 2, 0"),
        ("read-order", "in (table, glob)", "in (glob, table)"),
        ("position", "x=position, y=frequencies(32)", "x=position, y=frequencies(32) * 2"),
        ("valid", "mb.less(x=np.arange", "mb.less_equal(x=np.arange"),
        ("mask-location", "pad, np.zeros(1, np.float32)", "np.zeros(1, np.float32), pad"),
        ("temporal-split", "q, k, v = mb.split(x=linear(norm(x), path + \".qkv\"), axis",
         "q, v, k = mb.split(x=linear(norm(x), path + \".qkv\"), axis"),
        ("temporal-key", "bf16(rotate(k, cos, sin))", "bf16(k)"),
        ("temporal-value", "v = bf16(mb.reshape(x=v, shape=[streams, 64]))", "v = mb.reshape(x=v, shape=[streams, 64])"),
        ("temporal-order", "for row in (k, v)", "for row in (v, k)"),
        ("temporal-index", "past[len(updates)]", "past[0]"),
        ("temporal-append", "prev, mb.expand_dims(x=row, axes=[1])", "mb.expand_dims(x=row, axes=[1]), prev"),
        ("temporal-source", "kv = tapped", "kv = tapped[::-1]"),
        ("temporal-query", "rotate(q, cos, sin)", "rotate(q, sin, cos)"),
        ("temporal-skip", "mb.add(x=x, y=mixed), kv", "mb.sub(x=x, y=mixed), kv"),
        ("grouped-heads", "a = attention(q, kv[0]", "a = attention(mb.reverse(x=q, axes=[1]), kv[0]"),
        ("layer-order", "layer in range(6)", "layer in reversed(range(6))"),
        ("actor-tap", 'heads(x, "actor"', 'heads(mb.concat(values=[z, z], axis=-1), "actor"'),
        ("outcome-tap", 'heads(z, "outcome"', 'heads(mb.slice_by_size(x=x, begin=[0, 0], size=[keys, 256]), "outcome"'),
        ("legal", "mb.greater(x=legal", "mb.less(x=legal"),
        ("logits-default", "np.full(actions, -1.e30", "np.full(actions, -100."),
        ("policy", "mb.softmax(x=logits", "mb.softmax(x=mb.mul(x=logits, y=0.5)"),
        ("endings-axis", "x=ending, axis=-1", "x=ending, axis=0"),
        ("endings-mask", "mb.expand_dims(x=legal", "mb.expand_dims(x=mb.add(x=legal, y=1.)"),
        ("value-axis", '"outcome.value", True), axis=-1', '"outcome.value", True), axis=0'),
        ("temperature", 'float(outcome["temperature_unit"])', 'float(outcome["temperature_unit"]) * 2'),
        ("red-tile", "main, red = mb.split", "red, main = mb.split"),
        ("red-row", '["red_tile_rows"], np.int32', '["red_tile_rows"][::-1], np.int32'),
        ("danger-axis", 'axis=-1, name="danger"', 'axis=-2, name="danger"'),
        ("danger-order", "values=[main, special]", "values=[special, main]"),
        ("delta", "values=updates", "values=updates[::-1]"),
        ("version", 'model.version = "2613"', 'model.version = "2614"'),
        ("author", 'model.author = "Miai Mahjong by nanomena', 'model.author = "Miai Mahjong'),
        ("license", 'model.license = "Miai Model License 1.0"', 'model.license = ""'),
        ("modification", 'f"Modified for Core ML', 'f"Native Core ML'),
        ("contract", '"miai.contract": "1"', '"miai.contract": "2"'),
        ("encoding", '"miai.encoding": spec["encoding"]', '"miai.encoding": "other"'),
        ("checkpoint", '"miai.sha256": digest', '"miai.sha256": "unknown"'),
        ("precision", '"miai.precision": precision', '"miai.precision": "other"'),
        ("variant", '"miai.variant": variant', '"miai.variant": "other"'),
    ]):
        yield edit("scripts/convert.py", "conversion", "convert-"+key, before, after, VARIANTS[i % 3])


def prepare(folder):
    (folder/"scripts").mkdir()
    for file in ("convert.py", "measure.py", "checkpoints.py", "release_io.py", "release.json"):
        shutil.copyfile(ROOT/"scripts"/file, folder/"scripts"/file)


def check(folder, _, log, mutation):
    variants = [mutation.test] if mutation else VARIANTS
    run, text = process([sys.executable, CASES, *variants], folder, log, timeout=300)
    run["status"] = classify_python(run, text)
    run["cases"] = [line for line in text.splitlines() if line.startswith("CHECK_PASSED")]
    if run["status"] == "survived" and len(run["cases"]) != len(variants):
        run["status"] = "not-run"
    return run


def baseline(folder, setup, output, probes):
    result = check(folder, setup, output.with_suffix(".log"), None)
    output.with_suffix(".json").write_text(json.dumps(result, indent=2))
    if result["status"] != "survived":
        raise RuntimeError(f"Conversion baseline failed: {result}")


if __name__ == "__main__":
    args = arguments(__doc__).parse_args()
    execute(args, list(plan()), prepare, check, baseline)
