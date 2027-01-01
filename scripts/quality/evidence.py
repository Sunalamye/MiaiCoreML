"""Identify immutable code inputs + verify that the selected check really ran."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

SDK = Path(__file__).resolve().parents[2]


def _git(root, *command):
    return subprocess.check_output(["git", *command], cwd=root)


def identity(root, release=False):
    # The generated reports and published catalog must not change this digest.
    # Hash package code + tests + fixtures + build/QA tools + distribution notices.
    paths = (["Package.swift", "Sources", "Tests", "scripts", "Benchmarks", "licenses", "docs/CONVERSION.md"]
             if root == SDK else
             ["command", "Naki", "Naki-M", "Naki.xcodeproj", "NakiTests", "NakiUITests",
              "Naki-MUITests", "scripts", ".claude/skills/release-manager", ".claude/skills/release-notes"])
    names = _git(root, "ls-files", "-co", "--exclude-standard", "-z", "--", *paths)
    files = {}
    for name in sorted(set(os.fsdecode(s) for s in names.split(b"\0") if s)):
        file = root/name
        if file.is_symlink() or not file.is_file():
            raise ValueError("Invalid source " + name)
        files[name] = hashlib.sha256(file.read_bytes()).hexdigest()
    if not files:
        raise RuntimeError("Missing source inventory")
    dirty = bool(_git(root, "status", "--porcelain=v1", "--untracked-files=all", "--", *paths))
    if release and dirty:
        raise RuntimeError(f"Release tests require a clean source commit in {root.name}")
    return {"commit": _git(root, "rev-parse", "HEAD").decode().strip(), "dirty": dirty,
            "fileCount": len(files), "sha256": inventory_hash(files)}


def inventory_hash(files):
    return hashlib.sha256(json.dumps(files, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def provenance(root, release=False):
    result = {"sdk": identity(SDK, release)}
    if root != SDK:
        result["app"] = identity(root, release)
    return result


def check_ran(baseline, probe, run):
    """A green test, compile error, unselected case or timeout never counts as a kill."""
    if run["status"] not in {"detected", "survived"}:
        return
    if baseline["status"] != "survived" or baseline["code"] != 0:
        raise RuntimeError("Missing normal baseline")
    if "startedCases" in baseline:
        # Python checks stop at the first assertion. Each edit has exactly one
        # assigned probe. The projector checks all reference traces in one case.
        expected = "projector" if isinstance(baseline["cases"], str) else probe.test
        if expected not in baseline["startedCases"] or run.get("startedCases") != [expected]:
            run["status"] = "not-run"
    else:
        available = set(baseline["cases"])
        if all(case.startswith("test") for case in available):
            expected = {"test"+name for name in probe.test.split("|")}
        else:
            # swift test -filter Target.Class/testMethod prints "Target.Class testMethod".
            parts = [{case for case in available if re.search(part, case.replace(" ", "/"))}
                     for part in probe.test.split("|")]
            expected = set.union(*parts) if all(parts) else set()
        seen = set(run.get("cases", []))
        if not expected or not expected.issubset(available) or seen != expected:
            run["status"] = "not-run"
        if run["status"] == "detected" and not set(run.get("failedCases", [])) & expected:
            run["status"] = "not-run"


def host_case(suite, name):
    """Match a test selector, preserving the original short form for MiaiIntegrationTests."""
    if suite == "MiaiIntegrationTests":
        return name
    if not name.startswith("test"):
        raise ValueError("Invalid host test name")
    return "test"+suite+"/"+name[4:]


def classify_host(run, text):
    return classify_suite(run, text, host=True)


def classify_suite(run, text, *, host):
    """Require a complete, unique case inventory and at least one named XCTest assertion."""
    if run["code"] == 124:
        return "timeout"
    if run["code"] < 0 or re.search(r"Fatal error:|crashed|unexpected signal|exited with signal|signal \d+ received", text, re.I):
        return "crash"
    if re.search(r"QA_TIMEOUT\b|error: -\[.*(?:asynchronous wait failed|timed out waiting|time limit exceeded)", text, re.I):
        return "timeout"
    if "BUILD FAILED" in text or (not host and "Build complete!" not in text):
        return "build-failed"

    def name(module, suite, method):
        if host and module == "NakiTests":
            return host_case(suite, method)
        return module + "." + suite + " " + method

    token = r"-\[(\w+)\.(\w+) (test\w+)\]"
    def cases(phase):
        return sorted(name(*m) for m in re.findall(r"Test Case '" + token + "' " + phase, text))
    started, passed, failed = map(cases, ("started", "passed", "failed"))
    run["started"] = len(started)
    run["cases"] = started
    if not started and "error:" in text:
        return "build-failed"
    if (not started or len(started) != len(set(started)) or sorted(passed + failed) != started
            or cases("skipped") or (host and any(not x.startswith("test") for x in started))):
        return "not-run"
    if host:
        passed_end, failed_end = "** TEST SUCCEEDED **" in text, "** TEST FAILED **" in text
    else:
        passed_end = bool(re.search(r"Test Suite '.*' passed at ", text))
        failed_end = bool(re.search(r"Test Suite '.*' failed at ", text))
    entries = re.findall(r"error: " + token + r" : ([^\r\n]+)", text)
    if run["code"] == 0 and started == passed and passed_end and not failed_end and not entries:
        return "survived"
    errors = {name(*case) for *case, _ in entries}
    assertions = sorted({name(*case) for *case, reason in entries
                         if re.match(r"(?:XCT(?:Assert\w*|Fail|Unwrap)\b|failed(?: - |$))", reason)})
    if (run["code"] == (65 if host else 1) and failed and failed_end and not (host and passed_end)
            and errors == set(failed) and assertions):
        run["failedCases"] = failed
        run["assertionCases"] = assertions
        return "detected"
    return "error"
