#!/usr/bin/env python3
"""Export Mikiri 2613 to an explicit-state Core ML program, one observation per call."""
import argparse
import math
from pathlib import Path
import tempfile

import coremltools as ct
from coremltools.converters.mil.mil import Builder as mb, types
import numpy as np

from checkpoints import load, MODELS

TARGET = ct.target.iOS17


def norm(x, gain=None):
    mean = mb.reduce_mean(x=mb.square(x=x), axes=[-1], keep_dims=True)
    scale = mb.rsqrt(x=mb.add(x=mean, y=1.0e-6), epsilon=0.0)
    y = mb.mul(x=x, y=scale)
    return mb.mul(x=y, y=gain) if gain is not None else y


def frequencies(half):
    return np.array([1 / math.pow(10000.0, i / half) for i in range(half)], dtype=np.float32)


def rotate(x, cos, sin):
    a, b = mb.split(x=x, num_splits=2, axis=-1)
    return mb.concat(values=[
        mb.sub(x=mb.mul(x=a, y=cos), y=mb.mul(x=b, y=sin)),
        mb.add(x=mb.mul(x=b, y=cos), y=mb.mul(x=a, y=sin)),
    ], axis=-1)


def bf16(x):
    """Round temporal K/V to the native BF16 ring grid without an FP16 cast."""
    # All normal activations have 7 fraction bits after rounding. Clamp only
    # the exponent calculation so exact zero cannot cause log(0) or 0 / 0.
    amplitude = mb.maximum(x=mb.abs(x=x), y=1e-30)
    exponent = mb.floor(x=mb.mul(x=mb.log(x=amplitude, epsilon=0.), y=float(math.log2(math.e))))
    step = mb.exp2(x=mb.sub(x=exponent, y=7.))
    return mb.mul(x=mb.round(x=mb.real_div(x=x, y=step)), y=step)


def attention(q, k, v, bias=None):
    score = mb.mul(x=mb.matmul(x=q, y=k, transpose_y=True), y=0.125)
    if bias is not None:
        score = mb.add(x=score, y=bias)
    return mb.matmul(x=mb.softmax(x=score, axis=-1), y=v)


