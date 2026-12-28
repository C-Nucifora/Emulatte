#!/usr/bin/env -S python3 -B
"""Compare all three Linux kernels, kernel modules and U-Boot to the pinned Android builds offline."""

import argparse
from collections import Counter
import gzip
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import compare
import images
import remix
import virtualization

DLKM = ("system_dlkm", "vendor_dlkm")
RAMDISK = "VENDOR_BOOT/RAMDISK/"
IMAGES = {f"{part}.img" for part in (*images.CHAINS, "vendor_boot", "super", "vbmeta", "userdata")}


def check_images(folder):
    paths = list(folder.glob("*.img"))
    if {path.name for path in paths} != IMAGES:
        raise ValueError("expected the nine release images")
    for path in paths:
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"expected a nonempty regular image: {path.name}")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def configuration(kernel):
    """The arm64 Image carries a gzipped copy of the generated .config."""
    start, end = b"IKCFG_ST", b"IKCFG_ED"
    if kernel.count(start) != 1 or kernel.count(end) != 1:
        raise ValueError("expected one embedded kernel configuration")
    data = kernel[kernel.index(start) + len(start):kernel.index(end)]
    if not data.startswith(b"\x1f\x8b"):
        raise ValueError("missing compressed kernel configuration")
    config = gzip.decompress(data)
    if not config.strip():
        raise ValueError("empty kernel configuration")
    return config


def add(modules, name, digest):
    if name in modules:
        raise ValueError(f"duplicate module path: {name}")
    modules[name] = digest


def original(archive):
    modules = {}
    with ZipFile(archive) as source:
        for name in ("BOOT/kernel", "META/kernel_configs.txt"):
            if source.namelist().count(name) != 1:
                raise ValueError(f"expected one {name} in target files")
        kernel = source.read("BOOT/kernel")
        config = source.read("META/kernel_configs.txt")
        for entry in source.infolist():
            name = entry.filename
            if not name.endswith(".ko"):
                continue
            if stat.S_ISLNK(entry.external_attr >> 16):
                raise ValueError(f"target module is a symlink: {name}")
            add(modules, name, sha256(source.read(entry)))
    for prefix in (RAMDISK, *(part.upper() + "/" for part in DLKM)):
        if not any(name.startswith(prefix) for name in modules):
            raise ValueError(f"no modules under {prefix} in target files")
    return sha256(kernel), sha256(config), modules


def installed(work, ramdisk):
    modules = {}
    for name, data in ramdisk:
        if name.endswith(".ko"):
            add(modules, RAMDISK + name.removeprefix("./"), sha256(data))
    for partition in DLKM:
        root = work / partition
        if root.is_symlink():
            raise ValueError(f"unexpected link for {partition}")
        for path, link in compare.entries(root):
            if not path.name.endswith(".ko"):
                continue
            if link:
                raise ValueError(f"installed module is a symlink: {path}")
            name = f"{partition.upper()}/{path.relative_to(root).as_posix()}"
            add(modules, name, remix.sha256(path))
    return modules


def check(archive, kernel, modules):
    expected, config, stock = original(archive)
    if sha256(kernel) != expected:
        raise ValueError("boot.img kernel differs from BOOT/kernel")
    if sha256(configuration(kernel)) != config:
        raise ValueError("embedded configuration differs from META/kernel_configs.txt")
    if stock != modules:
        missing = sorted(stock.keys() - modules.keys())
        extra = sorted(modules.keys() - stock.keys())
        changed = sorted(name for name in stock.keys() & modules.keys() if stock[name] != modules[name])
        raise ValueError(f"kernel modules differ: missing {missing}, added {extra}, changed {changed}")
    counts = Counter(name.partition("/")[0] for name in modules)
    return dict(kernelSha256=expected, configSha256=config, copiesByPartition=dict(sorted(counts.items())),
                distinctModuleHashes=len(set(modules.values())), modules=dict(sorted(modules.items())))


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path, help="folder holding the nine release images")
    parser.add_argument("--work", type=Path, help="release.py work directory, by default the release's parent")
    args = parser.parse_args(argv)
    folder = args.release.resolve(strict=True)
    work = (args.work or folder.parent).resolve(strict=True)
    if work.is_relative_to(compare.HERE.parents[2]):
        parser.error("choose a work directory outside the repository")
    build, target = remix.DEFAULT_BUILD, remix.DEFAULT_TARGET
    cache = work / "cache" / f"{build}-{target}"
    pins, _, name = remix.pins(argparse.Namespace(build=build, target=target, guest_only=False))
    archive = cache / name
    remix.fetch(archive, *pins[name], offline=True)
    check_images(folder)
    identity = compare.identity(folder)
    with tempfile.TemporaryDirectory(dir=work, prefix="kernel-") as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        compare.tools(cache, offline=True)
        scratch = Path(tmp)
        compare.verified_boot(folder, scratch)
        compare.unpack_boot(folder, scratch)
        for part in DLKM:
            compare.out("fsck.erofs", f"--extract={part}", f"lp/{part}_a.img")
        modules = installed(scratch, compare.ramdisk_files(scratch, strict=True))
        facts = check(archive, (scratch / "boot/kernel").read_bytes(), modules)
        facts["virtualization"] = virtualization.check(archive, scratch)
        os.chdir(work)
    if compare.identity(folder) != identity:
        raise ValueError("release images changed during the comparison")
    print(json.dumps(dict(kind="emulatte-image-kernel", format=1, identity=identity,
                          targetFiles=name, targetFilesSha256=pins[name][0], **facts), indent=2))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (BadZipFile, EOFError, ZlibError, OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"kernel: {error}")
