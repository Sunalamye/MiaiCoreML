"""Run the two audited MutantKit plans through the pinned, isolated XCTest runners."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess
import sys

SDK = "92e6b943cd1d8c50d568312800cff63565b8ae6c"
APP = "438eed8f3ee805b4efcec1b398384fc063d74aaf"
POINTS = {
    "swift": ("Sources/MiaiCoreML/ModelInfo.swift", 29,
              "93eaf55e2c7080328fcc19437d59bb7d9d2b20e6a4181b01f4d3f0dce32db1db",
              "ModelInfoTests/testSignedNamesSourceAndTable"),
    "naki": ("command/Services/Bot/AutoPlayCountdown.swift", 7,
             "8da40bcf1a8e71be375c8a0b7e527c90363d52060164fda2ce0d408f03f896a7",
             "AutoPlayEngineTests/CountdownPolicyUsesAnimationAgeAndDeadline")
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def clean(root, commit):
    def git(*args):
        return subprocess.check_output(["git", "--no-optional-locks", *args], cwd=root).strip()
    require(git("rev-parse", "HEAD") == commit.encode(), "Expected " + commit)
    require(not git("status", "--porcelain", "-uall"), "Use a clean isolated checkout")


def points(plan, suite, checkout):
    name, n, expected, test = POINTS[suite]
    require(plan["schemaVersion"] == 1 and plan["toolchain"]["toolVersion"] == "1.4.0", "Plan version")
    changes = plan["mutations"]
    require(not plan["skipped"] and len(changes) == n, "Partial plan")
    edits = sorted([m["file"], m["line"], m["utf8Range"]["start"], m["utf8Range"]["end"],
                    m["originalText"], m["replacementText"]] for m in changes)
    require(sha256(json.dumps(edits, separators=(",", ":")).encode()).hexdigest() == expected,
            "Only the reviewed set of exact source changes is allowed")
    original = (checkout/name).read_bytes()
    seen = set()
    for m in changes:
        require(m["file"] == name and m["sourceFileHash"] == "sha256:"+sha256(original).hexdigest(), "Wrong source")
        require(re.fullmatch(r"mut_[a-f0-9]{16}", m["id"]) and m["id"] not in seen, "Invalid mutation ID")
        seen.add(m["id"])
        start, end = m["utf8Range"]["start"], m["utf8Range"]["end"]
        require(original[start:end].decode() == m["originalText"], "Invalid range")
        prefix = original[:start].decode()
        require(prefix.count("\n")+1 == m["line"], "Invalid line")
        column = len(prefix.rsplit("\n", 1)[-1])+1
        yield (m["id"], "mutantkit", name, m["line"], column, m["originalText"], m["replacementText"], test)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=POINTS)
    parser.add_argument("plan", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--sdk", required=True, type=Path)
    parser.add_argument("--app", type=Path)
    parser.add_argument("--boundaries", type=Path, help="The additional SDK boundary test file")
    args = parser.parse_args()
    require(__debug__, "Do not disable assertions")
    sdk = args.sdk.resolve()
    clean(sdk, SDK)
    host = args.suite == "naki"
    require(host == bool(args.app), "Specify --app only for Naki")
    root = args.app.resolve() if host else sdk
    if host:
        clean(root, APP)
    out = args.output.resolve()
    require(not out.exists() and not any(out.is_relative_to(p) for p in (sdk, root)), "Use a fresh external output")
    changes = list(points(json.loads(args.plan.read_bytes()), args.suite, root))
    if args.boundaries:
        require(not host, "Boundary cases only apply to the SDK")
        supplement = args.boundaries.read_bytes()
        digest = sha256(supplement).hexdigest()
        require(digest == "c4a889e6b3f1420b7bbda56854446996388294900dbf09dd8577ba9f2153083a",
                "Unrecognized boundary test source")
        changes = [(*row[:-1], row[-1]+"|SourceBoundaryTests/testSourceBoundaries") for row in changes]
    sys.dont_write_bytecode = True
    if host:
        os.environ["MIAI_SDK_ROOT"] = str(sdk)
        sys.path.insert(0, str(root/"scripts"))
        import miai_mutations as qa
        engine, prepare, check, baseline = qa.engine, qa.prepare, qa.check, qa.baseline
    else:
        sys.path.insert(0, str(sdk/"scripts/quality"))
        import engine
        baseline = engine.swift_baseline

        def prepare(folder):
            setup = engine.swift_copy(folder)
            if args.boundaries:
                with (folder/"Tests/MiaiCoreMLTests/SourceBoundaryTests.swift").open("xb") as f:
                    f.write(supplement)
                (out/"supplement.sha256").write_text(digest+"\n")
            return setup

        def check(folder, setup, log, probe):
            return engine.swift_test(folder, setup, log, probe.test)

    opts = engine.arguments(__doc__).parse_args([str(out), "--workers", "1"])
    try:
        engine.execute(opts, [engine.Mutation(*row) for row in changes], prepare, check, baseline)
    finally:
        clean(sdk, SDK)
        if host:
            clean(root, APP)


if __name__ == "__main__":
    main()
