"""Subprocess-level checks. All remote requests are restricted to loopback."""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import time

checks = sys.argv[3:]
sys.argv = sys.argv[:3]
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_download as fixture

EXE = Path(sys.argv[1]).resolve()
ASSETS = Path(sys.argv[2]).resolve()
SANDBOX = [
    "/usr/bin/sandbox-exec", "-p", '(version 1) (allow default) (deny network-outbound (remote ip "*:*"))'
    ' (allow network-outbound (remote ip "localhost:*"))'
]


def invoke(*argv, code=0):
    run = subprocess.run([*SANDBOX, EXE, *argv], capture_output=True, timeout=45, text=True, env=env)
    if run.returncode not in (0, 1, 2) or "Fatal error" in run.stderr:
        raise RuntimeError(f"CLI process crashed ({run.returncode})")
    assert run.returncode == code, f"{argv[0] if argv else 'usage'} exit {run.returncode}, expected {code}"
    return run.stdout, run.stderr


def meta():
    assert not root.exists(), "dirty store"
    assert invoke("list")[0] == "" and not root.exists(), "unexpected first-launch IO"
    fixture.mode = "offline"
    invoke("refresh", code=1)
    assert not root.exists(), "offline catalog was saved"
    fixture.mode = "ok"
    assert invoke("refresh")[0] == "revision 2 assets 3\n", "signed remote snapshot"
    cache = root/"catalog-v1.cache"
    first = json.loads(cache.read_bytes())
    fixture.mode = "skew"
    fixture.queries.clear()
    invoke("refresh")
    calls = fixture.queries
    assert len(calls) == 4 and all(x[2] == "identity" for x in calls), "catalog pairing or encoding"
    assert {x[1] for x in calls[:2]} == {""}, "unexpected initial nonce"
    assert {x[0] for x in calls[2:]} == {"v1.json", "v1.sig"}, "retry both files"
    assert calls[2][1] == calls[3][1] and calls[2][1].startswith("pair="), "retry nonce mismatch"
    saved = cache.read_bytes()
    assert json.loads(saved) == first, "successful retry changed the signed pair"
    for mode in ("forged", "tampered", "status", "redirect", "large", "unknown-large", "advertised"):
        fixture.mode = mode
        err = invoke("refresh", code=1)[1]
        assert cache.read_bytes() == saved, f"failed {mode} refresh poisoned cache"
        if mode in ("large", "unknown-large", "advertised"):
            assert "Unexpected download size" in err, f"{mode} incorrect length error"
        if mode in ("forged", "tampered"):
            assert "signature is invalid" in err, f"{mode} signature bypassed"
        if mode == "status":
            assert "HTTP 503" in err, "status handling"
    assert all(route == "index" for route, _ in fixture.requests), "unexpected catalog redirect/weights"
    assert invoke("list")[0].count("notInstalled") == 3, "cache unusable"


def clean():
    assert not list(root.rglob(".miai-job-*")), "abandoned transaction"


def assets():
    invoke("refresh", ASSETS)
    for bad in ("missing", "blocked", "oversized", "extra", "short", "corrupt"):
        err = invoke("install", "3p", base + bad, code=1)[1]
        assert not (root/"3p-fp32/active").exists() and "compiling" not in err, f"used bad {bad} bytes"
        if bad in ("missing", "blocked"):
            assert ("HTTP 404" if bad == "missing" else "HTTP 302") in err, f"{bad} status"
        if bad in ("oversized", "extra"):
            assert "Unexpected download size" in err, f"{bad} must be a size error"
        if bad == "corrupt":
            assert "SHA-256 mismatch" in err, "corrupt content was not rejected"
        clean()
    for route in ("ok", "redirect"):
        fixture.requests.clear()
        fixture.queries.clear()
        stdout, err = invoke("install", "3p", base+route)
        item = fixture.catalog[0]
        assert stdout.strip() == "3p-fp32 2613", "wrong asset ID"
        phases = [line.split("(")[0] for line in err.splitlines()]
        assert phases == ["downloading"]*2 + ["verifying","compiling","validating","installed"], "status sequence"
        assert "received: 0," in err and f'received: {item["byteCount"]},' in err, "wrong progress"
        assert fixture.requests == ([(route,item["filename"])] if route == "ok" else [
            ("redirect",item["filename"]),("ok",item["filename"])]), "request path changed"
        assert fixture.queries[0][2] == "identity", "download content encoding"
        assert invoke("list")[0].count('installed(version: "2613")') == 1, "wrong local selection"
        invoke("remove", "3p")
        clean()


