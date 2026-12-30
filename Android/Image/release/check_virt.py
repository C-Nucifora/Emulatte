#!/usr/bin/env -S python3 -B
"""Check the selected AVF variant in trusted Android 17 target files or a single extracted APEX.

This checks packaging only. It does not verify signatures, boot, update safety or redistribution rights.
"""

import argparse
import json
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
from xml.etree import ElementTree as ET
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import compare
import remix
import source_metadata
import virtualization as virt

MODULE = "SYSTEM/apex/" + virt.APEX
COMPOS = "SYSTEM_EXT/apex/com.android.compos.apex"
SEARCH = "SYSTEM/apex/com.android.appsearch.apex"
FEATURE_XML = "VENDOR/etc/permissions/features_com.android.virt.xml"
FEATURE = "android.software.virtualization_framework"
EXT_PROPS = "SYSTEM_EXT/etc/build.prop"
TERMINAL = "priv-app/VmTerminalApp/VmTerminalApp.apk"
COMMON = {
    "app/android.system.virtualmachine.res/android.system.virtualmachine.res.apk",
    "javalib/framework-virtualization.jar", "javalib/service-virtualization.jar",
    "etc/classpaths/bootclasspath.pb", "etc/classpaths/systemserverclasspath.pb",
    "lib64/libavf.so", "lib64/libvirtualizationservice_jni.so", "lib64/libvirtualmachine_jni.so",
}
FULL = {
    virt.KERNEL, virt.SYSTEM, virt.LOADER, "etc/service_vm.bin", "etc/fs/microdroid_vbmeta.img",
    "etc/microdroid_initrd_normal.img", "etc/microdroid_initrd_debuggable.img",
    "bin/crosvm", "bin/virtmgr", "bin/virtualizationservice",
    "app/EmptyPayloadApp/EmptyPayloadApp.apk", TERMINAL,
}
# Other files in the reduced ARM64 module from Android CI 17174557.
# MicrodroidExitNativeLib.so alone is not evidence of an installed VM.
SUPPORT = {"apex_manifest.pb", "etc/aconfig_flags.pb", "etc/flag.info", "etc/flag.map",
           "etc/flag.val", "etc/package.map", "lib64/MicrodroidExitNativeLib.so",
           "lib64/android.system.virtualizationcommon-ndk.so", "lib64/android.system.virtualizationservice-ndk.so",
           "lib64/libbase.so", "lib64/libc++.so"}


def payload_name(root, path):
    # AOSP appends the build ID to each app directory.
    return re.sub(r"^((?:priv-)?app/[^/@]+)@[^/]+/", r"\1/", path.relative_to(root).as_posix())


def payload(root, full):
    files = {}
    required = COMMON | FULL if full else COMMON
    for path, link in compare.entries(root):
        name = payload_name(root, path)
        if name in files:
            raise ValueError(f"duplicate virtualisation payload: {name}")
        size = None if link else path.stat().st_size
        if name in required and not size:
            raise ValueError(f"expected a nonempty regular file: {name}")
        files[name] = size
    missing = required - files.keys()
    if missing:
        raise ValueError(f"missing virtualisation payloads: {sorted(missing)}")
    if not full:
        extra = files.keys() - COMMON - SUPPORT
        if extra:
            raise ValueError(f"unexpected payloads in reduced module: {sorted(extra)}")
    return files


