"""Fetch the composer's build inputs by pinned revision and check each against its hash."""

import base64
import configparser
import contextlib
import gzip
import hashlib
import os
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOST = "https://android.googlesource.com/"
REVISION = "[0-9a-f]{40}"
SHA256 = "[0-9a-f]{64}"
TREE_HASHES = (hashlib.sha1, hashlib.sha256)
# Each kind of input: its digests, then where it comes from.
KINDS = {
    "trees": ([REVISION, SHA256], rf"[\w./-]+/\+archive/{REVISION}(/[\w.+/-]+)?\.tar\.gz"),
    "files": ([SHA256], rf"[\w./-]+/\+/{REVISION}/[\w.+/-]+\?format=TEXT"),
}
# The CI build's manifest syncs from this host with four connections (sync-j).
CONNECTION_LIMIT = 4
CONNECTIONS = threading.BoundedSemaphore(CONNECTION_LIMIT)
PROXY_REFUSED = threading.Event()
# What one run may write before the hash checks. The pinned inputs are 2.75 GB of archives and
# 8.66 GB of tar data.
DOWNLOAD_LIMIT = 4 * 2**30
UNPACK_LIMIT = 12 * 2**30


def load(path=HERE / "inputs.ini"):
    config = configparser.ConfigParser(interpolation=None)
    config.optionxform = str
    with path.open() as f:
        config.read_file(f)
    if set(config.sections()) != {"stock", "patched", *KINDS}:
        raise ValueError(f"expected stock, patched, trees and files sections in {path}")
    pins = {"stock": dict(config["stock"])}
    if set(pins["stock"]) != {"apex", "service"} or not all(
            re.fullmatch(SHA256, value) for value in pins["stock"].values()):
        raise ValueError(f"expected the stock apex and service SHA-256 in {path}")
    pins["patched"] = {patches: tuple(value.split()) for patches, value in config["patched"].items()}
    for patches, built in pins["patched"].items():
        if not re.fullmatch(rf"{SHA256}(\+{SHA256})*", patches) or len(built) != 2 or not all(
                re.fullmatch(SHA256, value) for value in built):
            raise ValueError(f"expected patches = apex service, all SHA-256, in {path}")
    names = []
    for kind, (digests, location) in KINDS.items():
        pins[kind] = {}
        for name, value in config[kind].items():
            pin = value.split()
            parts = name.split("/")
            if (len(pin) != len(digests) + 1 or not all(map(re.fullmatch, digests, pin))
                    or not pin[-1].startswith(HOST)
                    or not re.fullmatch(location, pin[-1].removeprefix(HOST))
                    or any(p in ("", ".", "..") or not re.fullmatch(r"[\w.+@-]+", p) for p in parts)):
                raise ValueError(f"missing or invalid pin for {name} in {path}")
            # An archive of a subdirectory, or a single file, must land under the same name.
            inside = re.split(rf"/\+(?:archive)?/{REVISION}", pin[-1])[1]
            inside = inside.removesuffix(".tar.gz").removesuffix("?format=TEXT")
            if not name.endswith(inside):
                raise ValueError(f"pin {name} does not match its URL in {path}")
            pins[kind][name] = tuple(pin)
            names.append(name)
    # A pin inside another tree would change that tree's hash.
    for name in names:
        if any(other != name and (other + "/").startswith(name + "/") for other in names):
            raise ValueError(f"pinned path {name} contains another pin")
    return pins


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for data in iter(lambda: f.read(1024 * 1024), b""):
            h.update(data)
    return h.hexdigest()


