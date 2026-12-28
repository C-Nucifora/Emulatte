#!/usr/bin/env -S python3 -B
"""List files to check for missing notices in a finished Android image."""

import argparse
import gzip
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from contextlib import redirect_stdout
from pathlib import Path
from xml.etree import ElementTree as ET
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import compare
import remix

ROOTS = {"system": "system/system", "system_ext": "system_ext", "product": "product", "vendor": "vendor"}
PROGRAMS = ("bin", "lib", "lib64", "app", "priv-app")
# The 2009 SDK agreement in the notice index of build 17174557.
SDK = "8eda4f979e4e6ebc26ec47fc5e8cbf9a"
APEX_NOTICE = "assets/NOTICE.html.gz"
LGPL = re.compile(rb"\bGNU\s+(?:LESSER|LIBRARY)\s+GENERAL\s+PUBLIC\s+LICENSE\b")


def index(raw):
    """Keep the index readable when upstream licence bodies contain non-XML bytes."""
    strict = True
    try:
        doc = ET.fromstring(raw)
    except ET.ParseError:
        # Build 17174557 has form feeds and invalid UTF-8 in licence bodies.
        # Tolerate these only inside the text, never in a path or content ID.
        strict = False
        def readable(match):
            body = match[2].replace(b"\f", b" ").decode("utf-8", errors="replace")
            return match[1] + body.encode("utf-8") + b"]]>"

        # The producer may split one body across adjacent CDATA sections.
        body = rb'(<file-content\b[^>]*>[ \t\r\n]*<!\[CDATA\[)(.*?)\]\]>(?!<!\[CDATA\[)'
        clean = re.sub(body, readable, raw, flags=re.DOTALL)
        doc = ET.fromstring(clean)
    if doc.tag != "licenses" or any(t.tag not in ("file-name", "file-content") for t in doc):
        raise ValueError("unrecognised notice index")
    if any(len(t) or not t.get("contentId", "").strip() for t in doc):
        raise ValueError("nested entry or missing content ID in notice index")
    paths = {}
    for item in doc.findall("file-name"):
        if not item.text or not item.text.startswith("/"):
            raise ValueError("incomplete file-name in notice index")
        paths.setdefault(item.text, set()).add(item.attrib["contentId"])
    bodies = {item.attrib["contentId"] for item in doc.findall("file-content") if (item.text or "").strip()}
    return strict, paths, bodies


def apex_notice(path):
    with ZipFile(path) as archive:
        count = archive.namelist().count(APEX_NOTICE)
        if not count:
            return None
        if count > 1:
            raise ValueError(f"duplicate notice in {path.name}")
        data = archive.read(APEX_NOTICE)
    body = gzip.decompress(data)
    if not body.strip():
        raise ValueError(f"empty notice in {path.name}")
    return {"sha256": hashlib.sha256(data).hexdigest(), "lgplPhrase": bool(LGPL.search(body))}


def entries(directory):
    """Propagate scan and stat errors. A partial count can hide unlisted files."""
    with os.scandir(directory) as scan:
        children = sorted(scan, key=lambda item: item.name)
    for item in children:
        path = Path(item.path)
        mode = item.stat(follow_symlinks=False).st_mode
        if stat.S_ISDIR(mode):
            yield from entries(path)
        elif stat.S_ISREG(mode) or stat.S_ISLNK(mode):
            yield path, stat.S_ISLNK(mode)


def partition(root, name):
    """Use Android paths. Never count a symlink as another copy of its target."""
    if root.is_symlink() or root.parent.is_symlink() or not root.is_dir():
        raise ValueError(f"missing partition directory for {name}")
    archive = root / "etc/NOTICE.xml.gz"
    if archive.parent.is_symlink() or archive.is_symlink():
        raise ValueError(f"{name} notice is a symlink")
    data = archive.read_bytes()
    strict, paths, bodies = index(gzip.decompress(data))
    programs, links, files = set(), set(), set()
    apexes = {}
    for path, link in entries(root):
        relative = path.relative_to(root)
        android = f"/{name}/{relative.as_posix()}"
        if link:
            links.add(android)
        else:
            files.add(android)
            if relative.parts[0] in PROGRAMS:
                programs.add(android)
            if path.suffix == ".apex":
                apexes[android] = apex_notice(path)
    sdk = {path for path, ids in paths.items() if SDK in ids}
    referenced = {key for ids in paths.values() for key in ids}
    return {
        "sha256": hashlib.sha256(data).hexdigest(),
        "strictXml": strict,
        "indexedPaths": len(paths),
        "missingContentIds": sorted(referenced - bodies),
        "programFiles": len(programs),
        "unlisted": sorted(programs - paths.keys()),
        "sdkAgreement": {"files": sorted(sdk & files), "links": sorted(sdk & links),
                         "absent": sorted(sdk - files - links)},
        "apexes": apexes,
    }


def inventory(fs, identity):
    result = {"kind": "emulatte-image-notices", "format": 1, "identity": identity, "partitions": {}}
    for name, directory in ROOTS.items():
        try:
            result["partitions"][name] = partition(fs / directory, name)
        except (ET.ParseError, BadZipFile, EOFError, ZlibError, OSError, ValueError, KeyError) as error:
            raise ValueError(f"cannot read notices in {name}: {error}") from error
    return result


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path, help="folder holding the nine release images")
    parser.add_argument("--work", type=Path, help="release.py work directory, by default the release's parent")
    args = parser.parse_args(argv)
    folder = args.release.resolve(strict=True)
    work = (args.work or folder.parent).resolve(strict=True)
    if work.is_relative_to(compare.HERE.parents[2]):
        parser.error("choose a work directory outside the repository")
    cache = work / "cache" / f"{remix.DEFAULT_BUILD}-{remix.DEFAULT_TARGET}"
    with tempfile.TemporaryDirectory(dir=work, prefix="notices-") as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with redirect_stdout(sys.stderr):
            compare.tools(cache)
        compare.verified_boot(folder, Path(tmp))
        fs = Path("fs")
        fs.mkdir()
        for name in ROOTS:
            compare.out("fsck.erofs", f"--extract={fs}/{name}", f"lp/{name}_a.img")
        report = inventory(fs, compare.identity(folder))
        os.chdir(work)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"notices: {error}")
