#!/usr/bin/env -S python3 -B
"""Collect the pinned Android kernel and bootloader sources for offline review."""

import argparse
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

import notices
import phone_tools
import rebuild_avf_kernels as avf
import rebuild_uboot as uboot

CHECKOUT = Path(__file__).resolve().parents[3]
# These modules define the tree and manifest hashes already in memory.
PIN_SCRIPTS = {
    path.relative_to(CHECKOUT).as_posix(): avf.inputs.sha256(path)
    for path in (Path(module.__file__).resolve() for module in (phone_tools, avf, uboot))
}
# The phone's tools directory mixes build sources with prebuilt compilers and libraries.
PHONE_TREES = {
    "phone/common", "tools/virtual-device", "tools/virtio-media", "tools/kleaf",
    "tools/toybox", "tools/dwarves", "tools/argp", "tools/obstack",
}
PHONE_ABI = {"kmi/abi/flatten_symbol_list.py", "kmi/abi/process_symbols.py", "kmi/abi/symbols.deny"}
UBOOT_TREES = {"u-boot", "bootable/libbootloader/libxbc", "external/dtc/libfdt"}
# Include the rebuild and comparison entry points and their imports. Never copy a whole checkout.
BUILD_FILES = (
    "composer/inputs.py", "release/README.md", "release/phone-kernel.txt",
    "release/rebuild_phone_kernel.py", "release/phone_tools.py", "release/rebuild_avf_kernels.py",
    "release/rebuild_uboot.py", "release/compare_phone_build.py", "release/module_btf.py",
    "release/replay_phone_drivers.py", "release/phone-driver-order.txt", "release/pahole-order.patch",
    "release/compare.py", "release/engine.py", "release/kernel.py", "release/services.py",
    "release/target.py", "release/virtualization.py",
    "remix/inputs.ini", "remix/composer.py", "remix/images.py", "remix/overlay_values.py",
    "remix/packages.py", "remix/payload.py", "remix/policy.py", "remix/product.py",
    "remix/raw_super.py", "remix/remix.py",
)


def inventory(phone, *, pins=None):
    """Return archive paths with file or Git tree digests, keeping host tools separate."""
    sources, tools = {}, {}

    def record(name, kind, digest, *, host=False):
        path = Path(name)
        if name in sources or name in tools or ".." in path.parts or path.is_absolute() or str(path) != name:
            raise ValueError(f"invalid or duplicate input {name}")
        table = tools if host else sources
        table[name] = {"kind": kind, "sha256": digest}

    record("phone-build/manifest.xml", "file", phone_tools.MANIFEST)
    required = PHONE_TREES | PHONE_ABI
    missing = required.copy()
    for kind, name, digest, _ in phone_tools.sources(phone, pins=pins):
        if name in required and (name in PHONE_TREES) != (kind == "tree"):
            raise ValueError(f"unexpected input kind for {name}")
        record(f"phone-build/{name}", kind, digest, host=name not in required)
        missing.discard(name)
    if missing:
        raise ValueError(f"missing phone sources: {sorted(missing)}")

    for name, kernel in avf.KERNELS.items():
        record(f"avf/{name}/manifest.xml", "file", kernel.manifest)
        record(f"avf/{name}/common", "tree", kernel.common)
        record(f"avf/{name}/rust", "tree", kernel.rust, host=True)
    for name, digest in avf.TOOLS.items():
        record(f"avf/tools/{name}", "tree", digest, host=True)
    record("uboot/manifest.xml", "file", uboot.MANIFEST)
    if not UBOOT_TREES.issubset(uboot.SOURCES):
        raise ValueError("missing U-Boot sources")
    for name, digest in uboot.SOURCES.items():
        record(f"uboot/{name}", "tree", digest, host=name not in UBOOT_TREES)
    # A nested tool would be included by copy_tree even though the manifest excludes it.
    paths = sources.keys() | tools.keys()
    for name in sorted(paths):
        for parent in Path(name).parents:
            if str(parent) in paths:
                raise ValueError(f"overlapping inputs: {parent} and {name}")
    return sources, tools


