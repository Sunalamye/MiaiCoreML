"""Independent tests of release tooling. No network or maintainer credentials."""
import base64
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

ROOT = Path.cwd()
sys.path.insert(0, str(ROOT/"scripts"))
import checkpoints as cp
from release_io import staged_directory

DISTRIBUTION = Path(os.environ["MIAI_DOWNLOADS"])
MODELS = Path(os.environ["MIAI_PROGRAMS"])/"fp32"
SOURCE = Path(os.environ["MIAI_WEIGHTS"])


@contextmanager
def raises(exceptions, label, message=""):
    try:
        yield
    except exceptions as exc:
        assert message in str(exc), f"{label}: unexpected failure {exc}"
    else:
        raise AssertionError(f"{label}: accepted invalid input")


def clean(folder):
    assert not list(folder.glob(".miai-build-*")), "abandoned transaction"


def staging(folder):
    dest = folder/"staged"
    for sig in (signal.SIGINT, signal.SIGTERM):
        handlers = [signal.getsignal(n) for n in (signal.SIGINT, signal.SIGTERM)]
        try:
            with staged_directory(dest) as stage:
                (stage/"file").write_bytes(b"partial")
                signal.raise_signal(sig)
        except SystemExit as ex:
            assert ex.code == 128 + sig, f"exit {ex.code} for signal {sig}"
        except KeyboardInterrupt:
            raise AssertionError(f"SIGINT did not return a conventional status for {sig}")
        else:
            raise AssertionError(f"ignored signal {sig}")
        assert not dest.exists(), "published interrupted build"
        assert handlers == [signal.getsignal(n) for n in (signal.SIGINT, signal.SIGTERM)], "signal handler leak"
        clean(folder)

    dest.mkdir()
    (dest/"keep").write_bytes(b"user")
    with raises(FileExistsError, "dirty output"):
        with staged_directory(dest):
            raise AssertionError("existing directory accepted at preflight")
    assert (dest/"keep").read_bytes() == b"user", "overwrote foreign data"
    link = folder/"link"
    link.symlink_to(folder/"missing")
    with raises(FileExistsError, "broken output link"):
        with staged_directory(link):
            raise AssertionError("symlink accepted at preflight")
    assert link.is_symlink(), "removed link"
    late = folder/"late"
    with raises(FileExistsError, "late-created output"):
        with staged_directory(late) as stage:
            (stage/"partial").touch()
            late.mkdir()
    assert late.is_dir() and not list(late.iterdir()), "overwrote concurrent build"
    with raises(RuntimeError, "conversion failure", "cancelled"):
        with staged_directory(folder/"failed") as stage:
            (stage/"partial").touch()
            raise RuntimeError("cancelled")
    assert not (folder/"failed").exists(), "published failed build"
    good = folder/"done"
    with staged_directory(good) as stage:
        (stage/"asset").write_bytes(b"complete")
        assert not good.exists(), "visible before commit"
    assert (good/"asset").read_bytes() == b"complete", "missing committed file"
    clean(folder)


def fetching(folder):
    calls = []

    def fake(cmd, *, check):
        name = cmd[-1].split("/")[-1]
        calls.append(name)
        assert check and cmd[0] == "curl" and cmd[-1] == (
            "https://github.com/nanomena/mikiri/releases/download/v2613/"+name
        ), "untrusted upstream"
        assert all(cmd[cmd.index(f)+1] == "=https" for f in ("--proto", "--proto-redir")), "HTTPS requirement"
        dst = Path(cmd[cmd.index("-o")+1])
        assert dst.name == name and dst.parent.is_relative_to(folder), "external write"
        if fail == name:
            dst.write_bytes(b"truncated")
        else:
            shutil.copyfile(SOURCE/name, dst)

    with patch.object(subprocess, "run", fake):
        fail = "riichi-4p-2613.safetensors"
        with raises(ValueError, "corrupt download", "SHA-256"):
            cp.fetch(folder/"out")
        assert not (folder/"out").exists(), "partial download published"
        clean(folder)
        fail = None
        calls.clear()
        cp.fetch(folder/"out")
        assert sorted(calls) == sorted(cp.RELEASE["sha256"]), "not all upstream files"
        assert {p.name for p in (folder/"out").iterdir()} == set(calls), "output set"
        with raises(FileExistsError, "duplicate download"):
            cp.fetch(folder/"out")
        clean(folder)


