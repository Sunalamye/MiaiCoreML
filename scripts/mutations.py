#!/usr/bin/env python3
"""Run the MiaiCoreML mutation suites and optionally the Naki host integration suite."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
SUITES = {"projection": 3, "conversion": 2, "artifact": 2, "http": 2, "swift": 3}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New evidence directory outside the repositories")
    parser.add_argument("--app", type=Path, help="Also run integration mutations in this Naki checkout")
    parser.add_argument("--release", action="store_true", help="Fail if audited source inputs are dirty")
    parser.add_argument("--plan-only", action="store_true")
    args = parser.parse_args()
    if not __debug__ or (args.release and args.plan_only):
        parser.error("Use an unoptimized Python interpreter and a complete run for release")
    app = args.app.resolve() if args.app else None
    output = args.output.resolve()
    if output.is_relative_to(ROOT) or app and output.is_relative_to(app):
        parser.error("Keep evidence outside both source trees")
    commands = [(name, ROOT/"scripts/quality"/(name+"_matrix.py"), workers) for name, workers in SUITES.items()]
    if app:
        commands.append(("naki", app/"scripts/miai_mutations.py", 1))
    if not args.plan_only:
        required = ["MIAI_DOWNLOADS", "MIAI_NATIVE", "MIAI_NATIVE_LIB", "MIAI_WEIGHTS", "MIAI_PROGRAMS",
                    "MIAI_UPDATE_FIXTURE", "MIAI_FIXTURES", "MIAI_SEED", "MIAI_REFERENCES"]
        if app:
            required.append("NAKI_QA_PACKAGES")
        for key in required:
            path = Path(os.environ.get(key, ""))
            if not path.is_absolute() or not path.exists():
                parser.error("Set a valid absolute path for " + key)
    if not all(path.is_file() for _, path, _ in commands):
        parser.error("Incomplete suite, check --app and the source checkout")
    output.mkdir(parents=True, exist_ok=False)
    extra = ["--plan-only"] if args.plan_only else ["--release"] if args.release else []
    env = dict(os.environ, MIAI_SDK_ROOT=str(ROOT), PYTHONDONTWRITEBYTECODE="1")
    failed = []
    for name, script, workers in commands:
        print("Suite", name, flush=True)
        code = subprocess.run([sys.executable, script, output/name, "--workers", str(workers), *extra],
                              env=env, cwd=ROOT).returncode
        if code < 0:
            raise SystemExit(128 - code)
        if code:
            failed.append(name)
    if failed:
        raise SystemExit("Unresolved suites: " + ", ".join(failed))
    if args.release:
        subprocess.run([sys.executable, ROOT/"scripts/quality/results.py", output,
                        *(["--app", app] if app else [])], env=env, cwd=ROOT, check=True)


if __name__ == "__main__":
    main()
