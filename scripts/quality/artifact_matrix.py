#!/usr/bin/env python3
"""Functional mutation tests for staged generation, conversion inputs, signing and archives."""
import json
from pathlib import Path
import shutil
import sys
from engine import ROOT, arguments, classify_python, edit, execute, process

CASES = Path(__file__).with_name("artifact_cases.py")


def group(file, test, cases):
    for name, before, after in cases:
        yield edit("scripts/"+file, test, test+"-"+name, before, after, test)


def plan():
    yield from group("pack.py", "metadata", [
        ("version", "revision >= 3", "revision > 3"),
        ("display", 'displayName="Miai " + variant', 'displayName=variant'),
        ("players", 'players=3 if variant == "3p" else 4', 'players=4'),
        ("credit", 'name="Miai Mahjong by nanomena"', 'name="uncredited"'),
        ("origin", 'url=RELEASE["url"]', 'url="https://github.com/"'),
    ])
    yield from group("release_io.py", "staging", [
        ("dirty", "destination.exists() or ", ""),
        ("symlink", " or destination.is_symlink()", ""),
        ("race", "0x00000004", "0x00000000"),
        ("exit", "128 + number", "number"),
        ("restore", "signal.signal(number, handler)", "pass"),
        ("publish", "            yield output\n            publish(output, destination)",
         "            try:\n                yield output\n            finally:\n                publish(output, destination)"),
    ])
    yield from group("checkpoints.py", "fetching", [
        ("redirect", '"--proto-redir", "=https"', '"--proto-redir", "=http"'),
        ("protocol", '"--proto", "=https"', '"--proto", "=http"'),
        ("url", "/releases/download/v2613/", "/releases/download/latest/"),
        ("verify", "verify(stage/name)", "pass"),
        ("result", "url], check=True", "url], check=False"),
        ("complete", 'for name in RELEASE["sha256"]:', 'for name in list(RELEASE["sha256"])[1:]:'),
    ])
    yield from group("checkpoints.py", "weights", [
        ("filename", 'path.name not in RELEASE["sha256"]', "False"),
        ("symlink", " | os.O_NOFOLLOW", ""),
        ("digest", 'if digest != RELEASE["sha256"][path.name]:', 'if False:'),
        ("header", "if not 0 < length <= len(raw) - 8:", "if False:"),
        ("release", 'manifest["release"] != f"Miai-{variant}-2613" or ', ""),
        ("schema", ' or manifest["schema"] != "mikiri_v1"', ""),
        ("offset", "0 <= lo < hi", "-1 <= lo < hi"),
        ("bounds", "hi <= len(raw) - 8 - length", "hi <= len(raw) - 7 - length"),
        ("shape", "d <= 0", "d == 0"),
        ("type", 'elif entry["dtype"] == "F32":', 'elif True:'),
        ("widen", "<< 16", "<< 15"),
        ("endian", 'np.frombuffer(data, "<f4")', 'np.frombuffer(data, ">f4")'),
        ("coverage", "if lo != end:", "if False:"),
        ("trailing", " or end != len(raw) - 8 - length", ""),
    ])
    yield from group("projector.py", "projector", [
        ("session", "(309,859)", "(310,859)"),
        ("projection", '"riichi/table_state.hpp", "riichi/projection.cpp"', '"riichi/table_state.hpp"'),
        ("namespace", '"miai_projection::"', '"other::"'),
        ("bot", 'map(str, row)', 'map(str, reversed(row))'),
        ("attribution", "Derived from Mikiri", "Derived"),
    ])
    yield from group("sign.swift", "signing", [
        ("exclusive", "O_CREAT | O_EXCL", "O_CREAT | O_TRUNC"),
        ("directory", "0o700", "0o755"),
        ("links", "directory || info.st_nlink == 1", "true"),
        ("symlink", "lstat(url.path, &info)", "fstatat(AT_FDCWD, url.path, &info, 0)"),
        ("modes", "info.st_mode & 0o077 == 0", "true"),
        ("command", 'args[0] == "sign"', "true"),
        ("schema", 'object["schema"] as? Int == 1', "true"),
        ("revision", "revision > 0", "revision >= 0"),
        ("models", "!models.isEmpty", "true"),
        ("overwrite", ".withoutOverwriting", ".atomic"),
    ])
    yield from group("release_io.py", "attribution", [
        ("host", '("github.com", "riichi.miai.moe")', '("github.com",)'),
        ("port", "urlsplit(value).netloc", "urlsplit(value).hostname"),
        ("bytes", 'len(value.encode()) > 512', 'len(value.encode()) >= 512'),
        ("scheme", 'not value.startswith("https://")', 'False'),
        ("fragment", '("?", "#", "\\t", "\\n", "\\r")', '("?", "\\t", "\\n", "\\r")'),
    ])
    yield from group("pack.py", "conversion_date", [
        ("reference-date", '"2026-12-30"', '"2031-05-19"'),
    ])
    yield from group("pack.py", "bad_package", [
        ("revision", "revision < 1", "revision < 0"),
        ("linked-dir", "origin.is_symlink() or ", ""),
        ("linked-file", "if entry.is_symlink():", "if False:"),
        ("empty", "entry.stat().st_size > 0", "entry.stat().st_size >= 0"),
        ("extra", 'raise ValueError("Unexpected model package entry")', "continue"),
        ("missing", "if files or directories:", "if directories:"),
        ("precision", "kinds != target or ", ""),
        ("version", ' or model.description.metadata.versionString != "2613"', ""),
        ("variant", 'metadata["miai.variant"]', "variant"),
        ("type", 'metadata["miai.precision"]', "precision"),
        ("digest", 'metadata["miai.sha256"]', "expected"),
        ("contract", 'metadata["miai.contract"]', '"1"'),
        ("encoding", 'metadata["miai.encoding"]', 'f"riichi-{variant[0]}p-2612"'),
        ("athash", 'program_digest(package) != RELEASE["normalizedProgramSHA256"][variant]', 'False')
    ])
    yield from group("pack.py", "distribution", [
        ("models", "in MODELS.items():", "in list(MODELS.items())[:-1]:"),
        ("attribution", r"Miai Mahjong by nanomena\n", r"Miai Mahjong\n"),
        ("notice", "Modified derivative", "Original"),
        ("license", 'stage / "MODEL-LICENSE.txt"', 'stage / "wrong.txt"'),
        ("name", "digest[:12]", "digest[:10]"),
        ("identity", "modelID=variant", "modelID=name"),
        ("release", 'version="2613"', 'version="2614"'),
        ("contract", "contract=1", "contract=2"),
        ("length", "byteCount=archive.stat().st_size", "byteCount=archive.stat().st_size - 1"),
        ("archive", "sha256=digest", "sha256=expected"),
        ("checkpoint", "checkpointSHA256=expected", "checkpointSHA256=digest"),
        ("schema", "dict(schema=1", "dict(schema=2"),
        ("revision", "revision=revision", "revision=revision+1"),
        ("sdk", 'minSDK="0.1.1"', 'minSDK="0.1.0"'),
        ("signer", "if sign:", "if not sign:"),
        ("sums", "for p in sorted(out.iterdir())", "for p in sorted(out.iterdir())[1:]"),
        ("docs", ', "docs/CONVERSION.md"', ""),
    ])


def prepare(folder):
    for d in ("scripts", "docs", "licenses", "Sources/CMiaiProjection/vendor"):
        shutil.copytree(ROOT/d, folder/d)


def check(folder, setup, log, mutation=None, tests=None):
    selected = tests if tests else [mutation.test]
    run, text = process([sys.executable, CASES, *selected], folder, log, timeout=180)
    run["status"] = classify_python(run, text)
    run["cases"] = [line for line in text.splitlines() if line.startswith("CHECK_PASSED")]
    if run["status"] == "survived" and len(run["cases"]) != len(selected):
        run["status"] = "not-run"
    return run


def baseline(folder, setup, output, probes):
    result = check(folder, setup, output.with_suffix(".log"), tests=sorted({m.test for m in probes}))
    output.with_suffix(".json").write_text(json.dumps(result, indent=2))
    if result["status"] != "survived":
        raise RuntimeError(f"Artifact baseline failed: {result}")


if __name__ == "__main__":
    args = arguments(__doc__).parse_args()
    execute(args, list(plan()), prepare, check, baseline)
