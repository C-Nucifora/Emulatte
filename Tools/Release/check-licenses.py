#!/usr/bin/env python3
"""Check that a licence folder holds everything its two indexes name.

The folder holds Engine/ (from build/Engine/licenses) and Renderer/ (from
build/Renderer/licenses). The renderer inventory, renderer-licenses.sha256,
belongs beside renderer.sources in the checkout.

Usage: check-licenses.py [--renderer-sources FILE] [--renderer-properties FILE] LICENSES_DIR
"""

import argparse
import hashlib
import sys
from pathlib import Path

LICENCE_NAMES = ("LICENSE", "LICENCE", "UNLICENSE", "COPYING")
RENDERER_SOURCES = Path(__file__).resolve().parents[1] / "Engine/renderer.sources"


def filled(path):
    return path.is_file() and path.stat().st_size > 0


def has_licence(folder):
    """A non-empty licence text in the folder or under it."""
    if not folder.is_dir():
        return False
    return any(
        filled(path) and (path.name.upper().startswith(LICENCE_NAMES) or path.parent.name == "LICENSES")
        for path in folder.rglob("*")
    )


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def block_after(lines, start):
    """The lines that follow the first line beginning with start, up to a blank one."""
    for number, line in enumerate(lines):
        if line.startswith(start):
            block = []
            for entry in lines[number + 1:]:
                if not entry.strip():
                    break
                block.append(entry)
            return block
    return []


def check_engine(folder, problems):
    index = folder / "INDEX.txt"
    if not filled(index):
        problems.append("Engine/INDEX.txt is missing")
        return 0
    lines = index.read_text(encoding="utf-8").splitlines()
    avo = Path(__file__).resolve().parents[2] / "ThirdParty/AvoEngine"
    for name in ("LICENSE", "NOTICE", "LICENSE-BSD-3-Clause", "README.md"):
        path = folder / "avo" / name
        if not filled(path):
            problems.append("Engine/avo/%s is missing" % name)
        elif path.read_bytes() != (avo / name).read_bytes():
            problems.append("Engine/avo/%s differs from ThirdParty/AvoEngine/%s" % (name, name))
    if not filled(folder / "rust/rustc.txt"):
        problems.append("Engine/rust/rustc.txt is missing or empty")

    crates = block_after(lines, "crates/ covers")
    if not crates:
        problems.append("Engine/INDEX.txt lists no crates")
    for entry in crates:
        name = entry.split()[0]
        if not has_licence(folder / "crates" / name):
            problems.append("Engine/crates/%s has no licence text" % name)

    rust = block_after(lines, "These notices cover installed")
    if not rust:
        problems.append("Engine/INDEX.txt lists no Rust notices")
    else:
        if not filled(folder / "rust" / rust[0]):
            problems.append("Engine/rust/%s is missing" % rust[0])
        for name in rust[1:]:
            # The collector writes a sentence here when the toolchain has no vendored sources.
            if " " in name:
                continue
            if not has_licence(folder / "rust" / "vendor" / name):
                problems.append("Engine/rust/vendor/%s has no licence text" % name)
    return len(crates)


def check_patch_series(directory, name, lines, problems):
    """Check one ordered index section and return the build script's patch digest."""
    folder = Path(__file__).resolve().parents[1] / "Engine" / directory
    # Match the shell's *.patch glob, which skips hidden files.
    series = sorted(folder.glob("[!.]*.patch"))
    if not series:
        problems.append("No patches in Tools/Engine/" + directory)
        return
    digest = hashlib.sha256()
    expected = []
    prefix = "Subject: [PATCH] "
    for patch in series:
        data = patch.read_bytes()
        digest.update(data)
        subject = None
        for line in data.decode("utf-8").splitlines():
            if line.startswith(prefix) and not subject:
                subject = line[len(prefix):]
                expected.append("%s %s" % (patch.name.partition("-")[0], subject))
            elif line.startswith("diff --git a/"):
                expected.append("  " + line.split()[2][2:])
        if not subject:
            problems.append("No patch subject in %s" % patch.name)

    heading = name + " patches in the order applied"
    if sum(line.startswith(heading) for line in lines) != 1 or block_after(lines, heading) != expected:
        problems.append("Renderer/INDEX.txt doesn't match the ordered %s patches and changed files. "
                        "Rebuild the renderer." % name)
    return digest.hexdigest()[:12]


