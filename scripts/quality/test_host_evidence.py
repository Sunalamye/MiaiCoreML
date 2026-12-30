"""Regression tests for the Naki XCTest evidence reader. No Xcode or game connection required."""
from types import SimpleNamespace
import unittest

from evidence import classify_host, check_ran


class HostEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.case = "NakiTests.AutoPlayEngineTests testCountdown"
        self.started = f"Test Case '-[{self.case}]' started.\n"
        self.passed = self.started + f"Test Case '-[{self.case}]' passed (0.01 seconds).\n** TEST SUCCEEDED **"
        self.failed = self.started + (f"error: -[{self.case}] : XCTAssertFalse failed\n"
                                      f"Test Case '-[{self.case}]' failed (0.01 seconds).\n** TEST FAILED **")

    def classify(self, code, text):
        row = {"code": code}
        row["status"] = classify_host(row, text)
        return row

    def test_rejects_missing_crashed_duplicate_and_unrelated_failures(self):
        for code, log in [
            (65, self.failed.replace("XCTAssertFalse", "build")),
            (65, self.failed.replace("testCountdown] :", "testDifferent] :")),
            (65, self.failed.replace("failed (", "skipped (")),
            (65, self.failed.replace(self.started, "")),
            (65, self.started+self.failed),
            (65, self.failed+"\n** BUILD FAILED **"),
            (65, self.failed+"\nFatal error: unexpected nil"),
            (65, "error: build failed"),
            (65, self.passed),
            (124, self.failed), (-9, self.failed), (0, self.failed)]:
            with self.subTest(code=code, log=log):
                self.assertNotIn(self.classify(code, log)["status"], {"detected", "survived"})

    def test_exact_suite_and_baseline(self):
        baseline = self.classify(0, self.passed)
        self.assertEqual(baseline["status"], "survived")
        for suite, verdict in [("AutoPlayEngineTests", "detected"), ("OtherTests", "not-run"),
                               ("MiaiIntegrationTests", "not-run")]:
            row = self.classify(65, self.failed.replace("AutoPlayEngineTests", suite))
            check_ran(baseline, SimpleNamespace(test="AutoPlayEngineTests/Countdown"), row)
            self.assertEqual(row["status"], verdict)
        legacy = self.classify(0, self.passed.replace("AutoPlayEngineTests", "MiaiIntegrationTests"))
        self.assertEqual(legacy["cases"], ["testCountdown"])


if __name__ == "__main__":
    unittest.main()