def weights(folder):
    import numpy as np
    path = folder/"riichi-3p-2613.safetensors"
    raw = (SOURCE/path.name).read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    path.symlink_to(SOURCE/path.name)
    with raises((ValueError, OSError), "linked source"):
        cp.verify(path)
    path.unlink()
    path.write_bytes(raw[:-1])
    with raises(ValueError, "truncated checkpoint", "SHA-256"):
        cp.verify(path)
    path.write_bytes(raw)
    wrong = folder/"other"
    wrong.write_bytes(raw[:10])
    with raises(ValueError, "unknown filename", "regular pinned file"):
        try:
            cp.verify(wrong)
        except KeyError:
            raise AssertionError("unknown filename reached the digest table before validation")
    manifest, tensors, actual = cp.load(folder, "3p")
    assert digest == actual and manifest["release"] == "Miai-3p-2613" and len(tensors) == 176, "source identity"
    size = int.from_bytes(raw[:8], "little")
    header = json.loads(raw[8:8+size])
    for name, row in header.items():
        if name == "__metadata__":
            continue
        a, b = row["data_offsets"]
        network = raw[8+size+a:8+size+b]
        expected = (np.frombuffer(network, "<u2").astype("<u4") * 65536).view("<f4") if (
            row["dtype"] == "BF16") else np.frombuffer(network, "<f4")
        assert np.array_equal(tensors[name], expected.reshape(row["shape"])), f"weight values {name}"

    def synthetic(delta=None, *, schema="mikiri_v1", release="Miai-3p-2613", suffix=b""):
        entry = dict(dtype="F32", data_offsets=[0, 4], shape=[1])
        entry.update(delta or {})
        header = json.dumps(dict(__metadata__=dict(mikiri=json.dumps(dict(schema=schema, release=release))),
                                 x=entry)).encode()
        return struct.pack("<Q", len(header)) + header + struct.pack("<f", 1.25) + suffix

    def load(sample):
        with patch.object(cp, "read_verified", return_value=(sample, digest)):
            return cp.load(folder, "3p")

    assert load(synthetic())[1]["x"].item() == 1.25, "F32 decoding"
    for sample, reason in (
        (b"\xff"*8, "Missing tensor header"),
        (synthetic(schema="unknown"), "checkpoint required"),
        (synthetic(release="other"), "checkpoint required"),
        (synthetic({"dtype": "U32"}), "U32"),
        (synthetic({"data_offsets": [-1, 4]}), "layout"),
        (synthetic({"data_offsets": [0, 5]}), "layout"),
        (synthetic({"data_offsets": [2, 6]}, suffix=b"xx"), "Overlapping"),
        (synthetic({"shape": [-1]}), "layout"),
        (synthetic(suffix=b"xx"), "trailing"),
    ):
        with raises(ValueError, "malformed checkpoint", reason):
            load(sample)


def projector(folder):
    from projector import generate
    out = folder/"cxx"
    generate(Path(os.environ["MIAI_NATIVE"]), out)
    def inventory(root):
        return {str(p.relative_to(root)): p.read_bytes() for p in root.rglob("*") if p.is_file()}
    assert inventory(out) == inventory(ROOT/"Sources/CMiaiProjection/vendor"), "Mikiri source drift"
    with raises(FileExistsError, "projector dirty output"):
        generate(Path(os.environ["MIAI_NATIVE"]), out)
def sign_tool(folder):
    # Redirect the whole key directory at compile time. The actual signing CLI
    # is never invoked with real key material during these tests.
    text = (ROOT/"scripts/sign.swift").read_text()
    needle = "FileManager.default.homeDirectoryForCurrentUser"
    if text.count(needle) != 1:
        raise RuntimeError("Unable to isolate key path")
    path = folder/"sign.swift"
    path.write_text(text.replace(needle, "URL(fileURLWithPath: FileManager.default.currentDirectoryPath)"))
    subprocess.run(["swiftc", str(path), "-o", str(folder/"sign")], check=True, cwd=folder)


