#!/usr/bin/env python3
"""Produce independently downloadable Apple Archives and an integrity catalog."""
import argparse
from collections import Counter
import hashlib
import json
from itertools import product
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import uuid

from coremltools.proto import MIL_pb2, Model_pb2
from checkpoints import MODELS, RELEASE, verify

ROOT = Path(__file__).resolve().parents[1]


def normalize(package, precision):
    # coremltools uses random identifiers. Preserve both references and UUID syntax.
    path = package / "Manifest.json"
    data = json.loads(path.read_text())
    ids = {old: str(uuid.uuid5(uuid.NAMESPACE_URL, package.name + "/" + item["path"])).upper()
           for old, item in data["itemInfoEntries"].items()}
    data["rootModelIdentifier"] = ids[data["rootModelIdentifier"]]
    data["itemInfoEntries"] = {ids[k]: v for k, v in data["itemInfoEntries"].items()}
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    spec = package / "Data/com.apple.CoreML/model.mlmodel"
    model = Model_pb2.Model()
    model.ParseFromString(spec.read_bytes())
    function = model.mlProgram.functions["main"]
    block = next(iter(function.block_specializations.values()))
    kinds = Counter(MIL_pb2.DataType.Name(op.outputs[0].type.tensorType.dataType)
                    for op in block.operations if op.type == "linear")
    target = {"FLOAT32": 115} if precision == "fp32" else {"FLOAT16": 60, "FLOAT32": 55}
    if kinds != target or model.description.metadata.versionString != "2613":
        raise ValueError(f"Unexpected 2613 program precision or version: {kinds}")
    spec.write_bytes(model.SerializeToString(deterministic=True))
    return model.description.metadata.userDefined


def pack(source, destination, revision, sign):
    if revision < 1:
        raise ValueError("A positive catalog revision is required")
    verify(ROOT / "licenses/MODEL-LICENSE.txt")
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=destination.parent) as temp:
        out = Path(temp) / "distribution"
        out.mkdir()
        catalog = []
        for (variant, name), precision in product(MODELS.items(), ("fp32", "mixed")):
            stage = Path(temp) / (name + "-" + precision)
            package = stage / "Model.mlpackage"
            origin = source / precision / (name + ".mlpackage")
            if origin.is_symlink() or any(p.is_symlink() for p in origin.rglob("*")):
                raise ValueError("Model inputs must not include symlinks")
            shutil.copytree(origin, package)
            metadata = normalize(package, precision)
            expected = RELEASE["sha256"][f"riichi-{variant}-2613.safetensors"]
            if (metadata["miai.variant"], metadata["miai.precision"],
                metadata["miai.sha256"], metadata["miai.contract"]) != (
                    variant, precision, expected, "1"):
                raise ValueError(f"Model identity mismatch for {variant}")
            shutil.copyfile(ROOT / "licenses/MODEL-LICENSE.txt", stage / "MODEL-LICENSE.txt")
            detail = ("FP32 computation from BF16/F32 weights" if precision == "fp32" else
                      "mixed FP16/FP32 computation with selected dense projections in FP16")
            (stage / "NOTICE.txt").write_text(
                "Miai Mahjong by nanomena\nhttps://riichi.miai.moe/\n"
                f"Modified derivative of Miai {variant}, {RELEASE['url']}.\n"
                "Miai Model License 1.0. Converted to a Core ML program with explicit "
                f"history, {detail}, and separate decision and outcome "
                "outputs. No training or distillation. Not endorsed by the original authors.\n")
            archive = out / f"Miai-{variant}-2613-{precision}.aar"
            subprocess.run(["/usr/bin/aa", "archive", "-a", "lzfse", "-t", "1",
                            "-exclude-field", "all", "-include-field", "typ,pat,dat,siz",
                            "-d", stage, "-o", archive], check=True)
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            archive = archive.rename(out / f"Miai-{variant}-2613-{precision}-{digest[:12]}.aar")
            catalog.append(dict(modelID=variant, variant=variant, contract=1, precision=precision,
                                version="2613", filename=archive.name,
                                byteCount=archive.stat().st_size, sha256=digest,
                                checkpointSHA256=expected))
            print(archive.name, archive.stat().st_size, flush=True)
        document = dict(schema=1, revision=revision, minSDK="0.1.0", models=catalog)
        (out/"catalog.json").write_text(json.dumps(document, indent=2, sort_keys=True) + "\n")
        if sign:
            subprocess.run(["swift", ROOT/"scripts/sign.swift", "sign", out/"catalog.json", out/"v1.sig"],
                           check=True)
        for relative in ("licenses/MODEL-LICENSE.txt", "licenses/NOTICE.txt", "docs/CONVERSION.md"):
            shutil.copyfile(ROOT / relative, out / Path(relative).name)
        sums = "".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n"
                       for p in sorted(out.iterdir()))
        (out/"SHA256SUMS").write_text(sums)
        if destination.exists() or destination.is_symlink():
            raise FileExistsError(destination)
        out.rename(destination)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("models", type=Path)
    cli.add_argument("output", type=Path)
    cli.add_argument("--revision", type=int, required=True)
    cli.add_argument("--sign", action="store_true", help="Sign with the maintainer key")
    args = cli.parse_args()
    pack(args.models, args.output, args.revision, args.sign)
