"""Adversarial logs for the SDK, host and standalone Python probes."""
import unittest
from engine import classify_python, classify_xctest
from evidence import classify_host


class VerdictTests(unittest.TestCase):
    def test_sdk_only_explicit_failed_cases_can_be_detected(self):
        name = "MiaiReplayTests.EventTests testRule"
        started = f"Test Case '-[{name}]' started.\n"
        assertion = f"error: -[{name}] : XCTAssertTrue failed\n"
        end = f"Test Case '-[{name}]' failed (0.1 seconds).\nTest Suite 'Selected tests' failed at 01:00.\n"
        good = "Build complete! (0.1s)\n" + started + assertion + end
        self.assertEqual(classify_xctest({"code": 1}, good), "detected")
        for invalid in (good.replace(assertion, assertion.replace("testRule", "testOther")),
                        good.replace(assertion, "XCTAssertFalse\n"), started + good,
                        good.replace("XCTAssertTrue failed", 'failed: caught error: "IO"'),
                        good.replace(assertion, assertion + "error: compiler failed\n** BUILD FAILED **\n"),
                        good.replace("failed (", "skipped ("), good+end, good.replace(" failed (", " passed ("),
                        good.replace("XCTAssertTrue failed", "XCTFail failed - QA_TIMEOUT:io"),
                        good + "unexpected signal", good + "fatal error: unexpected nil"):
            with self.subTest(invalid=invalid):
                self.assertNotIn(classify_xctest({"code": 1}, invalid), {"survived", "detected"})

    def test_host_machine_timeout_preempts_assertion(self):
        name = "NakiTests.AutoPlayEngineTests testTimer"
        log = (f"Test Case '-[{name}]' started.\nerror: -[{name}] : XCTFail failed - QA_TIMEOUT:resync\n"
               f"Test Case '-[{name}]' failed (0.1 seconds).\n** TEST FAILED **")
        self.assertEqual(classify_host({"code": 65}, log), "timeout")
        for code in [-9, 124, 0, 127]:
            self.assertNotEqual(classify_host({"code": code}, log), "detected")

    def test_python_rejects_incomplete_duplicate_crashed_or_timed_out_cases(self):
        log = "CHECK_STARTED a\nCHECK_PASSED a\n"
        self.assertEqual(classify_python({"code": 0}, log), "survived")
        for invalid in ("CHECK_STARTED z\n"+log, log+log, log.replace("PASSED a", "PASSED b"), log+"CHECK_PASSED a\n"):
            with self.subTest(invalid=invalid):
                self.assertNotEqual(classify_python({"code": 0}, invalid), "survived")
        for reason in ["QA_TIMEOUT:client", "subprocess.TimeoutExpired", "child crashed", "Fatal Python error"]:
            self.assertNotEqual(classify_python({"code": 1}, f"CHECK_STARTED a\nAssertionError: {reason}\n"), "detected")


if __name__ == "__main__":
    unittest.main()