def check_renderer_patches(lines, properties, problems):
    gfxstream = check_patch_series("renderer-patches", "gfxstream", lines, problems)
    mvk = check_patch_series("moltenvk-patches", "MoltenVK", lines, problems)
    if not gfxstream or not mvk:
        return
    suffix = ".moltenvk-patches-%s.patches-%s" % (mvk, gfxstream)
    values = properties.read_bytes().splitlines() if filled(properties) else []
    ids = [line for line in values if line.startswith(b"Pkg.BuildId=")]
    if len(ids) != 1 or not ids[0].endswith(suffix.encode()):
        problems.append("Renderer/source.properties needs one Pkg.BuildId ending in %s. Rebuild the renderer." % suffix)


def check_renderer_texts(folder, sources, lines, problems):
    """Require each pinned document. Other notices can travel alongside them."""
    inventory = sources.with_name("renderer-licenses.sha256")
    if not filled(inventory):
        problems.append("%s is missing or empty" % inventory)
        return
    records = inventory.read_text(encoding="utf-8").splitlines()
    if len(records) < 2 or records[0] != "# renderer.sources " + sha256(sources):
        problems.append("%s doesn't match %s. Review the renderer licences." % (inventory.name, sources.name))
        return
    for record in records[1:]:
        digest, name = record.split()
        path = folder / name
        if not filled(path):
            problems.append("Renderer/%s is missing or empty" % name)
        elif sha256(path) != digest:
            problems.append("Renderer/%s differs from the pinned text in %s" % (name, inventory.name))

    # This list also covers files added by the local patches.
    holders = folder / "copyright-holders.txt"
    prefix = "copyright-holders.txt SHA-256 "
    recorded = [line for line in lines if line.startswith(prefix)]
    if not filled(holders) or recorded != [prefix + sha256(holders)]:
        problems.append("Renderer/copyright-holders.txt is missing or doesn't match Renderer/INDEX.txt")

    angle = Path(__file__).resolve().parents[2] / "ThirdParty/ANGLE"
    for name in ("LICENSE", "NOTICE"):
        path = folder / "angle" / name
        if not filled(path):
            problems.append("Renderer/angle/%s is missing" % name)
        elif path.read_bytes() != (angle / name).read_bytes():
            problems.append("Renderer/angle/%s differs from ThirdParty/ANGLE/%s" % (name, name))


def check_renderer(folder, sources, properties, problems):
    index = folder / "INDEX.txt"
    if not filled(index):
        problems.append("Renderer/INDEX.txt is missing")
        return 0
    lines = index.read_text(encoding="utf-8").splitlines()
    entries = block_after(lines, "Licence directory and source revision")
    if not entries:
        problems.append("Renderer/INDEX.txt lists no sources")
    sources = sources or RENDERER_SOURCES
    check_renderer_texts(folder, sources, lines, problems)
    pins = {}
    for entry in entries:
        directory, pin = entry.split()
        directory = directory.rstrip("/")
        if directory in pins:
            problems.append("Renderer/INDEX.txt repeats %s" % directory)
        pins[directory] = pin
    wanted = {}
    for line in sources.read_text(encoding="utf-8").splitlines():
        if line.strip():
            directory, repository, revision = line.split()[:3]
            wanted[directory] = "%s@%s" % (repository, revision)
    for directory in sorted(set(wanted) | set(pins)):
        if wanted.get(directory) != pins.get(directory):
            problems.append("Renderer licences for %s don't match %s. Rebuild the renderer." % (directory, sources.name))
    if properties:
        check_renderer_patches(lines, properties, problems)
    return len(entries)


def check(folder, sources=None, properties=None):
    problems = []
    crates = check_engine(folder / "Engine", problems)
    pinned = check_renderer(folder / "Renderer", sources, properties, problems)
    return problems, crates, pinned


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--renderer-sources", type=Path)
    parser.add_argument("--renderer-properties", type=Path)
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    problems, crates, pinned = check(args.folder, args.renderer_sources, args.renderer_properties)
    if problems:
        sys.exit("\n".join(problems))
    print("licences complete: %d engine crates and %d renderer sources" % (crates, pinned))


if __name__ == "__main__":
    main()
