#!/usr/bin/env python3
"""Convert an older development image folder's super.img in place."""

import argparse
import hashlib
import os
import stat
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

MAGIC = bytes.fromhex("3aff26ed")
BUFFER = 1024 * 1024


def read(source, size):
    data = source.read(size)
    if len(data) != size:
        raise ValueError("truncated Android sparse image")
    return data


def expanded(source):
    """Stream lpmake's Android sparse format, including holes as zero bytes."""
    source.seek(0)
    magic, major, _, header, chunk, block, blocks, count, checksum = struct.unpack("<4s4H4I", read(source, 28))
    if magic != MAGIC:
        raise ValueError("super.img is not Android sparse. A raw image needs no conversion.")
    if major != 1 or header < 28 or chunk < 12 or not block or block % 4:
        raise ValueError("invalid sparse image header")
    read(source, header - 28)
    remaining = blocks * block
    crc = 0
    for _ in range(count):
        kind, _, length, total = struct.unpack("<2H2I", read(source, chunk)[:12])
        size = length * block
        payload = {0xCAC1: size, 0xCAC2: 4, 0xCAC3: 0, 0xCAC4: 4}.get(kind)
        if payload is None or total != chunk + payload or size > remaining:
            raise ValueError("invalid sparse chunk")
        if kind == 0xCAC4:
            if size or read(source, 4) != struct.pack("<I", crc):
                raise ValueError("invalid sparse checksum")
            continue
        remaining -= size
        fill = read(source, 4) if kind == 0xCAC2 else bytes(4)
        while size:
            take = min(size, BUFFER)
            data = read(source, take) if kind == 0xCAC1 else fill * (take // 4)
            crc = zlib.crc32(data, crc)
            yield data
            size -= take
    if remaining or source.read(1):
        raise ValueError("sparse chunks do not match the declared image size")
    if checksum and checksum != crc:
        raise ValueError("invalid sparse image checksum")


def check_raw(source, raw):
    raw.seek(0)
    for data in expanded(source):
        if raw.read(len(data)) != data:
            raise ValueError("raw super.img differs from the expanded original")
    if raw.read(1):
        raise ValueError("raw super.img has trailing data")
    raw.seek(4096)
    if raw.read(4) != b"gDla":
        raise ValueError("missing liblp geometry in super.img")


def convert(folder):
    path = folder / "super.img"
    if (folder / "installed.json").exists() or (folder / "manifest.json").exists():
        raise ValueError("use an unpacked development folder, never an installed or signed package")
    before = path.lstat()
    if not stat.S_ISREG(before.st_mode) or before.st_nlink != 1:
        raise ValueError("super.img must be a regular file with no other links")
    subprocess.run([Path(__file__).resolve().parents[1] / "verify-images.sh", folder], check=True)
    with tempfile.TemporaryDirectory(dir=folder, prefix=".raw-super-") as work:
        staged = Path(work) / "super.img"
        with path.open("rb") as source, staged.open("xb+") as raw:
            digest = hashlib.sha256()
            for data in expanded(source):
                digest.update(data)
                if data.count(0) == len(data):
                    raw.seek(len(data), os.SEEK_CUR)
                else:
                    raw.write(data)
            raw.truncate()
            raw.flush()
            os.fsync(raw.fileno())
            check_raw(source, raw)
        after = path.lstat()
        if (not os.path.samestat(before, after) or before.st_mtime_ns != after.st_mtime_ns
                or before.st_size != after.st_size):
            raise ValueError("super.img changed during conversion")
        staged.chmod(stat.S_IMODE(before.st_mode))
        staged.replace(path)
    return digest.hexdigest()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="development image folder")
    try:
        print(f"{convert(parser.parse_args().folder)}  super.img")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"raw_super: {error}")
