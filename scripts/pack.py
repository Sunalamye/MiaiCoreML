#!/usr/bin/env python3
"""Produce independently downloadable Apple Archives and an integrity catalog."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
from release_io import staged_directory
import uuid

from coremltools.proto import MIL_pb2, Model_pb2
from checkpoints import MODELS, RELEASE, verify

ROOT = Path(__file__).resolve().parents[1]


def normalize(package):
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
    target = {"FLOAT32": 115}
    if kinds != target or model.description.metadata.versionString != "2613":
        raise ValueError(f"Unexpected 2613 program precision or version: {kinds}")
    # coremltools stamps today's date. Reproduce the original conversion date
    # of the pinned 2613 release before verifying the entire normalized package.
    model.description.metadata.userDefined["com.github.apple.coremltools.conversion_date"] = "2026-12-30"
    spec.write_bytes(model.SerializeToString(deterministic=True))
    return model.description.metadata.userDefined


def check_package(origin):
    files = {"Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin"}
    directories = {"Data", "Data/com.apple.CoreML", "Data/com.apple.CoreML/weights"}
    if origin.is_symlink() or not origin.is_dir():
        raise ValueError("Expected a model directory")
    for entry in origin.rglob("*"):
        name = entry.relative_to(origin).as_posix()
        if entry.is_symlink():
            raise ValueError("Model inputs must not include symlinks")
        if name in files and entry.is_file() and entry.stat().st_size > 0:
            files.remove(name)
        elif name in directories and entry.is_dir():
            directories.remove(name)
        else:
            raise ValueError("Unexpected model package entry")
    if files or directories:
        raise ValueError("Incomplete model package")


def program_digest(package):
    # Exact, normalized program tested against the pinned upstream runner.
    digest = hashlib.sha256()
    for path in sorted(p for p in package.rglob("*") if p.is_file()):
        digest.update(path.relative_to(package).as_posix().encode() + b"\x00")
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def pack(source, destination, revision, sign):
    if revision < 1:
        raise ValueError("A positive catalog revision is required")
    verify(ROOT / "licenses/MODEL-LICENSE.txt")
    with staged_directory(destination) as out:
        temp = out.parent
        catalog = []
        precision = "fp32"
        for variant, name in MODELS.items():
            stage = Path(temp) / (name + "-" + precision)
            package = stage / "Model.mlpackage"
            origin = source / (name + ".mlpackage")
            check_package(origin)
            shutil.copytree(origin, package, symlinks=True)
            check_package(package)
            metadata = normalize(package)
            expected = RELEASE["sha256"][f"riichi-{variant}-2613.safetensors"]
            if (metadata["miai.variant"], metadata["miai.precision"],
                metadata["miai.sha256"], metadata["miai.contract"], metadata["miai.encoding"]) != (
                    variant, precision, expected, "1", f"riichi-{variant[0]}p-2612"):
                raise ValueError(f"Model identity mismatch for {variant}")
            if program_digest(package) != RELEASE["normalizedProgramSHA256"][variant]:
                raise ValueError(f"Unverified converted program for {variant}")
            shutil.copyfile(ROOT / "licenses/MODEL-LICENSE.txt", stage / "MODEL-LICENSE.txt")
            detail = "FP32 computation from BF16/F32 weights"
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
            if revision >= 3:
                catalog[-1].update(displayName="Miai " + variant, players=3 if variant == "3p" else 4,
                                   source=dict(name="Miai Mahjong by nanomena", url=RELEASE["url"]))
        document = dict(schema=1, revision=revision, minSDK="0.1.1", models=catalog)
        (out/"catalog.json").write_text(json.dumps(document, indent=2, sort_keys=True) + "\n")
        if sign:
            subprocess.run(["swift", ROOT/"scripts/sign.swift", "sign", out/"catalog.json", out/"v1.sig"],
                           check=True)
        for relative in ("licenses/MODEL-LICENSE.txt", "licenses/NOTICE.txt", "docs/CONVERSION.md"):
            shutil.copyfile(ROOT / relative, out / Path(relative).name)
        sums = "".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n"
                       for p in sorted(out.iterdir()))
        (out/"SHA256SUMS").write_text(sums)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("models", type=Path)
    cli.add_argument("output", type=Path)
    cli.add_argument("--revision", type=int, required=True)
    cli.add_argument("--sign", action="store_true", help="Sign with the maintainer key")
    args = cli.parse_args()
    pack(args.models, args.output, args.revision, args.sign)
