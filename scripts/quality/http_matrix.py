#!/usr/bin/env python3
"""Run URLSession and CLI mutations against an isolated loopback server."""
import json
import os
from pathlib import Path
import sys
from engine import arguments, classify_python, edit, execute, process, swift_copy
from swift_matrix import operators

MAIN = "Sources/MiaiTool/Main.swift"
TRANSFER = "Sources/MiaiCoreML/Transfer.swift"
TRANSPORT = "Sources/MiaiCoreML/Transport.swift"
CATALOG = "Sources/MiaiCoreML/SignedCatalog.swift"
CASES = Path(__file__).with_name("http_cases.py")


def cli_test(n):
    if n in (48, 57): return "stop"
    if n in (25, 29, 173): return "review"
    if n in (145, 153, 158, 162): return "assets"
    return "options"


def plan():
    yield from operators(MAIN, "cli", cli_test)
    yield from operators(TRANSFER, "download", lambda n: "assets" if n in (32, 34) else None)
    yield from operators(TRANSPORT, "metadata", lambda n: "meta" if n in (68, 69, 70, 73) else None)
    for name, test, before, after in [
        ("stop-bound", "stop", "if stopped { job.cancel() }", "if !stopped { job.cancel() }"),
        ("stop-immediate", "stop", "job?.cancel()", "_ = job"),
        ("stop-task", "stop", "            task = job", "            task = nil"),
        ("stop-status", "stop", "128 + $0", "127 + $0"),
        ("exit", "interruption", "exit(code)", "exit(1)"),
        ("reason", "interruption", "stop.request(number)", "stop.request(SIGINT)"),
        ("register", "interruption", "stop.bind(job)", "_ = job"),
        ("interrupted", "interruption", 'errorLine("Interrupted")', 'errorLine("OK")'),
        ("help", "options", "exit(2)", "exit(0)"),
        ("failure", "options", "exit(1)", "exit(0)"),
        ("device", "options", "hardware = value", "hardware = .all"),
        ("option", "options", "positional.append(argument)", "_ = argument"),
        ("mode", "review", "eastOnly = true", "eastOnly = false"),
        ("viewer", "review", "viewer = seat", "viewer = nil"),
        ("override", "review", "modelID: modelID, preferences: value", "modelID: modelID, preferences: nil"),
        ("profile", "review", "profile: bot,", "profile: nil,"),
        ("owner", "review", "viewer: options.viewer", "viewer: nil"),
        ("east", "review", "eastOnly: options.eastOnly ? true : nil", "eastOnly: false"),
        ("saved-length", "review", "eastOnly: options.eastOnly ? true : nil", "eastOnly: options.eastOnly"),
        ("inventory", "installed", "for id in store.unlistedModelIDs", "for id in [String]()"),
        ("remove", "installed", "if store.unlistedModelIDs.contains(modelID)", "if false"),
        ("report", "installed", 'errorLine("Unrecognized files preserved at " + backup.path)', '_ = backup'),
        ("cache", "installed", "if store.cachedCatalog == nil", "if true"),
        ("progress", "assets", "errorLine(String(describing: phase))", "_ = phase"),
        ("subset", "assets", "store.install(item, from: directory)", "store.install(item, from: nil)"),
    ]:
        yield edit(MAIN, "cli", "cli-"+name, before, after, test)
    for file, name, test, before, after in [
        (TRANSFER, "original", "assets", "guard transport.acceptsResponse(response.url, original: source)",
         "guard response.url == source"),
        (TRANSFER, "redirect", "assets", "transport.allowsRedirect(url, original: original)", "true"),
        (TRANSFER, "encoding", "assets", '"identity"', '"gzip"'),
        (TRANSPORT, "block", "meta", "completionHandler(nil)", "completionHandler(request)"),
        (TRANSPORT, "wire", "meta", '"identity"', '"gzip"'),
        (TRANSPORT, "query", "meta", 'URLQueryItem(name: "pair", value: nonce)', 'URLQueryItem(name: "old", value: nonce)'),
        (CATALOG, "cohort", "meta", "return try await fetchPair(nonce: UUID().uuidString)",
         "return try await fetchPair(nonce: nil)"),
        (CATALOG, "pair", "meta", '"v1.sig", limit: 128, nonce: nonce', '"v1.sig", limit: 128, nonce: nil'),
        (CATALOG, "limit", "meta", '"v1.sig", limit: 128', '"v1.sig", limit: 129'),
    ]:
        yield edit(file, "http", "transport-"+name, before, after, test)


def build(folder, log, selected):
    if "stop" in selected:
        data = (folder/MAIN).read_text().split("private final class StopRequest", 1)[1].split("@main", 1)[0]
        text = "import Foundation\nimport Darwin\nprivate final class StopRequest"+data
        (folder/"probe.swift").write_text(text + CASES.with_name("stop_cases.swift").read_text())
        run, _ = process(["swiftc", "-parse-as-library", "probe.swift", "-o", "stop-probe"],
                         folder, log.with_suffix(".probe.log"))
        if run["code"]:
            return run
    if set(selected) != {"stop"}:
        run, _ = process(["swift", "build", "--product", "miai", "-j", "2", "-Xswiftc", "-DMIAI_LOOPBACK_TESTS"],
                         folder, log.with_suffix(".build.log"))
        if run["code"]:
            return run
    return None


def check(folder, setup, log, mutation=None, tests=None):
    selected = tests or [mutation.test]
    failed = build(folder, log, selected)
    if failed:
        return dict(status="build-failed" if failed["code"] != 124 else "timeout", **failed)
    run, text = process([sys.executable, CASES, folder/".build/debug/miai", os.environ["MIAI_DOWNLOADS"],
                         *selected], folder, log, timeout=160)
    run["status"] = classify_python(run, text)
    run["cases"] = [line for line in text.splitlines() if line.startswith("CHECK_PASSED")]
    if run["status"] == "survived" and len(run["cases"]) != len(selected):
        run["status"] = "not-run"
    return run


def baseline(folder, setup, output, probes):
    result = check(folder, setup, output.with_suffix(".log"), tests=sorted({m.test for m in probes}))
    output.with_suffix(".json").write_text(json.dumps(result, indent=2))
    if result["status"] != "survived":
        raise RuntimeError(f"HTTP baseline failed: {result}")


if __name__ == "__main__":
    args = arguments(__doc__).parse_args()
    execute(args, list(plan()), swift_copy, check, baseline)