def target_files(archive, full):
    """Check the companion packages, feature declaration, signing tool and product settings."""
    names = archive.namelist()
    if len(names) != len(set(names)):
        raise ValueError("duplicate target file")
    required = {MODULE, SEARCH, source_metadata.APEX, source_metadata.PRODUCT_PROPS, EXT_PROPS}
    if full:
        required.update((COMPOS, FEATURE_XML))
    for path in (MODULE, SEARCH, COMPOS, FEATURE_XML):
        expected = [path] if path in required else []
        variants = {Path(path).name}
        if path.endswith(".apex"):
            variants.add(Path(path).with_suffix(".capex").name)
        matches = [n for n in names if n.rstrip("/").rsplit("/", 1)[-1] in variants]
        if matches != expected:
            raise ValueError(f"expected {expected} for {path}, found {matches}")
    for name in sorted(required):
        if name not in names:
            raise ValueError(f"missing {name}")
        item = archive.getinfo(name)
        if not item.file_size or stat.S_IFMT(item.external_attr >> 16) not in (0, stat.S_IFREG):
            raise ValueError(f"empty or non-regular input: {name}")

    keys = source_metadata.registrations(archive, source_metadata.APEX, {virt.APEX})
    row = keys.get(virt.APEX, {})
    if row.get("partition") != "system" or row.get("sign_tool") != ("sign_virt_apex" if full else None):
        raise ValueError(f"unexpected registration for {virt.APEX}")
    if full:
        root = ET.fromstring(archive.read(FEATURE_XML))
        if root.tag != "permissions" or not any(node.get("name") == FEATURE for node in root.findall("feature")):
            raise ValueError(f"missing {FEATURE} in {FEATURE_XML}")

    product = dict(source_metadata.assignments(archive, source_metadata.PRODUCT_PROPS))
    ext = dict(source_metadata.assignments(archive, EXT_PROPS))
    if ext.get("ro.config.isolated_compilation_enabled") != ("true" if full else None):
        raise ValueError("unexpected isolated compilation setting")
    if product.get("traced.relay_producer_port") != ("vsock://-1:2010" if full else None):
        raise ValueError("unexpected VM tracing port")
    return dict(signTool=row.get("sign_tool"), featureFile=full, compOS=full,
                appSearchProperties={k: v for k, v in product.items() if "appsearch" in k},
                fsVerityEntries=sum(n.endswith(".fsv_meta") for n in names))


def inspect_apex(apex, tools, full):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp, "payload")
        info = json.loads(compare.out(tools / "deapexer", "info", apex))
        if (not isinstance(info, dict) or info.get("name") != compare.VIRTUALIZATION
                or str(info.get("version")) != str(virt.MODULE_VERSION)):
            raise ValueError(f"expected {compare.VIRTUALIZATION} version {virt.MODULE_VERSION}")
        compare.out(tools / "deapexer", "--debugfs_path", tools / "debugfs_static",
                    "--fsckerofs_path", tools / "fsck.erofs", "extract", apex, root)
        return dict(version=info["version"], apexBytes=apex.stat().st_size,
                    apexSha256=remix.sha256(apex), files=payload(root, full))


def inspect_archive(archive, expected, tools=None):
    if expected not in ("full", "reduced"):
        raise ValueError("expected full or reduced")
    full = expected == "full"
    report = dict(variant=expected, targetFiles=target_files(archive, full))
    if tools is not None:
        with tempfile.TemporaryDirectory() as temp:
            apex = Path(temp, virt.APEX)
            apex.write_bytes(virt.member(archive, MODULE))
            report.update(inspect_apex(apex, tools, full))
    return report


def check(path, tools, expected):
    if expected not in ("full", "reduced"):
        raise ValueError("expected full or reduced")
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected a regular input file")
    if path.suffix == ".apex":
        report = dict(variant=expected, targetFiles=None, **inspect_apex(path, tools, expected == "full"))
    else:
        with ZipFile(path) as archive:
            report = inspect_archive(archive, expected, tools)
    return dict(scope="AVF packaging only", **report)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path, help="target-files ZIP or extracted com.android.virt.apex")
    parser.add_argument("--tools", type=Path, required=True, help="directory containing the AOSP host tools")
    parser.add_argument("--expect", choices=("full", "reduced"), required=True)
    args = parser.parse_args(argv)
    try:
        result = check(args.path, args.tools.resolve(), args.expect)
    except (BadZipFile, EOFError, ET.ParseError, OSError, RuntimeError, ValueError, ZlibError,
            subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
