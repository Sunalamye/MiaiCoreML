"""One physical source edit per isolated test process. Never edits the working tree."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import asdict, dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
from tempfile import TemporaryDirectory
import time

from evidence import check_ran, classify_suite, provenance

ROOT = Path(__file__).resolve().parents[2]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def reviewed_equivalence(probe, original, changed):
    # Classifications are tied to both byte streams and the precise test selection.
    # A different file, edit or selector always requires a new review.
    doc = Path(__file__).with_name("equivalent.json")
    item = json.loads(doc.read_bytes()).get(probe.id)
    if (item and (item["file"], item["source"], item["mutant"], item["test"]) ==
            (probe.file, original, changed, probe.test) and item["reason"].strip()):
        return item["reason"]
    return None


def fingerprint(files):
    return {str(f.relative_to(ROOT)): digest(f.read_bytes()) for f in sorted(files)}


@dataclass(frozen=True)
class Mutation:
    id: str
    area: str
    file: str
    line: int
    column: int
    before: str
    after: str
    test: str

    def apply(self, source):
        pos = sum(len(s) for s in source.splitlines(keepends=True)[:self.line-1]) + self.column-1
        assert source[pos:pos+len(self.before)] == self.before, self
        assert self.before != self.after
        return source[:pos] + self.after + source[pos+len(self.before):]


def edit(path, area, name, before, after, test, occurrence=None):
    text = (ROOT/path).read_text()
    hits = list(re.finditer(re.escape(before), text))
    if occurrence is None:
        assert len(hits) == 1, (path, before, len(hits))
        occurrence = 0
    assert len(hits) > occurrence, (path, before, occurrence)
    start = hits[occurrence].start()
    return Mutation(name, area, path, text.count("\n", 0, start)+1,
                    start-text.rfind("\n", 0, start), before, after, test)


_signal = None


def check_cancelled():
    if _signal:
        raise SystemExit(128 + _signal)


@contextmanager
def interruption_guard():
    """Workers own their process groups and unwind their own private directories."""
    global _signal
    previous = _signal
    _signal = None

    def cancel(number, _):
        global _signal
        _signal = number

    old = {number: signal.signal(number, cancel) for number in (signal.SIGINT, signal.SIGTERM)}
    try:
        yield
        check_cancelled()
    finally:
        stopped = _signal
        for number, handler in old.items():
            signal.signal(number, handler)
        _signal = previous
        if stopped:
            raise SystemExit(128 + stopped)


def process(cmd, folder, output, timeout=150, env=None):
    # Core ML keys large compiled caches by path. Keep each run's disposable
    # cache out of the invoking account, including the subprocesses of SwiftPM.
    with TemporaryDirectory(prefix="miai-run-home-") as home:
        isolated = dict(os.environ if env is None else env, HOME=home, CFFIXED_USER_HOME=home, TMPDIR=home)
        return _process(cmd, folder, output, timeout, isolated)


def _process(cmd, folder, output, timeout, env):
    check_cancelled()
    start = time.monotonic()
    with output.open("xb") as log:
        task = subprocess.Popen(cmd, cwd=folder, env=env, stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True)
        try:
            deadline = start + timeout
            while True:
                check_cancelled()
                left = deadline - time.monotonic()
                if left <= 0:
                    raise subprocess.TimeoutExpired(cmd, timeout)
                try:
                    code = task.wait(timeout=min(0.2, left))
                    break
                except subprocess.TimeoutExpired:
                    pass
        except BaseException as err:
            try:
                os.killpg(task.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            task.wait()
            if not isinstance(err, subprocess.TimeoutExpired):
                raise
            code = 124
    raw = output.read_bytes()
    return dict(code=code, seconds=round(time.monotonic()-start, 3), logSHA256=digest(raw)), raw.decode(errors="replace")


def classify_python(run, text):
    if run["code"] == 124:
        return "timeout"
    if run["code"] < 0:
        return "crash"
    run["startedCases"] = [name or "projector" for name in re.findall(r"^CHECK_STARTED(?: ([^\n]+))?$", text, re.M)]
    if not run["startedCases"]:
        return "not-run"
    if re.search(r"QA_TIMEOUT\b|subprocess.TimeoutExpired|Timed out waiting", text, re.I):
        return "timeout"
    if re.search(r"Fatal Python error|AssertionError:.*[Cc]rash|unexpected signal", text, re.I):
        return "crash"
    started = run["startedCases"]
    if len(started) != len(set(started)):
        return "not-run"
    passed = re.findall(r"^CHECK_PASSED ([^\n]+)$", text, re.M)
    if run["code"] == 0:
        names = ["projector" if re.fullmatch(r"\d+ traces \d+ frames", case) else case.split()[0] for case in passed]
        return "survived" if names == started else "not-run"
    assertions = re.findall(r"^AssertionError: (.+)$", text, re.M)
    if (run["code"] == 1 and len(started) == 1 and not passed and assertions
            and text.rstrip().splitlines()[-1].startswith("AssertionError: ")):
        run["assertion"] = assertions[-1][:200]
        return "detected"
    return "error"


def classify_xctest(run, text):
    return classify_suite(run, text, host=False)


def arguments(description):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("output", type=Path)
    parser.add_argument("--only", default=".*", help="Regular expression matching mutation IDs")
    parser.add_argument("--workers", type=int, default=2, choices=range(1, 7))
    parser.add_argument("--plan-only", action="store_true")
    parser.add_argument("--release", action="store_true", help="Require the complete matrix and a clean code commit")
    return parser


def execute(args, plan, prepare, check, baseline):
    if not __debug__:
        raise RuntimeError("Run without -O")
    if args.release and (args.only != ".*" or args.plan_only):
        raise ValueError("--release requires all mutations")
    source = provenance(ROOT, args.release)
    out = args.output.resolve()
    if out.is_relative_to(ROOT):
        raise ValueError("Evidence must be outside the source tree")
    out.mkdir(exist_ok=False, parents=True)
    ids = [m.id for m in plan]
    assert len(set(ids)) == len(ids), "non-unique mutation ID"
    chosen = [m for m in plan if re.search(args.only, m.id)]
    if not chosen:
        raise ValueError("empty selection")
    files = {ROOT/m.file for m in chosen}
    for m in chosen:
        m.apply((ROOT/m.file).read_text())
    inputs = fingerprint(files)
    manifest = dict(files=inputs, items=[asdict(m) for m in chosen], source=source, workers=args.workers,
                    full=args.release, planned=len(plan))
    (out/"manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True))
    print(f"planned {len(chosen)}/{len(plan)} sites", flush=True)
    if args.plan_only:
        return
    results = out/"runs"
    results.mkdir()
    begin = time.monotonic()

    def worker(index):
        check_cancelled()
        probes = chosen[index::args.workers]
        if not probes:
            return
        with TemporaryDirectory(prefix="miai-quality-") as directory:
            workspace = Path(directory)/ROOT.name
            workspace.mkdir()
            setup = prepare(workspace)
            check_cancelled()
            for source in {m.file for m in probes}:
                assert digest((workspace/source).read_bytes()) == inputs[source]
            baseline(workspace, setup, out/f"before-{index}", probes)
            before = json.loads((out/f"before-{index}.json").read_text())
            for m in probes:
                check_cancelled()
                file = workspace/m.file
                original = file.read_text()
                assert digest(original.encode()) == inputs[m.file]
                changed = m.apply(original)
                try:
                    file.write_text(changed)
                    run = check(workspace, setup, results/(m.id+".log"), m)
                    check_ran(before, m, run)
                    run.update(id=m.id, test=m.test, worker=index, mutantSHA256=digest(changed.encode()))
                finally:
                    file.write_text(original)
                assert file.read_text() == original
                if run["status"] == "survived":
                    proof = reviewed_equivalence(m, inputs[m.file], run["mutantSHA256"])
                    if proof:
                        run["equivalence"] = proof
                (results/(m.id+".json")).write_text(json.dumps(run, indent=2, sort_keys=True))
                print(m.id, run["status"], run["seconds"], flush=True)
            check_cancelled()
            baseline(workspace, setup, out/f"after-{index}", probes)
            after = json.loads((out/f"after-{index}.json").read_text())
            for key in ("status", "code", "startedCases", "cases"):
                if before.get(key) != after.get(key):
                    raise RuntimeError(f"Baseline drift on worker {index} for {key}")

    with interruption_guard(), ThreadPoolExecutor(max_workers=args.workers) as pool:
        list(pool.map(worker, range(args.workers)))
    if fingerprint(files) != inputs or provenance(ROOT, args.release) != source:
        raise RuntimeError("Sources changed during the run. Re-run against an immutable snapshot.")
    all_results = [json.loads((results/(m.id+".json")).read_text()) for m in chosen]
    counts = {k: sum(r["status"] == k for r in all_results) for k in {r["status"] for r in all_results}}
    equivalent = sum("equivalence" in r for r in all_results)
    report = dict(counts=counts, equivalent=equivalent, total=len(chosen), elapsed=round(time.monotonic()-begin, 2))
    (out/"summary.json").write_text(json.dumps(report, indent=2))
    print(report, flush=True)
    if counts.get("detected", 0) + equivalent != len(chosen):
        raise SystemExit(2)


def swift_copy(workspace):
    for name in ("Sources", "Tests"):
        shutil.copytree(ROOT/name, workspace/name)
    shutil.copyfile(ROOT/"Package.swift", workspace/"Package.swift")
    return {}


def swift_test(workspace, setup, log, test):
    command = ["swift", "test", "-j", "2", "-c", "debug", "--filter", test]
    run, text = process(command, workspace, log, timeout=220)
    run["status"] = classify_xctest(run, text)
    return run


def swift_baseline(workspace, setup, out, probes):
    selected = "|".join(sorted({m.test for m in probes}))
    result = swift_test(workspace, setup, Path(str(out)+".log"), selected)
    Path(str(out)+".json").write_text(json.dumps(result))
    if result["status"] != "survived":
        raise RuntimeError(f"Clean baseline failed {out.name} {result}")