def signing(folder):
    def run(*cmd, code=0):
        p = subprocess.run([folder/"sign", *cmd], cwd=folder, capture_output=True, timeout=12)
        if p.returncode not in (0, 1):
            raise RuntimeError("Signing CLI process failed")
        assert p.returncode == code, f"signing tool {cmd[0]} expected {code}, returned {p.returncode}"
        return p.stdout.strip()
    key = folder/".config/miaicoreml/catalog-v1.ed25519"
    source = folder/"input"
    output = folder/"sig"
    run("public-key", code=1)
    pub = run("generate")
    assert len(base64.b64decode(pub, validate=True)) == 32, "public key output format"
    assert (key.stat().st_mode & 0o777) == 0o600 and (key.parent.stat().st_mode & 0o777) == 0o700, "permissions"
    run("generate", code=1)
    assert pub == run("public-key"), "replaced signing key"
    for target in (key, key.parent):
        saved = target.stat().st_mode & 0o777
        target.chmod(saved | 0o044)
        run("public-key", code=1)
        target.chmod(saved)
    alias = folder/"copy"
    os.link(key, alias)
    run("public-key", code=1)
    alias.unlink()
    key.rename(alias)
    key.symlink_to(alias)
    run("public-key", code=1)
    key.unlink()
    alias.rename(key)
    catalog = json.loads((DISTRIBUTION/"catalog.json").read_text())
    for patchset in ({"schema": 2}, {"revision": 0}, {"models": []}):
        source.write_text(json.dumps(catalog | patchset))
        run("sign", source, output, code=1)
        assert not output.exists(), "signed malformed catalog"
    source.write_bytes((DISTRIBUTION/"catalog.json").read_bytes())
    run("other", source, output, code=1)
    run("sign", source, output)
    sig = output.read_bytes()
    assert len(base64.b64decode(sig.strip(), validate=True)) == 64, "signature format"
    run("sign", source, output, code=1)
    assert output.read_bytes() == sig, "replaced signature"
    script = folder/"verify.swift"
    script.write_text("""
import CryptoKit
import Foundation
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: CommandLine.arguments[1])!)
let payload = try Data(contentsOf: URL(fileURLWithPath: "input"))
let sig = Data(base64Encoded: CommandLine.arguments[2])!
print(key.isValidSignature(sig, for: payload), key.isValidSignature(sig, for: payload + Data([10])))
""")
    checked = subprocess.check_output(["swift", script, pub, sig.strip()], cwd=folder)
    assert checked.strip() == b"true false", "catalog bytes/signature mismatch"


def attribution(folder):
    from release_io import valid_source_url
    for host in ("github.com", "riichi.miai.moe"):
        root = "https://" + host + "/"
        assert valid_source_url(root), "trusted origin"
        assert valid_source_url(root + "a" * (512 - len(root))), "512-byte boundary"
        for bad in (root + "?q=x", root + "?", root + "#", root + "#user", root + "a" * (513 - len(root)),
                    "https://" + host + ".example", "https://name@" + host, "https://" + host + ":443",
                    "http://" + host, "https://\t" + host, "//" + host, "https://[invalid", None, 0):
            assert not valid_source_url(bad), "untrusted attribution link"


def conversion_date(folder):
    import pack
    from coremltools.proto import Model_pb2
    # Repacking a later conversion must reproduce the original release, not
    # accept arbitrary model changes by updating the trusted digest.
    package = folder/"Model.mlpackage"
    shutil.copytree(MODELS/"Miai3P.mlpackage", package)
    spec = package/"Data/com.apple.CoreML/model.mlmodel"
    model = Model_pb2.Model.FromString(spec.read_bytes())
    key = "com.github.apple.coremltools.conversion_date"
    model.description.metadata.userDefined[key] = "2031-05-19"
    spec.write_bytes(model.SerializeToString(deterministic=True))
    metadata = pack.normalize(package)
    assert metadata[key] == "2026-12-30", "unexpected reference conversion date"
    assert pack.program_digest(package) == cp.RELEASE["normalizedProgramSHA256"]["3p"], "program drift"
    model.description.metadata.userDefined["miai.unverified"] = "extra field"
    spec.write_bytes(model.SerializeToString(deterministic=True))
    pack.normalize(package)
    assert pack.program_digest(package) != cp.RELEASE["normalizedProgramSHA256"]["3p"], "metadata bypass"


