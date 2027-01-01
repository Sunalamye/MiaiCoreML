#!/usr/bin/env python3
"""Reject incomplete evidence, then export reviewable JSON Lines without machine paths or raw logs."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

from engine import ROOT, Mutation, classify_python, classify_xctest, digest, reviewed_equivalence
from evidence import check_ran, classify_host, provenance

sys.path.insert(0, str(ROOT/"scripts"))
from mutations import SUITES


def require(valid, reason):
    if not valid:
        raise ValueError(reason)


def read(path):
    return json.loads(path.read_bytes())


def evidence(group, path, expected):
    run = read(path.with_suffix(".json"))
    raw = path.with_suffix(".log").read_bytes()
    require(run["status"] == expected and run["logSHA256"] == digest(raw), f"Bad result or log {path.name}")
    text = raw.decode(errors="replace")
    observed = {"code": run["code"]}
    classifier = {"naki": classify_host, "swift": classify_xctest}.get(group, classify_python)
    require(classifier(observed, text) == expected, "Unconfirmed assertion or baseline: "+path.name)
    require(all(run.get(k) == v for k, v in observed.items()), "Inconsistent result: "+path.name)
    return run


def verify(group, folder, root, planned, mutations, rows):
    manifest = read(folder/"manifest.json")
    summary = read(folder/"summary.json")
    items = manifest["items"]
    require(manifest["full"] and len(items) == manifest["planned"] == summary["total"] > 0, "Partial run")
    detected = equivalent = 0
    require(manifest["source"] == provenance(root, release=True), "Changed code commit")
    for key in ("items", "files", "source", "planned"):
        require(manifest[key] == planned[key], f"Stale {group} plan: {key}")
    files = {file: (root/file).read_bytes() for file in manifest["files"]}
    require({k: digest(value) for k, value in files.items()} == manifest["files"], "Changed file")
    require({f.stem for f in (folder/"runs").glob("*.json")} == {item["id"] for item in items},
            "Extra or missing results")
    baselines = {}
    for w in range(manifest["workers"]):
        before = evidence(group, folder/f"before-{w}", "survived")
        after = evidence(group, folder/f"after-{w}", "survived")
        for key in ("cases", "startedCases", "started"):
            require(before.get(key) == after.get(key), "Different tests before and after mutations")
        baselines[w] = before
        rows.append(dict(suite=group, worker=w, baseline="passed", before=before, after=after))
    for i, entry in enumerate(items):
        m = Mutation(**entry)
        changed = digest(m.apply(files[m.file].decode()).encode())
        require((m.file, changed) not in mutations, "Duplicate mutant "+m.id)
        mutations.add((m.file, changed))
        expected = read(folder/"runs"/(m.id+".json"))["status"]
        require(expected in ("detected", "survived"), "Invalid status "+m.id)
        run = evidence(group, folder/"runs"/m.id, expected)
        require(run["mutantSHA256"] == changed and run["test"] == m.test and run["id"] == m.id,
                "Wrong mutant "+m.id)
        require(run["worker"] == i % manifest["workers"], "Wrong worker")
        check_ran(baselines[run["worker"]], m, run)
        require(run["status"] == expected, "Expected case did not run for "+m.id)
        if expected == "survived":
            reason = reviewed_equivalence(m, manifest["files"][m.file], changed)
            require(reason and run.get("equivalence") == reason, "Unresolved survivor "+m.id)
            equivalent += 1
        else:
            require("equivalence" not in run, "Contradictory evidence "+m.id)
            detected += 1
        if "assertion" in run:
            run["assertion"] = re.sub(r"/(?:private/|Users/|var/|tmp/)[^\s]*", "<temp>", run["assertion"])
        rows.append(dict(suite=group, **entry, **{k: v for k, v in run.items() if k not in entry}))
    require(summary.get("equivalent") == equivalent and summary["counts"] ==
            {k: v for k, v in (("detected", detected), ("survived", equivalent)) if v}, "Unresolved mutations")
    print(group, detected, "confirmed assertions,", equivalent, "reviewed equivalents")
    return dict(name=group, count=len(items), detected=detected, equivalent=equivalent, areas=dict(Counter(m["area"] for m in items)),
                inputs=manifest["files"], source=manifest["source"], workers=manifest["workers"],
                elapsedSeconds=summary["elapsed"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--app", type=Path)
    args = parser.parse_args()
    location = args.directory.resolve(strict=True)
    require(not location.is_relative_to(ROOT), "Keep raw logs outside the SDK")
    app = args.app.resolve(strict=True) if args.app else None
    require(not app or not location.is_relative_to(app), "Keep raw logs outside the host")
    with TemporaryDirectory() as tmp:
        plan = Path(tmp)/"plan"
        subprocess.run([sys.executable, ROOT/"scripts/mutations.py", plan, "--plan-only",
                        *(["--app", app] if app else [])], check=True)
        rows, mutations = [], set()
        summaries = []
        for name in [*SUITES, *(["naki"] if app else [])]:
            summaries.append(verify(name, location/name, app if name == "naki" else ROOT,
                                    read(plan/name/"manifest.json"), mutations, rows))
    equivalent = sum(s["equivalent"] for s in summaries)
    head = dict(format=2, total=len(mutations), detected=len(mutations) - equivalent,
                equivalent=equivalent, survivors=equivalent, unresolved=0, exclusions=0, suites=summaries)
    report = "".join(json.dumps(row, ensure_ascii=False, separators=(",", ":"), sort_keys=True)+"\n"
                     for row in [head]+rows).encode()
    require(b"/Users/" not in report and b"/private/var/" not in report, "Local paths in report")
    destination = location/("combined.jsonl" if app else "sdk.jsonl")
    if destination.exists():
        require(destination.read_bytes() == report, "Refusing to overwrite a different report")
    else:
        with destination.open("xb") as stream:
            stream.write(report)
    print(destination.name, "SHA-256", digest(report), "total", len(mutations))


if __name__ == "__main__":
    main()
