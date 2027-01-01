#!/usr/bin/env python3
"""Verify a public GitHub release in a fresh store without credentials or global network changes."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from urllib.parse import urlparse
from release_io import valid_source_url

if not __debug__:
    raise SystemExit("Run without -O")
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("executable", type=Path)
parser.add_argument("assets", type=Path)
parser.add_argument("fixtures", type=Path, help="Directory of Naki regression recordings")
args = parser.parse_args()
catalog = json.loads((args.assets/"catalog.json").read_bytes())
assert catalog["revision"] >= 2 and catalog["schema"] == 1 and catalog["minSDK"] == "0.1.1"
assert [m["modelID"] for m in catalog["models"]] == ["3p", "4p", "4p-H"]
assert all(m["precision"] == "fp32" for m in catalog["models"])
if catalog["revision"] >= 3:
    for item in catalog["models"]:
        assert item["displayName"] and item["source"]["name"]
        assert valid_source_url(item["source"]["url"])
        assert item["players"] == (3 if item["variant"] == "3p" else 4)
repo = "https://github.com/Sunalamye/MiaiCoreML/releases/download/"
sandbox = ["/usr/bin/sandbox-exec", "-p", '(version 1) (allow default) (deny network-outbound (remote ip "*:*"))']


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check(store):
    env = dict(os.environ, MIAI_MODELS_DIR=str(store))
    env.pop("MIAI_TEST_ENDPOINT", None)

    def command(*argv, offline=False, expect=0):
        prefix = sandbox if offline else []
        run = subprocess.run([*prefix, args.executable, *argv], text=True, env=env,
                             capture_output=True, timeout=210)
        assert run.returncode == expect, (argv[0], run.returncode, run.stderr[-200:])
        return run.stdout, run.stderr

    assert command("list")[0] == "" and not store.exists()
    command("refresh", offline=True, expect=1)
    assert not store.exists()
    out, _ = command("refresh")
    assert "revision " + str(catalog["revision"]) in out
    cache = store/"catalog-v1.cache"
    saved = sha(cache)
    envelope = json.loads(cache.read_bytes())
    assert base64.b64decode(envelope["payload"]) == (args.assets/"catalog.json").read_bytes()
    assert envelope["signature"] == (args.assets/"v1.sig").read_text().strip()
    assert not list(store.rglob("*.mlmodelc"))
    assert command("list")[0].count("notInstalled") == len(catalog["models"])
    print("offline first launch, signed public metadata only", flush=True)

    for index, item in enumerate(catalog["models"]):
        url = repo + "models-" + item["version"] + "/" + item["filename"]
        # HEAD separately observes the redirect chain. Keep signed URLs out of logs.
        result = subprocess.check_output([
            "curl", "-q", "-fsSIL", "--proto", "=https", "--proto-redir", "=https",
            "--max-time", "60", "-o", "/dev/null", "-w", "%{response_code} %{num_redirects} %{url_effective}",
            url], text=True)
        code, count, target = result.split()
        host = urlparse(target).hostname
        assert code == "200" and int(count) >= 1 and host in (
            "release-assets.githubusercontent.com", "objects.githubusercontent.com")
        selection = ["install", item["modelID"]]
        _, phases = command(*selection)
        assert all(p in phases for p in ("downloading", "verifying", "compiling", "validating", "installed"))
        key = item["modelID"] + "-" + item["precision"]
        path = store/key/"active"
        assert json.loads((path/"receipt.json").read_bytes())["download"] == item
        assert (path/"Network.mlmodelc").is_dir()
        assert sha(path/"MODEL-LICENSE.txt") == sha(args.assets/"MODEL-LICENSE.txt")
        assert "Miai Mahjong by nanomena" in (path/"NOTICE.txt").read_text()
        assert len(list(store.rglob("*.mlmodelc"))) == index + 1
        _, offline_status = command(*selection, offline=True)
        assert "installed" in offline_status and "downloading" not in offline_status
        print(key, item["byteCount"], "bytes", host, "verified, compiled, predicted, reused offline", flush=True)
    command("refresh", offline=True, expect=1)
    assert sha(cache) == saved
    for variant in ("3p", "4p", "4p-H"):
        fixture = "replay-sanma-20261009-164439.mjai.jsonl" if variant == "3p" else "replay-20260803-020304.mjai.jsonl"
        review, _ = command("review", variant, args.fixtures/fixture, "--hardware", "cpuOnly", offline=True)
        result = json.loads(review)
        assert result["frames"] == (852 if variant == "3p" else 224)
        assert len(result["decisions"]) == (156 if variant == "3p" else 32)
        print(variant, result["frames"], "offline frames", len(result["decisions"]), "decisions")
    assert not list(store.rglob(".miai-job-*"))
    print("offline refresh retained cache, offline reviews passed, no pending transactions")


with TemporaryDirectory() as tmp:
    check(Path(tmp)/"store")