def bad_package(folder):
    import pack
    from coremltools.proto import Model_pb2
    models = folder/"source"
    package = models/"Miai3P.mlpackage"
    output = folder/"bad"
    shutil.copytree(MODELS/package.name, package)
    with raises(ValueError, "nonpositive revision", "positive catalog"):
        pack.pack(models, output, 0, False)
    with raises(ValueError, "symlink directory", "model directory"):
        link = folder/"linked"
        link.symlink_to(package)
        pack.check_package(link)
    weight = package/"Data/com.apple.CoreML/weights/weight.bin"
    hold = folder/"hold"
    weight.rename(hold)
    with raises(ValueError, "missing file", "Incomplete model"):
        pack.check_package(package)
    weight.symlink_to(hold)
    with raises(ValueError, "symlink file", "symlinks"):
        pack.check_package(package)
    weight.unlink()
    weight.touch()
    with raises(ValueError, "empty weights", "Unexpected model"):
        pack.check_package(package)
    weight.unlink()
    hold.rename(weight)
    extra = package/"unrelated.txt"
    extra.write_bytes(b"exclude")
    with raises(ValueError, "stray file", "Unexpected model"):
        pack.check_package(package)
    extra.unlink()
    spec = package/"Data/com.apple.CoreML/model.mlmodel"
    base = spec.read_bytes()
    for key, val in (("version", "2614"), ("miai.variant", "4p"), ("miai.precision", "other"),
                     ("miai.sha256", "invalid"), ("miai.contract", "2"), ("miai.encoding", "unknown"),
                     ("linear", "")):
        model = Model_pb2.Model.FromString(base)
        meta = model.description.metadata
        if key == "linear":
            block = next(iter(model.mlProgram.functions["main"].block_specializations.values()))
            next(op for op in block.operations if op.type == "linear").type = "other"
        elif key == "version":
            meta.versionString = val
        else:
            meta.userDefined[key] = val
        spec.write_bytes(model.SerializeToString(deterministic=True))
        reason = "program precision" if key in ("version", "linear") else "identity mismatch"
        with raises(ValueError, key, reason):
            pack.pack(models, output, 2, False)
        clean(folder)
        assert not output.exists(), f"published invalid {key}"
    spec.write_bytes(base)
    with weight.open("r+b") as f:
        f.seek(32)
        f.write(b"tampered")
    with raises((ValueError, FileNotFoundError), "wrong weights", "Unverified converted program"):
        pack.pack(models, output, 2, False)
    clean(folder)


def distribution(folder):
    import pack
    output = folder/"out"
    real = subprocess.run
    signing = []
    # Intercept external signer for packaging only. Exercise the real signer
    # independently above with ephemeral keys in a disposable directory.
    def intercept(cmd, **kwargs):
        if cmd[0] == "/usr/bin/aa":
            return real(cmd, **kwargs)
        assert [str(x) for x in cmd[:3]] == ["swift", str(ROOT/"scripts/sign.swift"), "sign"], "sign command"
        assert cmd[3].name == "catalog.json" and cmd[4].name == "v1.sig" and kwargs["check"], "sign args"
        signing.append(cmd[3].read_bytes())
        cmd[4].write_bytes(b"disposable-test-signature\n")

    with patch.object(subprocess, "run", intercept):
        pack.pack(MODELS, output, 2, True)
    expected = (DISTRIBUTION/"catalog.json").read_bytes()
    assert signing == [expected], "signed wrong catalog or signer skipped"
    assert (output/"catalog.json").read_bytes() == expected, "canonical three-model snapshot"
    assert {p.name for p in output.iterdir()} == {p.name for p in DISTRIBUTION.iterdir()}, "release file list"
    sums = {}
    for line in (output/"SHA256SUMS").read_text().splitlines():
        checksum, name = line.split("  ")
        assert name not in sums, "duplicate checksum"
        sums[name] = checksum
    assert set(sums) == {p.name for p in output.iterdir()} - {"SHA256SUMS"}, "checksums inventory"
    for filename, checksum in sums.items():
        raw = (output/filename).read_bytes()
        assert hashlib.sha256(raw).hexdigest() == checksum, f"checksum {filename}"
        if filename != "v1.sig":
            assert raw == (DISTRIBUTION/filename).read_bytes(), f"reference asset {filename}"
    clean(folder)


def metadata(folder):
    import pack
    output = folder/"models"
    pack.pack(MODELS, output, 3, False)
    snapshot = json.loads((DISTRIBUTION/"catalog.json").read_bytes())
    snapshot["revision"] = 3
    for item in snapshot["models"]:
        item.update(displayName="Miai " + item["modelID"], players={"3p": 3, "4p": 4, "4p-H": 4}[item["variant"]],
                    source={"name": "Miai Mahjong by nanomena",
                            "url": "https://github.com/nanomena/mikiri/releases/tag/v2613"})
        assert (output/item["filename"]).read_bytes() == (DISTRIBUTION/item["filename"]).read_bytes(), "changed weights"
    expected = (json.dumps(snapshot, indent=2, sort_keys=True) + "\n").encode()
    assert (output/"catalog.json").read_bytes() == expected, "catalog does not describe original weights"
    clean(folder)


TESTS = {f.__name__: f for f in (metadata, staging, fetching, weights, projector, signing, attribution, conversion_date, bad_package, distribution)}
if __name__ == "__main__":
    for name in sys.argv[1:]:
        with TemporaryDirectory(dir=ROOT) as tmp:
            folder = Path(tmp)
            if name == "signing":
                sign_tool(folder)
            print("CHECK_STARTED", name, flush=True)
            TESTS[name](folder)
            print("CHECK_PASSED", name, flush=True)
