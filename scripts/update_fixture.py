#!/usr/bin/env python3
"""Create a temporary, unsigned, test-only version bump. Do not distribute."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from coremltools.proto import Model_pb2

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("archives", type=Path)
parser.add_argument("output", type=Path)
args = parser.parse_args()
items = json.loads((args.archives/"catalog.json").read_text())["models"]
item = next(x for x in items if x["modelID"] == "3p" and x["precision"] == "fp32")
path = args.archives/item["filename"]
if hashlib.sha256(path.read_bytes()).hexdigest() != item["sha256"]:
    raise ValueError("Bad archive")
if args.output.exists() or args.output.is_symlink():
    raise FileExistsError(args.output)
with TemporaryDirectory() as td:
    root = Path(td)
    subprocess.run(["/usr/bin/aa", "extract", "-i", path, "-d", root], check=True)
    spec = root/"Model.mlpackage/Data/com.apple.CoreML/model.mlmodel"
    model = Model_pb2.Model.FromString(spec.read_bytes())
    model.description.metadata.versionString = "2614"
    spec.write_bytes(model.SerializeToString(deterministic=True))
    subprocess.run(["/usr/bin/aa", "archive", "-d", root, "-a", "lzfse", "-t", "1",
                    "-exclude-field", "all", "-include-field", "typ,pat,dat,siz", "-o", args.output], check=True)