def copy_blob(source, target):
    # Git records the owner's execute bit. Leave local permissions and metadata behind.
    shutil.copyfile(source, target)
    target.chmod(0o755 if source.stat().st_mode & 0o100 else 0o644)


def copy_file(source, target, expected=None):
    if source.resolve(strict=True) != source or not source.is_file():
        raise ValueError(f"expected a regular file at {source}")
    target.parent.mkdir(parents=True, exist_ok=True)
    copy_blob(source, target)
    digest = avf.inputs.sha256(target)
    if expected is not None and digest != expected:
        raise ValueError(f"SHA-256 mismatch for {source}")
    return digest


def copy_tree(source, target):
    """Keep Git entries, including dangling links, without following their targets."""
    target.mkdir(parents=True)
    with os.scandir(source) as entries:
        for entry in entries:
            dest = target / entry.name
            if entry.is_symlink():
                dest.symlink_to(os.readlink(entry.path))
            elif entry.is_dir(follow_symlinks=False):
                copy_tree(entry.path, dest)
            elif entry.is_file(follow_symlinks=False):
                copy_blob(Path(entry.path), dest)
            else:
                raise ValueError(f"unexpected file type: {entry.path}")
    # The Git tree ID does not cover empty directories.
    if not any(target.iterdir()):
        target.rmdir()


def export(phone, nested, loader, directory):
    roots = {"phone-build": phone, "avf": nested, "uboot": loader}
    if os.path.lexists(directory):
        raise FileExistsError(f"{directory} already exists")
    parent = directory.parent.resolve(strict=True)
    for root in (*roots.values(), CHECKOUT):
        if parent.is_relative_to(root):
            raise ValueError("place the destination outside the checkout and build inputs")

    with tempfile.TemporaryDirectory(dir=parent, prefix=".kernel-sources-") as tmp:
        stage = Path(tmp)
        files = {}
        names = ["LICENSE", "NOTICE", "Docs/Licences.md", *("Android/Image/" + n for n in BUILD_FILES)]
        names.extend(n for n in notices.SUPPLEMENTS if n == "ThirdParty/Android/Boot.md"
                     or n.startswith(("ThirdParty/Android/Kernel/", "ThirdParty/Android/U-Boot/")))
        for name in names:
            expected = PIN_SCRIPTS.get(name, notices.SUPPLEMENTS.get(name))
            files[name] = copy_file(CHECKOUT / name, stage / name, expected)

        # A checkout can change while the trees are being copied. Read the
        # same pin file the recipient will use to verify the restored tools.
        sources, tools = inventory(phone, pins=stage / "Android/Image/release/phone-kernel.txt")
        for name, pin in sources.items():
            group, relative = name.split("/", 1)
            source, target = roots[group] / relative, stage / name
            if pin["kind"] == "file":
                copy_file(source, target, pin["sha256"])
                continue
            avf.check_tree(source, pin["sha256"])
            copy_tree(source, target)
            avf.check_tree(target, pin["sha256"])

        manifest = {
            "scope": "For review only. Covers the three kernels, phone drivers and U-Boot. Check the final image separately.",
            "sources": sources, "buildFilesAndNotices": files, "requiredToolsNotIncluded": tools,
        }
        (stage / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        if os.path.lexists(directory):
            raise FileExistsError(f"{directory} already exists")
        stage.rename(directory)
    return manifest


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phone", type=Path, help="phone kernel build inputs")
    parser.add_argument("avf", type=Path, help="parent of microdroid and crashdump")
    parser.add_argument("uboot", type=Path, help="U-Boot build inputs")
    parser.add_argument("destination", type=Path, help="new folder outside the three input directories")
    args = parser.parse_args(argv)
    try:
        manifest = export(args.phone.resolve(strict=True), args.avf.resolve(strict=True),
                          args.uboot.resolve(strict=True), args.destination.absolute())
    except (OSError, ValueError, KeyError) as error:
        print(error, file=sys.stderr)
        return 1
    print(f"Verified {len(manifest['sources'])} source inputs. See {args.destination / 'manifest.json'}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
