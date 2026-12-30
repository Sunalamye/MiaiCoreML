#!/usr/bin/env python3
"""Exercise the installed CLI against a private loopback HTTP server and a new store."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Event, Thread
import argparse
import json
import os
import signal
import subprocess

if not __debug__:
    raise SystemExit("Run without -O")
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("executable", type=Path)
parser.add_argument("downloads", type=Path)
args = parser.parse_args()
catalog = json.loads((args.downloads / "catalog.json").read_text())["models"]
items = {r["filename"]: r for r in catalog}
assert len(items) == 3 and all(r["precision"] == "fp32" for r in catalog)
requests = []
queries = []
started, unblock = Event(), Event()
mode = "ok"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path, _, query = self.path.partition("?")
        route, name = path.lstrip("/").split("/", 1)
        requests.append((route, name))
        queries.append((name, query, self.headers.get("Accept-Encoding")))
        if route == "index" and name in ("v1.json", "v1.sig"):
            data = (args.downloads / ("catalog.json" if name == "v1.json" else name)).read_bytes()
            if mode == "status":
                self.send_error(503)
                return
            if mode == "offline":
                self.close_connection = True
                return
            if mode == "redirect":
                self.send_response(302)
                self.send_header("Location", "/ok/" + name)
                self.end_headers()
                return
            if (mode == "tampered" or (mode == "skew" and not query.startswith("pair="))) and name == "v1.json":
                data = data.replace(b'"revision": 2', b'"revision": 9')
            if mode == "forged" and name == "v1.sig":
                data = b"aa" + data[2:] if not data.startswith(b"aa") else b"bb" + data[2:]
            if mode in ("large", "unknown-large") and name == "v1.sig":
                data = b"X" * 129
            self.send_response(200)
            if mode == "advertised":
                self.send_header("Content-Length", "2000000")
            elif mode != "unknown-large":
                self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data[:25] if mode == "short" else data)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if name not in items or route == "missing":
            self.send_error(404)
            return
        if route in ("redirect", "blocked"):
            self.send_response(302)
            self.send_header("Location", "/ok/" + name if route == "redirect" else "http://127.0.0.1:1/" + name)
            self.end_headers()
            return
        size = items[name]["byteCount"]
        self.send_response(200)
        if route != "extra":
            self.send_header("Content-Length", str(size + int(route == "oversized")))
        self.end_headers()
        try:
            with (args.downloads / name).open("rb") as src:
                first = src.read(1 << 17)
                self.wfile.write(bytes(len(first)) if route == "corrupt" else first)
                self.wfile.flush()
                if route == "short":
                    self.close_connection = True
                    return
                if route == "block":
                    started.set()
                    unblock.wait(25)
                while chunk := src.read(1 << 18):
                    self.wfile.write(chunk)
                if route in ("extra", "oversized"):
                    self.wfile.write(b"X")
        except (BrokenPipeError, ConnectionResetError):
            pass


def exercise(root, base):
    global mode
    env = dict(os.environ, MIAI_MODELS_DIR=str(root), MIAI_TEST_ENDPOINT=base+"index/")
    checks = []

    def command(*args_, failure=False):
        r = subprocess.run([args.executable, *args_], capture_output=True, timeout=100,
                           text=True, env=env)
        if r.returncode < 0:
            raise RuntimeError(f"CLI process crashed {r.returncode}")
        assert r.returncode == (1 if failure else 0), (args_, r.returncode, r.stderr[-400:])
        return r.stdout + r.stderr

    def clean():
        assert not list(root.rglob(".miai-job-*"))

    assert command("list") == "" and not root.exists()
    assert not requests
    checks.append("empty store, no network or directories")
    mode = "offline"
    command("refresh", failure=True)
    assert not root.exists() and command("list") == ""
    mode = "ok"
    assert "revision 2 assets 3" in command("refresh")
    count = len(requests)
    mode = "skew"
    assert "revision 2 assets 3" in command("refresh")
    assert len(requests) - count == 4
    checks.append("recover one skewed pair only after re-fetching both signed files")
    assert command("list").count("notInstalled") == len(items)
    cache = root/"catalog-v1.cache"
    saved = cache.read_bytes()
    for mode in ("offline", "short", "forged", "tampered", "redirect", "large", "unknown-large"):
        problem = command("refresh", failure=True)
        if mode in ("large", "unknown-large"):
            assert "Unexpected download size" in problem, problem
        assert cache.read_bytes() == saved
        assert command("list").count("notInstalled") == len(items)
    mode = "ok"
    assert all(route == "index" for route, name in requests)
    checks.append("signed catalog only, offline on first use, failed refresh keeps verified cache")
    for bad in ("missing", "short", "corrupt", "oversized", "extra", "blocked"):
        response = command("install", "3p", base + bad, failure=True)
        assert "notInstalled" in command("list") and not (root / "3p-fp32/active").exists()
        assert "compiling" not in response
        if bad == "corrupt":
            assert "SHA-256 mismatch" in response, response
        if bad in ("oversized", "extra"):
            assert "Unexpected download size" in response, response
        if bad == "blocked":
            assert "HTTP 302" in response, response
        if bad == "missing":
            assert "HTTP 404" in response, response
        clean()
        checks.append(bad)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        started.clear()
        unblock.clear()
        with subprocess.Popen([args.executable, "install", "3p", base + "block"], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                assert started.wait(timeout=12)
                assert "Another operation" in command("install", "3p", base+"ok", failure=True)
                assert "Another operation" in command("remove", "3p", failure=True)
                proc.send_signal(sig)
                code = proc.wait(timeout=10)
                assert code == (128 + sig if sig != signal.SIGKILL else -sig), (sig, code)
            finally:
                if proc.poll() is None:
                    proc.kill()
                unblock.set()
        assert not (root / "3p-fp32/active").exists()
        if sig != signal.SIGKILL:
            clean()
        command("remove", "3p")
        clean()
        checks.append(sig.name + " + exclusive lock and orphan recovery")

    assert command("preferences").strip() == "all"
    assert command("preferences", "--hardware", "cpuOnly").strip() == "cpuOnly"
    assert command("preferences").strip() == "cpuOnly"
    command("install", "4p", base + "ok")
    assert (root / "4p-fp32/active").exists()
    request_count = len(requests)
    for setting in ("cpuAndGPU", "all"):
        assert command("preferences", "--hardware", setting).strip() == setting
        command("install", "4p", base + "missing")
        assert len(requests) == request_count
        assert len(list(root.rglob("Network.mlmodelc"))) == 1
    command("remove", "4p")
    checks.append("hardware preference changes reuse one file without requests")
    for item in catalog:
        key = item["variant"]
        asset = key + "-" + item["precision"]
        response = command("install", key, base + "redirect")
        assert "validating" in response and "installed" in response
        assert (root / asset / "active" / "Network.mlmodelc").is_dir()
        assert requests[-2:] == [("redirect",item["filename"]),("ok",item["filename"])]
        count = len(requests)
        command("install", key, base + "missing")
        assert len(requests) == count
        clean()
        checks.append(asset + " redirect, download, verify, compile, predict, offline cache hit")
    assert command("list").count('installed(version: "2613")') == len(items)
    mode = "offline"
    command("refresh", failure=True)
    assert command("list").count('installed(version: "2613")') == len(items)
    mode = "ok"
    count = len(requests)
    for index, item in enumerate(catalog):
        command("remove", item["variant"])
        assert not (root / (item["variant"] + "-" + item["precision"]) / "active").exists()
        assert command("list").count("notInstalled") == index + 1
    assert len(requests) == count
    assert command("list").count("notInstalled") == len(items)
    clean()
    checks.append("selective delete")
    print(json.dumps({"checks": checks, "requests": len(requests)}, indent=2))


if __name__ == "__main__":
    with TemporaryDirectory() as d, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            exercise(Path(d)/"store", f"http://127.0.0.1:{server.server_port}/")
        finally:
            unblock.set()
            server.shutdown()
            thread.join(timeout=8)
