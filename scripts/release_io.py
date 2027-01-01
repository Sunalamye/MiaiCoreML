"""Keep generation private until a complete new directory can be published."""
import ctypes
from contextlib import contextmanager
import os
from pathlib import Path
import signal
import sys
from tempfile import TemporaryDirectory
from urllib.parse import urlsplit


def valid_source_url(value):
    """Attribution link only. Download URLs are checked independently."""
    if not isinstance(value, str) or len(value.encode()) > 512 or not value.startswith("https://"):
        return False
    if any(c in value for c in ("?", "#", "\t", "\n", "\r")):
        return False
    try:
        return urlsplit(value).netloc in ("github.com", "riichi.miai.moe")
    except ValueError:
        return False


def publish(source, destination):
    # os.rename() may replace an empty directory created during conversion.
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        rename = libc.renamex_np
        args = (os.fsencode(source), os.fsencode(destination), 0x00000004)  # RENAME_EXCL
    elif sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        rename = libc.renameat2
        args = (-100, os.fsencode(source), -100, os.fsencode(destination), 1)  # AT_FDCWD, RENAME_NOREPLACE
    else:
        raise OSError("Exclusive directory rename is required")
    if rename(*args) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))


@contextmanager
def staged_directory(destination):
    destination = Path(destination).absolute()
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)

    def stop(number, _frame):
        raise SystemExit(128 + number)

    previous = {n: signal.signal(n, stop) for n in (signal.SIGINT, signal.SIGTERM)}
    try:
        with TemporaryDirectory(prefix=".miai-build-", dir=destination.parent) as temporary:
            output = Path(temporary)/"output"
            output.mkdir()
            yield output
            publish(output, destination)
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)
