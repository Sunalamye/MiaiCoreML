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
assert len(items) == 6
requests = []
started, unblock = Event(), Event()
mode = "ok"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        route, name = self.path.lstrip("/").split("/", 1)
        requests.append((route, name))
        if route == "index" and name in ("v1.json", "v1.sig"):
            data = (args.downloads / ("catalog.json" if name == "v1.json" else name)).read_bytes()
            if mode == "offline":
                self.close_connection = True
                return
            if mode == "redirect":
                self.send_response(302)
                self.send_header("Location", "/ok/" + name)
                self.end_headers()
                return
            if mode == "tampered" and name == "v1.json":
                data = data.replace(b'"revision": 1', b'"revision": 9')
            if mode == "forged" and name == "v1.sig":
                data = b"aa" + data[2:] if not data.startswith(b"aa") else b"bb" + data[2:]
            self.send_response(200)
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
            self.send_header("Location", "/ok/" + name if route == "redirect" else "http://invalid.invalid/" + name)
            self.end_headers()
            return
        size = items[name]["byteCount"]
        self.send_response(200)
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
                if route == "oversized":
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
    assert "revision 1 assets 6" in command("refresh")
    assert command("list").count("notInstalled") == len(items)
    cache = root/"catalog-v1.cache"
    saved = cache.read_bytes()
    for mode in ("offline", "short", "forged", "tampered", "redirect"):
        command("refresh", failure=True)
        assert cache.read_bytes() == saved
        assert command("list").count("notInstalled") == len(items)
    mode = "ok"
    assert all(route == "index" for route, name in requests)
    checks.append("signed catalog only, offline on first use, failed refresh keeps verified cache")
    for bad in ("missing", "short", "corrupt", "oversized", "blocked"):
        response = command("install", "3p", base + bad, failure=True)
        assert "notInstalled" in command("list") and not (root / "3p-fp32/active").exists()
        assert "compiling" not in response
        if bad == "corrupt":
            assert "SHA-256 mismatch" in response, response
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
                assert proc.wait(timeout=6) != 0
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

    assert command("preferences").strip() == "automatic all"
    assert command("preferences", "--precision", "mixed", "--hardware", "cpuOnly").strip() == "mixed cpuOnly"
    assert command("preferences").strip() == "mixed cpuOnly"
    command("install", "4p", base + "ok")
    assert (root / "4p-mixed/active").exists() and not (root / "4p-fp32").exists()
    request_count = len(requests)
    command("preferences", "--precision", "automatic", "--hardware", "all")
    command("install", "4p", base + "missing")
    assert not (root / "4p-fp32").exists()
    assert len(requests) == request_count
    command("remove", "4p", "--precision", "mixed")
    checks.append("saved preferences, single download, automatic reuses local mixed")
    for item in catalog:
        key = item["variant"]
        flags = ["--precision", item["precision"]]
        asset = key + "-" + item["precision"]
        response = command("install", key, base + "redirect", *flags)
        assert "validating" in response and "installed" in response
        assert (root / asset / "active" / "Network.mlmodelc").is_dir()
        assert requests[-2:] == [("redirect",item["filename"]),("ok",item["filename"])]
        count = len(requests)
        command("install", key, base + "missing", *flags)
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
        command("remove", item["variant"], "--precision", item["precision"])
        assert not (root / (item["variant"] + "-" + item["precision"]) / "active").exists()
        assert command("list").count("notInstalled") == index + 1
    assert len(requests) == count
    assert command("list").count("notInstalled") == len(items)
    clean()
    checks.append("selective delete")
    print(json.dumps({"checks": checks, "requests": len(requests)}, indent=2))


with TemporaryDirectory() as d, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        exercise(Path(d)/"store", f"http://127.0.0.1:{server.server_port}/")
    finally:
        unblock.set()
        server.shutdown()
        thread.join(timeout=8)
