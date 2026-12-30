#!/usr/bin/env -S python3 -B
"""Check the Arm64 VNDK copies of libexif and libnl against Android CI 17174557 offline.

Use the extracted APEX directories from one image at a time. This checks the
decompressed libraries, including their build IDs. It does not verify APEX
signatures or establish which sources produced the prebuilts.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import sys

# manifest_17174557.xml pins platform/prebuilts/vndk/v<version>. The blob
# IDs come from each revision's Arm64 tree, separate from the candidate
# source revisions and isolated rebuilds in Docs/Licences.md.
ARM64 = "arm64/arch-arm64-armv8-a/shared/vndk-core"
PREBUILTS = {
    31: ("1a059a5a203352d3e0c2fd3ccff5719cc37fc340", {
        "libexif.so": "92b0458667ffe9d8fef47800713eff1447f69171",
        "libnl.so": "21ed00b23178408c9193eb7af5c128f3cb88d78c",
    }),
    32: ("d1a0097bf3447d4482ca2f16f3b460b66a86848d", {
        "libexif.so": "48b1fdbd3428e6255d918059e471f17b340cb0b9",
        "libnl.so": "db0aaaafecece98b8b598745d64e8580b3780a38",
    }),
    33: ("e276889eb2d52ee9649b567e829b7b79d719b21d", {
        "libexif.so": "144ae0032c3afa60f9e5b3ece4c8deea0e90eff7",
        "libnl.so": "0e944c8640c37b7111cf9712affa77b532b1211e",
    }),
    34: ("5eee09243b35562f09ecc9e38f7c3b297c6eac47", {
        "libexif.so": "0b49c1329267b9a2cd6bf5c7ee851afc968f899c",
        "libnl.so": "afb61122b892d2990a1592a80ae6516454191746",
    }),
}


def git_blob(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"expected a regular library file: {path}")
    with path.open("rb") as stream:
        size = os.fstat(stream.fileno()).st_size
        digest = hashlib.sha1(f"blob {size}\0".encode("ascii"), usedforsecurity=False)
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def inspect(root):
    libraries = []
    for version, (revision, blobs) in PREBUILTS.items():
        module = root / f"com.android.vndk.v{version}.apex"
        folder = module / "lib64"
        if module.is_symlink() or folder.is_symlink() or not folder.is_dir():
            raise ValueError(f"expected an extracted APEX directory: {folder}")
        for name, expected in blobs.items():
            installed = folder / name
            actual = git_blob(installed)
            if actual != expected:
                raise ValueError(f"{installed}: expected Git blob {expected}, got {actual}")
            libraries.append(dict(path=str(installed.relative_to(root)), gitBlob=actual,
                                  project=f"platform/prebuilts/vndk/v{version}",
                                  revision=revision, prebuilt=f"{ARM64}/{name}"))
    return dict(kind="emulatte-vndk-prebuilts", format=1, build="17174557", libraries=libraries)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, metavar="ROOT",
                        help="extracted APEXes, e.g. ROOT/com.android.vndk.v31.apex/lib64/libexif.so")
    args = parser.parse_args(argv)
    print(json.dumps(inspect(args.root), indent=2))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError) as error:
        sys.exit(f"vndk_prebuilts: {error}")
