"""Fetch the composer's build inputs by pinned revision and check each against its hash."""

import base64
import configparser
import hashlib
import os
import re
import shutil
import stat
import subprocess
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOST = "https://android.googlesource.com/"
REVISION = "[0-9a-f]{40}"
KINDS = {
    "trees": (REVISION, rf"[\w./-]+/\+archive/{REVISION}(/[\w.+/-]+)?\.tar\.gz"),
    "files": ("[0-9a-f]{64}", rf"[\w./-]+/\+/{REVISION}/[\w.+/-]+\?format=TEXT"),
}
# The CI build's manifest syncs from this host with four connections (sync-j).
CONNECTION_LIMIT = 4
CONNECTIONS = threading.BoundedSemaphore(CONNECTION_LIMIT)
PROXY_REFUSED = threading.Event()


def load(path=HERE / "inputs.ini"):
    config = configparser.ConfigParser(interpolation=None)
    config.optionxform = str
    with path.open() as f:
        config.read_file(f)
    if set(config.sections()) != {"stock", *KINDS}:
        raise ValueError(f"expected stock, trees and files sections in {path}")
    pins = {"stock": dict(config["stock"])}
    if set(pins["stock"]) != {"apex", "service"} or not all(
            re.fullmatch("[0-9a-f]{64}", value) for value in pins["stock"].values()):
        raise ValueError(f"expected the stock apex and service SHA-256 in {path}")
    names = []
    for kind, (digest, location) in KINDS.items():
        pins[kind] = {}
        for name, value in config[kind].items():
            pin = value.split()
            parts = name.split("/")
            if (len(pin) != 2 or not re.fullmatch(digest, pin[0]) or not pin[1].startswith(HOST)
                    or not re.fullmatch(location, pin[1].removeprefix(HOST))
                    or any(p in ("", ".", "..") or not re.fullmatch(r"[\w.+@-]+", p) for p in parts)):
                raise ValueError(f"missing or invalid pin for {name} in {path}")
            # An archive of a subdirectory, or a single file, must land under the same name.
            inside = re.split(rf"/\+(?:archive)?/{REVISION}", pin[1])[1]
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


def tree_id(path):
    """The git tree ID of a directory: blobs, executable bits and symlinks, as git hashes them."""
    entries = []
    with os.scandir(path) as children:
        for child in children:
            mode = child.stat(follow_symlinks=False).st_mode
            if stat.S_ISDIR(mode):
                digest = tree_id(child.path)
                if digest:
                    entries.append((child.name.encode() + b"/", b"40000", digest))
                continue
            if stat.S_ISLNK(mode):
                data = os.fsencode(os.readlink(child.path))
                h = hashlib.sha1(b"blob %d\0" % len(data) + data)
            elif stat.S_ISREG(mode):
                h = hashlib.sha1(b"blob %d\0" % child.stat(follow_symlinks=False).st_size)
                with open(child.path, "rb") as f:
                    for data in iter(lambda: f.read(1024 * 1024), b""):
                        h.update(data)
            else:
                raise ValueError(f"unexpected file type: {child.path}")
            kind = b"120000" if stat.S_ISLNK(mode) else b"100755" if mode & 0o100 else b"100644"
            entries.append((child.name.encode(), kind, h.digest()))
    if not entries:
        return None
    # Git orders a directory as if its name ended in a slash.
    body = b"".join(kind + b" " + name.rstrip(b"/") + b"\0" + digest
                    for name, kind, digest in sorted(entries))
    return hashlib.sha1(b"tree %d\0" % len(body) + body).digest()


def download(url, output):
    command = ["curl", "-fLsS", "--proto", "=https", "--retry", "3", "-o", str(output), url]
    with CONNECTIONS:
        # curl's messages are kept apart so that parallel downloads cannot interleave them.
        result = subprocess.run(command, stderr=subprocess.PIPE, text=True)
        if result.returncode and any(k.lower() in ("https_proxy", "all_proxy") for k in os.environ):
            if not PROXY_REFUSED.is_set():
                PROXY_REFUSED.set()
                print("Download failed. Retrying without the proxy.", flush=True)
            result = subprocess.run([*command, "--noproxy", "*"], stderr=subprocess.PIPE, text=True)
    if result.returncode:
        raise ValueError(f"cannot download {url}\n{result.stderr.strip()}")


def fetch_tree(root, name, expected, url):
    """Unpack an archive beside the cache and move it in only once its tree ID matches."""
    path = root / name
    if path.exists():
        actual = tree_id(path)
    else:
        print(f"Downloading {url}", flush=True)
        (root / ".tmp").mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root / ".tmp") as tmp:
            archive, unpacked = Path(tmp, "archive.tar.gz"), Path(tmp, "tree")
            download(url, archive)
            unpacked.mkdir()
            # As root, tar would keep set-user-ID and world-writable modes. A tree ID ignores them.
            subprocess.run(["tar", "--no-same-owner", "--no-same-permissions", "-xzf", archive, "-C", unpacked],
                           check=True)
            actual = tree_id(unpacked)
            if actual and actual.hex() == expected:
                path.parent.mkdir(parents=True, exist_ok=True)
                unpacked.rename(path)
    if not actual or actual.hex() != expected:
        raise ValueError(f"git tree mismatch for {path}\nexpected {expected}\n"
                         f"received {actual.hex() if actual else 'an empty directory'}")


def fetch_file(root, name, expected, url):
    path = root / name
    if path.exists():
        actual = sha256(path)
    else:
        print(f"Downloading {url}", flush=True)
        (root / ".tmp").mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root / ".tmp") as tmp:
            encoded, decoded = Path(tmp, "base64"), Path(tmp, "file")
            download(url, encoded)
            decoded.write_bytes(base64.b64decode(encoded.read_bytes(), validate=True))
            decoded.chmod(0o755 if "/bin/" in name else 0o644)
            actual = sha256(decoded)
            if actual == expected:
                path.parent.mkdir(parents=True, exist_ok=True)
                decoded.rename(path)
    if actual != expected:
        raise ValueError(f"SHA-256 mismatch for {path}\nexpected {expected}\nreceived {actual}")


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
    with ThreadPoolExecutor(jobs) as pool:
        list(pool.map(lambda item: item[0](root, *item[1:]), work))
    shutil.rmtree(root / ".tmp", ignore_errors=True)
    refuse_unpinned(root, pins)