def tree_ids(path):
    """The git tree ID of a directory with SHA-1 and with SHA-256, from one read of its files.

    Both cover blobs, executable bits and symlinks, as git hashes them in a repository of either
    object format. An empty directory has none.
    """
    def blob(size):
        return [new(b"blob %d\0" % size) for new in TREE_HASHES]

    entries = []
    with os.scandir(path) as children:
        for child in children:
            mode = child.stat(follow_symlinks=False).st_mode
            if stat.S_ISDIR(mode):
                found = tree_ids(child.path)
                if found:
                    entries.append((child.name.encode() + b"/", b"40000", found))
                continue
            if stat.S_ISLNK(mode):
                data = os.fsencode(os.readlink(child.path))
                hashes = blob(len(data))
                for h in hashes:
                    h.update(data)
            elif stat.S_ISREG(mode):
                hashes = blob(child.stat(follow_symlinks=False).st_size)
                with open(child.path, "rb") as f:
                    for data in iter(lambda: f.read(1024 * 1024), b""):
                        for h in hashes:
                            h.update(data)
            else:
                raise ValueError(f"unexpected file type: {child.path}")
            kind = b"120000" if stat.S_ISLNK(mode) else b"100755" if mode & 0o100 else b"100644"
            entries.append((child.name.encode(), kind, [h.digest() for h in hashes]))
    if not entries:
        return None
    found = []
    for i, new in enumerate(TREE_HASHES):
        # Git orders a directory as if its name ended in a slash.
        body = b"".join(kind + b" " + name.rstrip(b"/") + b"\0" + hashes[i]
                        for name, kind, hashes in sorted(entries))
        found.append(new(b"tree %d\0" % len(body) + body).digest())
    return found


class Budget:
    """Bytes a run may still write before anything has passed its hash check."""

    def __init__(self, name, limit):
        self.name, self.limit, self.used, self.lock = name, limit, 0, threading.Lock()

    def spend(self, size):
        with self.lock:
            self.used += size
            if self.used > self.limit:
                raise ValueError(f"the composer inputs passed {self.name}, {self.limit / 2**30:g} GiB for one run\n"
                                 "The pinned inputs are far smaller, so the server or a proxy sent something else. "
                                 "If you moved the pins to larger inputs, raise the limit in inputs.py.")


def budgets():
    return Budget("DOWNLOAD_LIMIT", DOWNLOAD_LIMIT), Budget("UNPACK_LIMIT", UNPACK_LIMIT)


def curl(command, output, budget):
    """Run curl and stop it once the run has downloaded too much.

    curl's own --max-filesize ignores a transfer of unknown length before version 8.4.
    """
    seen, errors = 0, None
    with subprocess.Popen(command, stderr=subprocess.PIPE, text=True) as process:
        try:
            while errors is None:
                try:
                    _, errors = process.communicate(timeout=0.2)
                except subprocess.TimeoutExpired:
                    pass
                size = output.stat().st_size if output.exists() else 0
                budget.spend(size - seen)
                seen = size
        except BaseException:
            process.kill()
            raise
    if process.returncode:
        budget.spend(-seen)
    return process.returncode, errors


def download(url, output, budget):
    command = ["curl", "-fLsS", "--proto", "=https", "--retry", "3", "-o", str(output), url]
    with CONNECTIONS:
        # curl's messages are kept apart so that parallel downloads cannot interleave them.
        code, errors = curl(command, output, budget)
        if code and any(k.lower() in ("https_proxy", "all_proxy") for k in os.environ):
            if not PROXY_REFUSED.is_set():
                PROXY_REFUSED.set()
                print("Download failed. Retrying without the proxy.", flush=True)
            code, errors = curl([*command, "--noproxy", "*"], output, budget)
    if code:
        raise ValueError(f"cannot download {url}\n{errors.strip()}")


def unpack(archive, directory, budget):
    """Unpack a .tar.gz with GNU tar, which sees no more than the budget allows."""
    # As root, tar would keep set-user-ID and world-writable modes. A tree ID ignores them.
    command = ["tar", "--no-same-owner", "--no-same-permissions", "-xf", "-", "-C", str(directory)]
    unpacked = 0
    with subprocess.Popen(command, stdin=subprocess.PIPE) as tar:
        try:
            with gzip.open(archive) as stream:
                for data in iter(lambda: stream.read(1024 * 1024), b""):
                    unpacked += len(data)
                    budget.spend(len(data))
                    tar.stdin.write(data)
        except BrokenPipeError:
            # tar stops at the end mark, or at an error it reports itself.
            pass
        except (EOFError, zlib.error, gzip.BadGzipFile) as error:
            tar.kill()
            raise ValueError(f"damaged archive: {error}") from error
        except BaseException:
            tar.kill()
            raise
        finally:
            # Closing writes what is still buffered, which fails again if tar is gone.
            with contextlib.suppress(BrokenPipeError):
                tar.stdin.close()
    if tar.returncode:
        raise subprocess.CalledProcessError(tar.returncode, command)
    # A sparse file can claim any size in a few bytes. Hashing it would never end.
    if sum(os.lstat(os.path.join(folder, name)).st_size
           for folder, _, names in os.walk(directory) for name in names) > unpacked:
        raise ValueError("the archive unpacks to files larger than itself")


