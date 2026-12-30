#!/usr/bin/env python3
"""Seed focused behavioral regressions in a disposable package copy and require XCTest failures."""
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
# Only change the copy. Never edit user files or the release signature checks.
FIXTURES = ("MIAI_DOWNLOADS", "MIAI_UPDATE_FIXTURE")
if any(not os.environ.get(k) or not Path(os.environ[k]).is_absolute() for k in FIXTURES):
    raise SystemExit("Set absolute paths for MIAI_DOWNLOADS and MIAI_UPDATE_FIXTURE")
MUTANTS = [
    ("MiaiCoreML/Preferences", "case .cpuAndGPU: return .cpuAndGPU", "case .cpuAndGPU: return .cpuOnly",
     "CatalogTests.testAllPreferences"),
    ("MiaiCoreML/SignedCatalog", "$0.contract == 1", "$0.contract <= 2",
     "CatalogTests.testSignedButMalformed"),
    ("MiaiCoreML/SignedCatalog", "(1...256).contains(models.count)", "(0...256).contains(models.count)",
     "CatalogTests.testSignedButMalformed"),
    ("MiaiCoreML/Store", "if choice == .automatic {", "if choice == .automatic && options.count == 1 {",
     "InstallationTests.testAutomaticReuses"),
    ("MiaiCoreML/Store", "if installed != item {", "if installed.id != item.id {",
     "UpdateTests.testFailedCancelled"),
    ("MiaiCoreML/Model", "cursor += 1", "cursor += 2", "SessionTests.testProbeReset"),
    ("MiaiCoreML/Model", "legal: [UInt8]) throws -> MiaiPrediction {\n        try evaluate(cells, legal, commit: false)",
     "legal: [UInt8]) throws -> MiaiPrediction {\n        try evaluate(cells, legal, commit: true)",
     "SessionTests.testProbeReset"),
    ("MiaiCoreML/Model", "configuration = .cpuOnly\n            model = replacement",
     "configuration = .all\n            model = replacement", "SessionTests.testLoadAndInference"),
    ("MiaiReplay/Recording", 'kind = "kita"', 'kind = "nukidora"',
     "ReplayTests.testNormalizeNorth"),
    ("MiaiReplay/Recording", 'if kind == "tsumo" && actor != viewer',
     'if kind == "tsumo" && actor == viewer', "ReplayTests.testNormalizeNorth"),
    ("MiaiReplay/Recording", "guard let viewer, finished else", "guard let viewer, finished || hands >= 0 else",
     "ReplayTests.testRejectBroken"),
    ("MiaiDownloads/DownloadState", "guard task == nil, target == item else", "guard task == nil else",
     "SettingsTests.testSignedCache"),
]


def run(folder, tests, expect_failure):
    proc = subprocess.run(["swift", "test", "-j", "4", "--filter", tests], cwd=folder,
                          capture_output=True, timeout=200, text=True)
    output = proc.stdout + "\n" + proc.stderr
    valid = ("Test Case " in output and "Build complete!" in output and
             (" failed (" in output and proc.returncode != 0 and "error: -[" in output
              if expect_failure else proc.returncode == 0 and "skipped" not in output.lower()))
    if not valid:
        raise RuntimeError(f"Unverified mutation result for {tests}:\n{output[-1400:]}")


with TemporaryDirectory() as d:
    root = Path(d)/"MiaiCoreML"
    root.mkdir()
    for folder in ("Sources", "Tests"):
        shutil.copytree(ROOT/folder, root/folder)
    shutil.copyfile(ROOT/"Package.swift", root/"Package.swift")
    selected = "|".join(sorted({test for _, _, _, test in MUTANTS}))
    run(root, selected, False)
    for index, (name, before, after, test) in enumerate(MUTANTS, 1):
        file = root/"Sources"/(name + ".swift")
        pristine = file.read_text()
        if pristine.count(before) != 1:
            raise RuntimeError("Mutation no longer applies: " + name + " " + before[:40])
        file.write_text(pristine.replace(before, after))
        try:
            run(root, test, True)
        finally:
            file.write_text(pristine)
        print("detected", index, name, test, flush=True)
    run(root, selected, False)
    print(len(MUTANTS), "of", len(MUTANTS), "detected; clean baseline passed before and after")