def interruption():
    invoke("refresh", ASSETS)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        fixture.started.clear()
        fixture.unblock.clear()
        p = subprocess.Popen([*SANDBOX, EXE, "install", "3p", base+"block"], env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            if not fixture.started.wait(timeout=12):
                raise RuntimeError("No live transfer; timeouts are not a detection")
            for args in [("remove", "3p"), ("install", "3p", base+"ok")]:
                assert "Another operation" in invoke(*args, code=1)[1], "concurrent operation was not blocked"
            p.send_signal(sig)
            time.sleep(0.15)
            fixture.unblock.set()
            _, err = p.communicate(timeout=20)
            if sig != signal.SIGKILL:
                if p.returncode < 0:
                    raise RuntimeError(f"CLI process crashed ({p.returncode})")
                assert p.returncode == 128 + sig and b"Interrupted" in err, f"wrong {sig} return status"
                clean()
            else:
                assert p.returncode == -sig, "expected hard stop"
            assert not (root/"3p-fp32/active").exists(), "cancelled operation was committed"
            invoke("remove", "3p")
            clean()
        finally:
            if p.poll() is None:
                p.kill()
            p.wait()
            fixture.unblock.set()


def stop():
    result = subprocess.run([Path.cwd()/"stop-probe"], capture_output=True, text=True, check=True, timeout=10)
    assert result.stdout.strip() == "all cancellation transitions verified", "early/late/repeated stop handling"
def options():
    assert "miai review" in invoke("--help")[0] and invoke()[0] == invoke("--help")[0], "help"
    assert invoke("preferences")[0].strip() == "all" and not root.exists(), "defaults create files"
    for flags in ("list extra", "invalid", "refresh x y", "refresh --hardware cpuOnly",
                  "refresh --east-only", "preferences Q", "preferences --hardware other",
                  "preferences --hardware", "preferences --hardware all --hardware cpuOnly",
                  "preferences --east-only", "install 3p --viewer 0", "list --viewer 0",
                  "preferences --wrong", "review 3p game A --east-only --east-only",
                  "review 3p game --viewer 0 --viewer 0", "review 3p game --viewer 4",
                  "review 3p game --viewer -1", "review 3p game --viewer none", "review 3p game Q",
                  "review 3p", "install", "install 3p a b", "remove", "remove 3p 4p",
                  "remove 3p --east-only", "remove 3p --hardware all", "review 3p game --unknown"):
        _, err = invoke(*flags.split(), code=2)
        assert "miai list" in err, f"invalid options {flags} not explained"
    assert not root.exists() and not fixture.requests, "invalid flags wrote to disk or network"
    for hardware in ("cpuOnly", "cpuAndGPU", "all"):
        assert invoke("preferences", "--hardware", hardware)[0].strip() == hardware, "hardware selection"
        assert invoke("preferences")[0].strip() == hardware, "persisted device"
    (root/"preferences.json").write_text("invalid")
    invoke("preferences", code=1)
    std, err = invoke("preferences", "--hardware", "cpuOnly")
    backups = list(root.glob("Preserved-preferences-*.json"))
    assert "preserved" in err and len(backups) == 1 and backups[0].read_text() == "invalid", "preference recovery"
    assert std.strip() == "cpuOnly", "repair choice not retained"
    assert invoke("refresh", ASSETS)[0].strip() == "revision 2 assets 3", "local import"
    assert invoke("list")[0].count("notInstalled") == 3, "available list"
    invoke("install", "unknown", code=1)
    invoke("install", "unknown", ASSETS, code=1)
    invoke("install", "3p", "https://example.invalid/a", code=1)
    assert not fixture.requests, "untrusted local folder triggered requests"


def installed():
    shutil.copytree(Path(os.environ["MIAI_SEED"])/"3p-fp32", root/"3p-fp32")
    assert invoke("list")[0].count('installed(version: "2613")') == 1, "signed receipt bootstrap"
    out, err = invoke("install", "3p")
    assert "installed" in err and "downloading" not in err and out.strip() == "3p-fp32 2613", "offline cache"
    invoke("remove", "3p")
    assert not (root/"3p-fp32/active").exists(), "active file retained"
    assert not fixture.requests, "model weights requested without need"
    orphan = root/"custom-fp32"
    active = orphan/"active"
    active.mkdir(parents=True)
    for path in (orphan, active):
        (path/".miai").write_bytes(b"custom-fp32")
    (active/"keep").write_text("local")
    assert "custom damaged (unlisted)" in invoke("list")[0], "unlisted model not visible"
    out, err = invoke("remove", "custom")
    assert "preserved" in err and "notInstalled" in out, "damaged model removal"
    assert len(list(orphan.glob("Preserved-*/keep"))) == 1, "lost foreign file"


def review():
    shutil.copytree(Path(os.environ["MIAI_SEED"])/"3p-fp32", root/"3p-fp32")
    game = root/"game.jsonl"
    lines = [
        dict(type="start_game", names=["a","b","c"]),
        dict(type="start_kyoku", bakaze="E", kyoku=1, honba=0, kyotaku=0, oya=0, dora_marker="1s",
             scores=[35000]*3, tehais=["1m 9m 1p 2p 3p 4p 5p 6p 7p 8p 9p N W".split(), [], []]),
        dict(type="tsumo", actor=0, pai="2s"),
        dict(type="ryukyoku"), dict(type="end_kyoku"), dict(type="end_game")]
    def write():
        game.write_text("\n".join(map(json.dumps, lines))+"\n")
    write()
    invoke("preferences", "--hardware", "cpuAndGPU")
    opts = ["review", "3p", game]
    invoke(*opts, code=1)
    payload, err = invoke(*opts, "B", "--viewer", "0", "--east-only", "--hardware", "cpuOnly")
    try:
        body = json.loads(payload)
    except ValueError:
        raise AssertionError("review did not produce JSON")
    assert body["eastOnly"] and body["profile"] == "B" and body["variant"] == "3p", "review mode"
    assert body["frames"] == 2 and body["hands"] == 1 and body["decisions"][0]["line"] == 3, "review actions"
    assert "configured=cpuOnly fallback=false" in err, "review hardware override"
    assert invoke("preferences")[0].strip() == "cpuAndGPU", "transient override persisted"
    lines[0]["id"] = 0
    write()
    invoke(*opts, "--viewer", "1", code=1)
    body = json.loads(invoke(*opts)[0])
    assert body["profile"] == "A" and not body["eastOnly"], "default review mode"
    assert body["model"]["modelID"] == "3p" and body["model"]["version"] == "2613", "model identity"
    assert body["requestedHardware"] == "cpuAndGPU" and body["configuredHardware"] in ("cpuAndGPU", "cpuOnly")
    lines[0]["__nakiMatchLength"] = "east"
    write()
    assert json.loads(invoke(*opts)[0])["eastOnly"], "saved east-only recording"
    lines[0]["__nakiMatchLength"] = "south"
    write()
    invoke(*opts, "--east-only", code=1)
    lines[0]["__nakiTemporaryLength"] = True
    write()
    assert json.loads(invoke(*opts, "--east-only")[0])["eastOnly"], "override provisional south"
    lines[0]["__nakiMatchLength"] = "east"
    write()
    assert not json.loads(invoke(*opts)[0])["eastOnly"], "provisional east must not change CLI default"
    lines[0]["__nakiTemporaryLength"] = 1
    write()
    invoke(*opts, code=1)
    assert not fixture.requests, "local review performed network IO"


if __name__ == "__main__":
    with fixture.ThreadingHTTPServer(("127.0.0.1", 0), fixture.Handler) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        base = f"http://127.0.0.1:{server.server_port}/"
        try:
            for test in checks:
                with TemporaryDirectory() as d:
                    root = Path(d)/"store"
                    fixture.mode = "ok"
                    fixture.requests.clear()
                    fixture.queries.clear()
                    env = dict(os.environ, MIAI_MODELS_DIR=str(root), MIAI_TEST_ENDPOINT=base+"index/")
                    print("CHECK_STARTED", test, flush=True)
                    globals()[test]()
                    print("CHECK_PASSED", test, flush=True)
        finally:
            fixture.unblock.set()
            server.shutdown()
            thread.join(timeout=5)
