#!/usr/bin/env -S python3 -B
"""Verify and report WebView credits from Android build 17174557 offline.

Requires the brotli Python module or command. Optionally compare the APK
payload with the AOSP prebuilt. Check signatures and licence coverage separately.
Treat the optional output as untrusted HTML bytes. Do not render them.
"""

import argparse
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import sdk_payload

# AOSP external/chromium-webview d623e7b66d22, 149.0.7827.5/arm64/webview.apk.
PREBUILT_SHA256 = "61017c2a3ca20fb7018ae72a5a9303d31bc9c151848bda9d09bc132617049b95"

# Chromium's build/android/gyp/write_build_config.py appends +package_name+.
# Signing changes the APK. Pin the pack shared by the original and guest.
PAK = "assets/resources.pak+com.google.android.webview.debug+"
PAK_SHA256 = "4a606997d1c5b00fdb1fa13f6d332df0f5251be7d328f2946dfb898c295c56ea"
RESOURCE = 41561  # IDR_ABOUT_UI_CREDITS_HTML in this build
HTML_SHA256 = "d60dfd89d622bc601f9d90cddce9c5c01e6206a6190c90e29a968904b8f70fa3"


def sha256(stream):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


def open_apk(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected a local WebView APK file")
    return open(path, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW))


def read_pack(apk):
    with ZipFile(apk) as archive:
        if archive.namelist().count(PAK) != 1:
            raise ValueError(f"expected one {PAK} in the APK")
        entry = archive.getinfo(PAK)
        if entry.orig_filename != PAK or stat.S_IFMT(entry.external_attr >> 16) not in (0, stat.S_IFREG):
            raise ValueError("expected a regular WebView pack file")
        with archive.open(entry) as stream:
            # Check the member before loading it into memory or decoding it.
            if sha256(stream) != PAK_SHA256:
                raise ValueError("WebView pack SHA-256 differs from build 17174557")
            stream.seek(0)
            return stream.read()


def read_apk(path, prebuilt):
    if prebuilt is None:
        with open_apk(path) as apk:
            return sha256(apk), read_pack(apk), None

    # Compare, hash and extract from the same bytes, even if a path changes.
    with open_apk(prebuilt) as stream:
        original = stream.read()
    if hashlib.sha256(original).hexdigest() != PREBUILT_SHA256:
        raise ValueError("WebView prebuilt SHA-256 differs from AOSP 149.0.7827.5")
    with open_apk(path) as stream:
        installed = stream.read()
    count = sdk_payload.compare_apk(original, installed)
    comparison = dict(path=str(prebuilt), sha256=PREBUILT_SHA256, nonSignatureEntries=count)
    return hashlib.sha256(installed).hexdigest(), read_pack(BytesIO(installed)), comparison


def credits_range(pak):
    """Read the v5 index in Chromium e11828fd7b79, tools/grit/grit/format/data_pack.py."""
    if len(pak) < 12:
        raise ValueError("truncated WebView pack header")
    version, encoding, count, aliases = struct.unpack_from("<IBxxxHH", pak)
    table_end = 12 + (count + 1) * 6
    data_start = table_end + aliases * 4
    if version != 5 or encoding not in (0, 1, 2) or data_start > len(pak):
        raise ValueError("invalid WebView pack header")
    entries = list(struct.iter_unpack("<HI", pak[12:table_end]))
    if entries[0][1] != data_start or entries[-1] != (0, len(pak)):
        raise ValueError("invalid WebView pack bounds")
    indices = {}
    for i, (key, offset) in enumerate(entries[:-1]):
        if not key or (i and key <= entries[i - 1][0]) or offset > entries[i + 1][1]:
            raise ValueError("invalid WebView resource index")
        indices[key] = i
    previous = 0
    for key, index in struct.iter_unpack("<HH", pak[table_end:data_start]):
        if key <= previous or key in indices or index >= count:
            raise ValueError("invalid WebView resource alias")
        indices[key] = index
        previous = key
    if RESOURCE not in indices:
        raise ValueError(f"missing WebView credits resource {RESOURCE}")
    index = indices[RESOURCE]
    start, end = entries[index][1], entries[index + 1][1]
    # components/resources/about_ui_resources.grdp selects Brotli. GRIT's
    # node/base.py prefixes the stream with a marker and a six-byte length.
    if end - start <= 8 or pak[start:start + 2] != b"\x1e\x9b":
        raise ValueError("missing Brotli credits data")
    return start + 8, end, int.from_bytes(pak[start + 2:start + 8], "little")


def decompress(data):
    try:
        import brotli
    except ImportError:
        try:
            return subprocess.run(["brotli", "-d", "-c"], input=data, capture_output=True, check=True).stdout
        except FileNotFoundError as error:
            raise ValueError("install the brotli Python module or command to read WebView credits") from error
        except subprocess.CalledProcessError as error:
            raise ValueError("cannot decompress WebView credits") from error
    try:
        return brotli.decompress(data)
    except brotli.error as error:
        raise ValueError("cannot decompress WebView credits") from error


def inspect(apk, output=None, prebuilt=None):
    apk_hash, pak, comparison = read_apk(apk, prebuilt)
    start, end, size = credits_range(pak)
    compressed = pak[start:end]
    html = decompress(compressed)
    if len(html) != size or hashlib.sha256(html).hexdigest() != HTML_SHA256:
        raise ValueError("WebView credits length or SHA-256 mismatch")

    # tools/licenses/licenses.py escapes the fields in
    # components/webui/about/resources/about_credits_entry.tmpl.
    titles = re.findall(rb'<div class="product">\s*<span class="title">([^<]+)</span>', html)
    if (not html.startswith(b"<!-- Generated by licenses.py; do not edit. -->") or not titles
            or len(titles) != html.count(b'<div class="product">')
            or len(titles) != html.count(b'<div class="license">')):
        raise ValueError("unrecognised generated WebView credits")
    report = dict(kind="emulatte-webview-credits", format=1, apk=str(apk), apkSha256=apk_hash,
                  pak=PAK, pakSha256=PAK_SHA256, resourceId=RESOURCE, brotliOffset=start,
                  brotliBytes=len(compressed), brotliSha256=hashlib.sha256(compressed).hexdigest(),
                  htmlBytes=len(html), htmlSha256=HTML_SHA256,
                  entries=len(titles), distinctTitles=len(set(titles)))
    if comparison is not None:
        report["prebuilt"] = comparison
    if output is not None:
        with output.open("xb") as stream:
            stream.write(html)
        report["output"] = str(output)
    return report


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path, help="local product/app/webview/webview.apk")
    parser.add_argument("--compare-prebuilt", type=Path, help="compare all non-signature entries with the local AOSP ARM64 APK")
    parser.add_argument("--output", type=Path, help="save the verified bytes to a new file, e.g. credits.bin")
    args = parser.parse_args(argv)
    print(json.dumps(inspect(args.apk, args.output, args.compare_prebuilt), indent=2))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (BadZipFile, EOFError, ZlibError, OSError, RuntimeError, ValueError) as error:
        sys.exit(f"webview_credits: {error}")
