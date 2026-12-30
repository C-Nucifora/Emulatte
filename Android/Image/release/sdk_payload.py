"""Compare the files named by the SDK agreement with the pinned Android target files."""

from collections import Counter
import gzip
import hashlib
from io import BytesIO
import os
import re
import stat
from xml.etree.ElementTree import ParseError
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

from notice_index import SDK, index

REMOVED = "/system_ext/priv-app/ThreadNetworkDemoApp/ThreadNetworkDemoApp.apk"
APP = re.compile(r"/(?:product|system_ext)/(?:priv-)?app/[^/]+/[^/]+\.apk")
WINDOW = re.compile(r"/system_ext/framework/(?:androidx\.window\.(?:extensions|sidecar)\.jar|"
                    r"oat/arm64/androidx\.window\.(?:extensions|sidecar)\.(?:odex|vdex))")
JNI = re.compile(r"/product/(?:priv-)?app/[^/]+/lib/arm64/[^/]+\.so")
LIBRARY = re.compile(r"/product/lib64/[\w.+-]+\.so")
SIGNATURE = re.compile(r"META-INF/(?:MANIFEST\.MF|[^/]+\.(?:SF|RSA|EC|DSA))")


def safe(name):
    return "\\" not in name and "\0" not in name and not {"", ".", ".."}.intersection(name.split("/"))


def apk_names(apk):
    seen = set()
    for entry in apk.infolist():
        name = entry.filename
        if name != entry.orig_filename or not safe(name.removesuffix("/")):
            raise ValueError(f"unsafe APK entry {entry.orig_filename!r}")
        expected = stat.S_IFDIR if entry.is_dir() else stat.S_IFREG
        if stat.S_IFMT(entry.external_attr >> 16) not in (0, expected):
            raise ValueError(f"expected a regular APK file or directory: {name}")
        if name in seen:
            raise ValueError(f"duplicate APK entry {name}")
        seen.add(name)
    return {name for name in seen if not SIGNATURE.fullmatch(name)}


def compare_apk(stock, installed):
    """Signing can change the ZIP layout and signatures. Compare every other entry, including dex."""
    with ZipFile(BytesIO(stock)) as before, ZipFile(BytesIO(installed)) as after:
        original, current = apk_names(before), apk_names(after)
        if original != current:
            missing, added = sorted(original - current), sorted(current - original)
            raise ValueError(f"APK entries differ: missing {missing}, added {added}")
        if not original:
            raise ValueError("no non-signature APK entries")
        for name in sorted(original):
            if before.getinfo(name).file_size != after.getinfo(name).file_size:
                raise ValueError(f"APK entry differs: {name}")
            with before.open(name) as left, after.open(name) as right:
                while block := left.read(1024 * 1024):
                    if block != right.read(len(block)):
                        raise ValueError(f"APK entry differs: {name}")
                if right.read(1):
                    raise ValueError(f"APK entry differs: {name}")
        return len(original)


def installed_path(fs, name, kind):
    """Check each parent before descending. Guest links may name absolute paths on the host."""
    path = fs
    try:
        for part in name[1:].split("/"):
            if not stat.S_ISDIR(path.lstat().st_mode):
                raise ValueError(f"symlink or non-directory in {name}")
            path = path / part
        mode = path.lstat().st_mode
    except FileNotFoundError:
        if kind == "absent":
            return None
        raise ValueError(f"missing installed path {name}") from None
    if kind == "absent":
        raise ValueError(f"expected {name} to be absent")
    if kind == "links" and not stat.S_ISLNK(mode):
        raise ValueError(f"expected an installed symlink at {name}")
    if kind == "files" and not stat.S_ISREG(mode):
        raise ValueError(f"expected a regular installed file at {name}")
    return path


def stock_bytes(archive, counts, name, kind="files"):
    _, partition, rest = name.split("/", 2)
    member = f"{partition.upper()}/{rest}"
    if counts[member] != 1:
        raise ValueError(f"expected one {member} in target files, found {counts[member]}")
    entry = archive.getinfo(member)
    mode = stat.S_IFMT(entry.external_attr >> 16)
    # Some ZIP writers store permissions without the regular file type.
    expected = (stat.S_IFLNK,) if kind == "links" else (0, stat.S_IFREG)
    if entry.orig_filename != member or mode not in expected or not entry.file_size:
        raise ValueError(f"unexpected type or empty file in target files: {member}")
    return archive.read(entry)


def stock_paths(archive, counts):
    """Check the release against the original references, even if the count stayed the same."""
    stock = set()
    for partition in ("product", "system_ext"):
        name = f"/{partition}/etc/NOTICE.xml.gz"
        data = stock_bytes(archive, counts, name)
        try:
            _, indexed, _ = index(gzip.decompress(data))
        except (ParseError, OSError, ValueError, EOFError, ZlibError) as error:
            raise ValueError(f"cannot read stock {name}: {error}") from error
        stock.update(path for path, ids in indexed.items() if SDK in ids)
    return stock


def paths(partitions, stock):
    found = {}
    for partition, info in partitions.items():
        for kind, names in info["sdkAgreement"].items():
            for name in names:
                if not name.startswith(f"/{partition}/") or not safe(name[1:]):
                    raise ValueError(f"unsafe SDK path in {partition}: {name!r}")
                if name in found:
                    raise ValueError(f"duplicate SDK path: {name}")
                if name == REMOVED:
                    expected = "absent"
                elif APP.fullmatch(name) or WINDOW.fullmatch(name):
                    expected = "files"
                elif JNI.fullmatch(name):
                    expected = "links"
                else:
                    raise ValueError(f"unexpected SDK path: {name}")
                if kind != expected:
                    raise ValueError(f"expected {name} in {expected}, found it in {kind}")
                found[name] = kind
    if not found:
        raise ValueError("no SDK agreement paths")
    if stock != found.keys():
        missing, extra = sorted(stock - found.keys()), sorted(found.keys() - stock)
        raise ValueError(f"SDK paths differ: missing {missing}, unexpected {extra}")
    return found


def check(fs, archive, partitions):
    """Return hashes by Android path. For a link, hash the regular JNI library it names."""
    result = {"files": {}, "links": {}, "absent": {}}
    with ZipFile(archive) as source:
        counts = Counter(source.namelist())
        for name, kind in paths(partitions, stock_paths(source, counts)).items():
            path = installed_path(fs, name, kind)
            stock = stock_bytes(source, counts, name, kind)
            details = result[kind][name] = {}
            if kind == "links":
                target = os.readlink(path)
                if stock != os.fsencode(target) or not LIBRARY.fullmatch(target):
                    raise ValueError(f"unsafe or changed JNI link {name}: stock {stock!r}, installed {target!r}")
                details["target"] = target
                path = installed_path(fs, target, "files")
                stock = stock_bytes(source, counts, target)
            details["stockSha256"] = hashlib.sha256(stock).hexdigest()
            if kind == "absent":
                continue
            installed = path.read_bytes()
            details["installedSha256"] = hashlib.sha256(installed).hexdigest()
            if name.endswith(".apk"):
                try:
                    details["nonSignatureEntries"] = compare_apk(stock, installed)
                except (BadZipFile, EOFError, RuntimeError, ValueError, ZlibError) as error:
                    raise ValueError(f"{name}: {error}") from error
            elif stock != installed:
                raise ValueError(f"{details.get('target', name)} differs from target files")
    return result