def build_program(spec, tensors):
    actor, outcome = spec["actor"], spec["outcome"]
    keys, slots = actor["keys"], actor["slots"]
    actions, tiles = actor["actions"], actor["tile_keys"]
    streams, capacity = keys * 2, actor["window"] - 1
    pending = set(tensors)

    def weight(name):
        pending.remove(name)
        return tensors[name]

    def linear(x, name, bias=False):
        opt = {"bias": weight(name + ".bias")} if bias else {}
        return mb.linear(x=x, weight=weight(name + ".weight"), name=name.replace(".", "_"), **opt)

    def embed(cells, prefix):
        table = weight(prefix + ".embed.cell")
        # Slot -1 is padding. Give it a row of exact zeroes.
        table = np.pad(table, ((1, 0), (0, 0)))
        tokens = mb.gather(x=table, indices=cells, axis=0)
        rows = mb.add(x=mb.reduce_sum(x=tokens, axes=[1]), y=weight(prefix + ".embed.key"))
        angles = np.float32(math.log(0.003)) * frequencies(table.shape[1] // 2)
        return rotate(rows, np.cos(angles), np.sin(angles))

    def ffn(x, path):
        hidden = mb.relu(x=linear(norm(x), path + ".up"))
        return mb.add(x=x, y=linear(mb.square(x=hidden), path + ".down"))

    def spatial_heads(x):
        return mb.transpose(x=mb.reshape(x=x, shape=[keys, 4, 64]), perm=[1, 0, 2])

    def spatial(x, path, tapped=None):
        if tapped is None:
            q, k, v = mb.split(x=linear(norm(x), path + ".qkv"), num_splits=3, axis=-1)
            k = norm(spatial_heads(k), weight(path + ".k_norm"))
            v = spatial_heads(v)
        else:
            q = linear(norm(x), path + ".query")
            k, v = tapped
        q = norm(spatial_heads(q), weight(path + ".q_norm"))
        rows = mb.transpose(x=attention(q, k, v), perm=[1, 0, 2])
        mixed = linear(mb.reshape(x=rows, shape=[keys, 256]), path + ".output")
        return mb.add(x=x, y=mixed), (k, v)

    def heads(x, prefix, classes):
        x = norm(x, weight(prefix + ".output_norm"))
        tile_rows = mb.slice_by_size(x=x, begin=[0, 0], size=[tiles, -1])
        state = mb.slice_by_size(x=x, begin=[keys - 1, 0], size=[1, -1])
        table = linear(tile_rows, prefix + ".readout.tile", True)
        glob = linear(state, prefix + ".readout.global", True)
        scores = mb.concat(values=[mb.reshape(x=y, shape=[-1, classes]) for y in (table, glob)], axis=0)
        return scores, state, tile_rows

    @mb.program(input_specs=[
        mb.TensorSpec(shape=(keys, slots), dtype=types.int32),
        mb.TensorSpec(shape=(actions,)),
        mb.TensorSpec(shape=(12, streams, capacity, 64)),
        mb.TensorSpec(shape=(1,)),
    ], opset_version=TARGET)
    def step(cells, legal, history, position):
        ids = mb.add(x=cells, y=1)
        x, z = embed(ids, "actor"), embed(ids, "outcome")
        phase = mb.mul(x=position, y=frequencies(32))
        cos, sin = mb.cos(x=phase), mb.sin(x=phase)
        past = mb.split(x=history, num_splits=12, axis=0)
        valid = mb.less(x=np.arange(capacity, dtype=np.float32), y=position)
        pad = mb.select(cond=valid, a=np.zeros(capacity, np.float32),
                        b=np.full(capacity, -1.e30, np.float32))
        bias = mb.concat(values=[pad, np.zeros(1, np.float32)], axis=0)
        updates = []

        def temporal(x, path, tapped=None):
            if tapped is None:
                q, k, v = mb.split(x=linear(norm(x), path + ".qkv"), axis=1,
                                   split_sizes=[384, 128, 128])
                k = norm(mb.reshape(x=k, shape=[streams, 64]), weight(path + ".k_norm"))
                k = bf16(rotate(k, cos, sin))
                v = bf16(mb.reshape(x=v, shape=[streams, 64]))
                kv = []
                for row in (k, v):
                    prev = mb.squeeze(x=past[len(updates)], axes=[0])
                    updates.append(row)
                    kv.append(mb.concat(values=[prev, mb.expand_dims(x=row, axes=[1])], axis=1))
            else:
                q = linear(norm(x), path + ".query")
                kv = tapped
            # Six query heads share two KV heads in groups of three per key.
            q = norm(mb.reshape(x=q, shape=[streams, 3, 64]), weight(path + ".q_norm"))
            q = rotate(q, cos, sin)
            a = attention(q, kv[0], kv[1], bias)
            mixed = linear(mb.reshape(x=a, shape=[keys, 384]), path + ".output")
            return mb.add(x=x, y=mixed), kv

        for layer in range(6):
            p = f"actor.blocks.{layer}."
            d = f"outcome.blocks.{layer}."
            x, _ = spatial(x, p + "pre_spatial")
            x = ffn(x, p + "pre_ffn")
            x, tk = temporal(x, p + "temporal")
            x = ffn(x, p + "mid_ffn")
            x, sk = spatial(x, p + "post_spatial")
            x = ffn(x, p + "post_ffn")
            z, _ = temporal(z, d + "temporal", tk)
            z, _ = spatial(z, d + "spatial", sk)
            z = ffn(z, d + "ffn")

        raw, _, _ = heads(x, "actor", 1)
        logits = mb.select(cond=mb.greater(x=legal, y=0.), a=mb.reshape(x=raw, shape=[actions]),
                           b=np.full(actions, -1.e30, np.float32), name="logits")
        policy = mb.softmax(x=logits, axis=-1, name="policy")
        ending, state, tile = heads(z, "outcome", 32)
        endings = mb.mul(x=mb.softmax(x=ending, axis=-1), y=mb.expand_dims(x=legal, axes=[1]), name="endings")
        values = mb.softmax(x=linear(state, "outcome.value", True), axis=-1, name="values")
        temperature = mb.mul(x=mb.exp(x=linear(state, "outcome.temperature", True)),
                             y=float(outcome["temperature_unit"]), name="temperature")
        # The second slot has meaning only for the two/three red fives.
        danger = linear(tile, "outcome.tile_danger", True)
        main, red = mb.split(x=danger, axis=-1, num_splits=2)
        special = mb.gather(x=red, indices=np.array(spec["riichi"]["red_tile_rows"], np.int32), axis=0)
        all_tiles = mb.concat(values=[main, special], axis=0)
        dangers = mb.softmax(x=mb.reshape(x=all_tiles, shape=[-1, outcome["opponents"], 7]),
                             axis=-1, name="danger")
        delta = mb.stack(values=updates, axis=0, name="delta")
        return logits, policy, endings, values, temperature, dangers, delta

    if pending:
        raise ValueError(f"Unused tensors: {sorted(pending)}")
    return step


def convert(folder, destination, variant, precision):
    spec, tensors, digest = load(folder, variant)
    package = destination / (MODELS[variant] + ".mlpackage")
    if package.exists() or package.is_symlink():
        raise FileExistsError(package)
    print(f"Converting {spec['release']} {precision}, {len(tensors)} tensors", flush=True)
    # Limit propagation of half-precision error through time. Actor temporal
    # attention, FFNs, readouts, softmax and all state arithmetic stay FP32.
    def mixed_projection(op):
        return op.op_type == "linear" and (
            op.name.startswith("outcome_blocks_") or "_spatial_" in op.name)

    policy = (ct.transform.FP16ComputePrecision(op_selector=mixed_projection)
              if precision == "mixed" else ct.precision.FLOAT32)
    model = ct.convert(build_program(spec, tensors), source="milinternal", convert_to="mlprogram",
                       minimum_deployment_target=TARGET, compute_precision=policy,
                       skip_model_load=True)
    model.author = "Miai Mahjong by nanomena — https://riichi.miai.moe/"
    model.license = "Miai Model License 1.0"
    model.version = "2613"
    model.short_description = f"Modified for Core ML ({precision}, explicit temporal cache). No distillation."
    model.user_defined_metadata.update({"miai.variant": variant, "miai.precision": precision, "miai.sha256": digest,
                                        "miai.encoding": spec["encoding"], "miai.contract": "1"})
    model.input_description["cells"] = "One Mikiri projected observation. -1 means absent."
    model.input_description["legal"] = "Binary legal-action mask, at least one legal action."
    model.input_description["history"] = "Prior K/V slots. After a successful step write delta to position % 127."
    model.input_description["position"] = "Frame number from the start of the hand, beginning at zero."
    model.save(str(package))
    print(f"Saved {package.name}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("weights", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--variant", choices=MODELS)
    parser.add_argument("--precision", choices=["fp32", "mixed"], default="fp32")
    args = parser.parse_args()
    if args.destination.exists() or args.destination.is_symlink():
        parser.error("destination must be a new directory")
    args.destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.destination.parent) as scratch:
        staging = Path(scratch) / "models"
        staging.mkdir()
        for key in ([args.variant] if args.variant else MODELS):
            convert(args.weights, staging, key, args.precision)
        if args.destination.exists() or args.destination.is_symlink():
            raise FileExistsError(args.destination)
        staging.rename(args.destination)
