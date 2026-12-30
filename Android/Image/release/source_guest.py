#!/usr/bin/env -S python3 -B
"""Compare the default cp4a player's installed guest binaries with m dist target files.

Run before release signing. This checks file equality only.
Use source_target.py separately for build identity and signing metadata.
"""

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import stat
import sys
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

# GuestService/Android.bp and Soong dd2b84ae (java/app.go, cc/library.go,
# filesystem/android_device.go). Both trees get the same signed APKs and
# stripped library. The app's lib/arm64 entry is an absolute device symlink.
OUTPUTS = (
    "priv-app/EmulatteGuestService/EmulatteGuestService.apk",
    "priv-app/EmulatteLogReader/EmulatteLogReader.apk",
    "lib64/libplayerguest_jni.so",
)
ERRORS = (BadZipFile, EOFError, OSError, RuntimeError, ValueError, ZlibError)


def sha256(stream):
    digest = hashlib.sha256()
    while block := stream.read(1024 * 1024):
        digest.update(block)
    return digest.hexdigest()


def compare(archive, entry, product_out, relative):
    if (entry.orig_filename != entry.filename or not entry.file_size
            or entry.external_attr & stat.FILE_ATTRIBUTE_DIRECTORY
            or stat.S_IFMT(entry.external_attr >> 16) not in (0, stat.S_IFREG)):
        raise ValueError("expected a nonempty regular ZIP entry")

    path = product_out
    for part in relative.split("/"):
        if not stat.S_ISDIR(path.lstat().st_mode):
            raise ValueError(f"symlink or non-directory at {path}")
        path = path / part
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or not info.st_size:
        raise ValueError(f"expected a nonempty regular file at {path}")
    if info.st_size != entry.file_size:
        raise ValueError(f"size differs from PRODUCT_OUT/{relative} ({entry.file_size} vs {info.st_size} bytes)")
    with path.open("rb") as installed, archive.open(entry) as packaged:
        return dict(productSha256=sha256(installed), targetFilesSha256=sha256(packaged))


def inspect(archive, product_out, blockers):
    """Read only the three guest entries. Report all mismatches in one run."""
    paths = {f"SYSTEM_EXT/{name}": f"system_ext/{name}" for name in OUTPUTS}
    counts = Counter(item.filename for item in archive.infolist() if item.filename in paths)
    files = {}
    for name, relative in paths.items():
        try:
            if counts[name] != 1:
                raise ValueError(f"expected one ZIP entry, found {counts[name]}")
            pair = compare(archive, archive.getinfo(name), product_out, relative)
            files[name] = pair
            if pair["productSha256"] != pair["targetFilesSha256"]:
                blockers.append(f"{name} differs from PRODUCT_OUT/{relative}")
        except ERRORS as error:
            blockers.append(f"{name}: {error}")
    return files


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="aosp_player_cf_arm64-target_files-<number>.zip from m dist")
    parser.add_argument("--product-out", type=Path, required=True, help="ANDROID_PRODUCT_OUT from lunch")
    args = parser.parse_args(argv)
    report = dict(kind="emulatte-source-guest", format=1, targetFiles=args.archive.name, files={}, blockers=[])
    try:
        with ZipFile(args.archive) as archive:
            report["files"] = inspect(archive, args.product_out, report["blockers"])
    except ERRORS as error:
        report["blockers"].append(str(error))
    print(json.dumps(report, indent=2, sort_keys=True))
    return int(bool(report["blockers"]))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
