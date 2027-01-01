"""Exercise real subprocesses without touching a developer's app, models or keychain."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
from types import SimpleNamespace
import unittest

import engine
from evidence import check_ran


class IsolationTests(unittest.TestCase):
    def test_equivalence_is_specific_to_the_reviewed_bytes(self):
        data = json.loads(Path(__file__).with_name("equivalent.json").read_bytes())
        for key, row in data.items():
            m = SimpleNamespace(id=key, file=row["file"], test=row["test"])
            value = engine.reviewed_equivalence
            self.assertEqual(value(m, row["source"], row["mutant"]), row["reason"])
            self.assertIsNone(value(m, "", row["mutant"]))
            self.assertIsNone(value(m, row["source"], ""))
            m.test += "Extra"
            self.assertIsNone(value(m, row["source"], row["mutant"]))

    def test_missing_selector_branch_rejects_a_partial_baseline(self):
        before = dict(code=0, status="survived", cases=["SDK.A testOne"])
        run = dict(code=1, status="detected", cases=before["cases"], failedCases=before["cases"])
        check_ran(before, SimpleNamespace(test="A.testOne|B.testTwo"), run)
        self.assertEqual(run["status"], "not-run")

    def test_timeout_and_signal_remove_private_worker(self):
        with TemporaryDirectory() as path:
            root = Path(path)
            run, _ = engine.process([sys.executable, "-c", "import time; time.sleep(8)"], root,
                                    root/"timeout.log", timeout=0.2)
            self.assertEqual(run["code"], 124)
            self.assertEqual(engine.classify_python(run, "AssertionError: late"), "timeout")
            for number in (signal.SIGTERM, signal.SIGINT):
                with self.subTest(number=number):
                    self.interrupt(root, number)

    def interrupt(self, root, number):
        path = root/number.name
        path.mkdir()
        cmd = [sys.executable, str(Path(__file__).resolve()), "--fixture", str(path)]
        proc = subprocess.Popen(cmd, env=dict(os.environ, TMPDIR=str(path)), start_new_session=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        marker = path/"child"
        child = None
        try:
            deadline = time.monotonic() + 15
            while proc.poll() is None and not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.03)
            self.assertTrue(marker.exists(), "worker did not start")
            child = int(marker.read_text())
            proc.send_signal(number)
            text, _ = proc.communicate(timeout=5)
            self.assertEqual(proc.returncode, 128+int(number), text.decode(errors="replace")[-800:])
            with self.assertRaises(ProcessLookupError):
                os.kill(child, 0)
            self.assertFalse(list(path.glob("miai-*")))
            self.assertFalse((path/"evidence/summary.json").exists())
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.communicate(timeout=5)
            if child is not None:
                try:
                    os.killpg(child, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def worker_fixture(output):
    import shutil
    source = "Package.swift"
    original = (engine.ROOT/source).read_text()

    def prepare(folder):
        shutil.copy2(engine.ROOT/source, folder/source)

    def baseline(folder, setup, log, probes):
        log.with_suffix(".json").write_text(json.dumps(dict(status="survived", code=0, cases=["testA"])))

    def check(folder, setup, log, mutation):
        assert (folder/source).read_text() != original
        child = ("import os,sys,time,pathlib\n"
                 "pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n"
                 "time.sleep(12)")
        return engine.process([sys.executable, "-c", child, output/"child"], folder, log, timeout=20)[0]

    m = engine.Mutation("interrupt", "fixture", source, 1, 1, original[0], "#", "A")
    args = SimpleNamespace(release=False, only=".*", plan_only=False, workers=1, output=output/"evidence")
    engine.execute(args, [m], prepare, check, baseline)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fixture"]:
        worker_fixture(Path(sys.argv[2]))
    else:
        unittest.main()