def install_checked(path, unpacked, name, actual, expected):
    """Move a new input into the cache if its digests match. Refuse it otherwise, cached or new."""
    if actual != expected:
        raise ValueError(f"{name} mismatch for {path}\nexpected {' '.join(expected)}\n"
                         f"received {' '.join(actual) or 'an empty directory'}")
    if unpacked:
        path.parent.mkdir(parents=True, exist_ok=True)
        unpacked.rename(path)


def fetch_tree(root, name, *pin, limits=None):
    """Unpack an archive beside the cache and move it in only once its tree IDs match."""
    path, (*expected, url) = root / name, pin

    def ids(directory):
        return [digest.hex() for digest in tree_ids(directory) or ()]

    if path.exists():
        return install_checked(path, None, "git tree", ids(path), expected)
    downloads, unpacks = limits or budgets()
    print(f"Downloading {url}", flush=True)
    (root / ".tmp").mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root / ".tmp") as tmp:
        archive, unpacked = Path(tmp, "archive.tar.gz"), Path(tmp, "tree")
        download(url, archive, downloads)
        unpacked.mkdir()
        unpack(archive, unpacked, unpacks)
        install_checked(path, unpacked, "git tree", ids(unpacked), expected)


def fetch_file(root, name, *pin, limits=None):
    path, (expected, url) = root / name, pin
    if path.exists():
        return install_checked(path, None, "SHA-256", [sha256(path)], [expected])
    downloads, _ = limits or budgets()
    print(f"Downloading {url}", flush=True)
    (root / ".tmp").mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root / ".tmp") as tmp:
        encoded, decoded = Path(tmp, "base64"), Path(tmp, "file")
        download(url, encoded, downloads)
        decoded.write_bytes(base64.b64decode(encoded.read_bytes(), validate=True))
        decoded.chmod(0o755 if "/bin/" in name else 0o644)
        install_checked(path, decoded, "SHA-256", [sha256(decoded)], [expected])


def refuse_unpinned(root, pins):
    """Refuse anything beside the pinned inputs.

    A build tree links whole top folders. It would read an Android.bp or load a library that
    no pin covers.
    """
    names = {*pins["trees"], *pins["files"]}
    above = {"/".join(name.split("/")[:depth]) for name in names for depth in range(name.count("/") + 1)}
    for folder in sorted(above):
        for path in sorted((root / folder).iterdir()):
            name = path.relative_to(root).as_posix()
            if name not in names | above or path.is_symlink():
                raise ValueError(f"unpinned entry in the input cache: {path}")


def fetch(root, pins, jobs=4):
    """Bring every pinned input below root and check all of them, cached or new.

    A cached input that fails its check is never replaced. Look at it before removing it.
    The caller keeps other runs out of the cache.
    """
    root.mkdir(parents=True, exist_ok=True)
    # Downloads of a run that was killed.
    shutil.rmtree(root / ".tmp", ignore_errors=True)
    work = [(fetch_tree, name, *pin) for name, pin in pins["trees"].items()]
    work += [(fetch_file, name, *pin) for name, pin in pins["files"].items()]
    missing = sum(not (root / name).exists() for _, name, *_ in work)
    if missing:
        print(f"Fetching {missing} of {len(work)} composer inputs over at most {CONNECTION_LIMIT} connections. "
              "All of them are about 2.7 GB to download and 8 GB on disk.", flush=True)
    limits = budgets()
    with ThreadPoolExecutor(jobs) as pool:
        list(pool.map(lambda item: item[0](root, *item[1:], limits=limits), work))
    shutil.rmtree(root / ".tmp", ignore_errors=True)
    refuse_unpinned(root, pins)
