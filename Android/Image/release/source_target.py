#!/usr/bin/env -S python3 -B
"""Inspect a local AOSP player target-files ZIP before signing.

Exit 1 for input blockers. Exit 0 covers metadata and the requested payload checks.
The CI driver still needs a source input path. No images or signatures are verified.
"""

import argparse
import json
from pathlib import Path
import re
import stat
import subprocess
import sys
from xml.etree import ElementTree as ET
from zipfile import BadZipFile, Path as ZipPath, ZipFile
from zlib import error as ZlibError

if __name__ == "__main__":
    sys.dont_write_bytecode = True

import check_virt
import compare
import fsverity
import images
import keys
import ota_certs
import remix
import sdk_payload
import services
import source_composer
import source_guest
import source_overlays
import source_policy
import system_other
import target
from source_metadata import APEX, APK, MISC, PRODUCT_PROPS, assignments, registrations

PRODUCT, DEVICE = target.PLAYER
SYSTEM = "SYSTEM/build.prop"
VENDOR = "VENDOR/build.prop"
USERDATA = "IMAGES/userdata.img"
GUEST_JNI = "libplayerguest_jni.so"
PACKAGE_SUFFIXES = (".apk", ".apex", ".capex")
SDK = "37"
PATCH_LEVEL = "2026-12-05"
# Pinned Cuttlefish shared/BoardConfig.mk. img_from_target_files builds super later.
DYNAMIC = {*compare.PARTITIONS, "system_dlkm", "vendor_dlkm", "odm_dlkm"}
PARTITIONS = DYNAMIC | {"system_other"}
IMAGES = (compare.IMAGES - {"super.img"}) | {f"{part}.img" for part in PARTITIONS}
SUPER = ("use_dynamic_partitions", "build_super_partition", "super_image_in_update_package",
         "ab_update", "virtual_ab")
TREES = {p.upper() for p in PARTITIONS} | {"INIT_BOOT/RAMDISK", "VENDOR_BOOT/RAMDISK"}
UNEXPECTED = {"SYSTEM/xbin/su", "IMAGES/pvmfw.img", "PREBUILT_IMAGES/pvmfw.img", "PVMFW/pvmfw_bin",
              "PREBUILT_IMAGES/pvmfw_embedded.avbpubkey",
              "SYSTEM_EXT/etc/selinux/userdebug_plat_sepolicy.cil",
              "SYSTEM/system_ext/etc/selinux/userdebug_plat_sepolicy.cil"}
SHIM = "SYSTEM/apex/com.android.apex.cts.shim.apex"
MANIFESTS = ("SYSTEM/etc/security/fsverity/BuildManifest.apk",
             "SYSTEM_EXT/etc/security/fsverity/BuildManifestSystemExt.apk")


def members(archive, blockers):
    """AOSP includes symlinks such as default.prop. Never use one as an input."""
    seen, files = set(), set()
    for entry in archive.infolist():
        name = entry.filename
        if name != entry.orig_filename or not sdk_payload.safe(name.removesuffix("/")):
            raise ValueError(f"unsafe ZIP entry {entry.orig_filename!r}")
        if name in seen:
            raise ValueError(f"duplicate ZIP entry {name}")
        seen.add(name)
        base = name.rsplit("/", 1)[-1]
        if (base.startswith("set_adb") or name in UNEXPECTED
                or base in ("adb_debug.prop", "force_debuggable") and "/RAMDISK/" in name):
            blockers.append(f"unexpected player input: {name}")
        if not entry.is_dir() and entry.file_size and stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFREG):
            files.add(name)
        elif name.endswith((*PACKAGE_SUFFIXES, ".idsig")) and not name.startswith(("IMAGES/", "META/")):
            blockers.append(f"empty or non-regular package: {name}")
    return files


def check_guest_link(archive, blockers):
    # Soong installs an absolute link on the device. Read its ZIP bytes without following it.
    path = f"SYSTEM_EXT/priv-app/EmulatteGuestService/lib/arm64/{GUEST_JNI}"
    dest = f"/system_ext/lib64/{GUEST_JNI}"
    try:
        entry = archive.getinfo(path)
    except KeyError:
        entry = None
    if (entry is None or not stat.S_ISLNK(entry.external_attr >> 16)
            or entry.file_size != len(dest) or archive.read(entry) != dest.encode()):
        blockers.append(f"expected symlink {path} -> {dest}")


def development_setting(key, value):
    if key in ("ro.emulatte.stock_variant", "ro.emulatte.stock_build"):
        return True  # The CI driver renames the product but records the original build.
    if key == "ro.emulatte.features":
        return bool({services.LAB_LOG_STREAM, "vdm"} & set(value.split()))
    if key in ("persist.adb.tcp.port", "service.adb.tcp.port"):
        return value not in ("", "0", "-1")
    if key == "service.adb.listen_addrs":
        return bool(value)
    if key == "remote_provisioning.hostname":
        return "preprod" in value
    if key == "persist.sys.usb.config":
        return "adb" in value.replace(" ", "").split(",")
    return key in target.USER and target.USER[key] is None


def identity(archive, files, blockers):
    # generic_system has its own product and device. Android takes these from PRODUCT.
    props = {name: list(assignments(archive, name)) for name in sorted(files)
             if name.endswith(("/build.prop", "/prop.default", "/default.prop"))}
    system, product = dict(props[SYSTEM]), dict(props[PRODUCT_PROPS])
    number = system.get("ro.build.version.incremental")
    numeric = re.fullmatch("[0-9]+", number or "")
    if not numeric:
        blockers.append(f"Set a numeric BUILD_NUMBER before building. Found {number!r}")
    expected = {"ro.build.type": "user", "ro.secure": "1", "ro.debuggable": "0", "ro.adb.secure": "1",
                "ro.build.id": "CP4A.261205.010", "ro.build.version.incremental": number,
                "ro.build.version.release": "17", "ro.build.version.release_or_codename": "17",
                "ro.build.version.sdk": SDK, compare.PATCH_LEVELS["system"]: PATCH_LEVEL}
    for key in sorted(expected.keys() - system.keys()):
        blockers.append(f"{SYSTEM} lacks {key}")
    vendor = dict(props[VENDOR])
    for key, value in (("ro.vendor.build.version.sdk", SDK), (compare.PATCH_LEVELS["vendor"], PATCH_LEVEL),
                       (compare.PATCH_LEVELS["boot"], PATCH_LEVEL)):
        if key not in vendor:
            blockers.append(f"{VENDOR} lacks {key}")
        expected[key] = value
    for partition, path in (("product", PRODUCT_PROPS), ("vendor", VENDOR)):
        values = dict(props[path])
        for field, value in (("name", PRODUCT), ("device", DEVICE)):
            key = f"ro.product.{partition}.{field}"
            if key not in values:
                blockers.append(f"{path} lacks {key}")
            expected[key] = value
    expected.update({"ro.product.name": PRODUCT, "ro.product.device": DEVICE})
    for name, values in props.items():
        for key, value in values:
            if (development_setting(key, value) or key in expected and value != expected[key]
                    or re.fullmatch(r"ro\.\w+\.build\.type", key) and value != "user"
                    or re.fullmatch(r"ro\.\w+\.build\.version\.incremental", key) and value != number):
                blockers.append(f"{name} sets {key}={value}")
    try:
        compare.fingerprint({"props": {SYSTEM: system, PRODUCT_PROPS: product}})
        if numeric:
            # Check the fingerprint again with a release suffix on the build number.
            stamped = {name: compare.parse_props(target.identify(archive.read(name).decode(), number, 1))
                       for name in (SYSTEM, PRODUCT_PROPS)}
            compare.fingerprint({"props": stamped})
            compare.release_number({"props": stamped})
    except ValueError as error:
        blockers.append(f"BUILD_NUMBER {number!r}: {error}")
    return dict(product=product.get("ro.product.product.name"), device=product.get("ro.product.product.device"),
                variant=system.get("ro.build.type"), buildId=system.get("ro.build.id"), buildNumber=number,
                osVersion=system.get("ro.build.version.release"), sdk=system.get("ro.build.version.sdk"),
                patchLevels={p: (system if p == "system" else vendor).get(k) for p, k in compare.PATCH_LEVELS.items()},
                fingerprint=product.get("ro.product.build.fingerprint"), secure=system.get("ro.secure"),
                debuggable=system.get("ro.debuggable"), adbSecure=system.get("ro.adb.secure"))


def metadata(info, blockers):
    # Signing drops IMAGES/. add_img_to_target_files then needs each tree and its build flag.
    flags = (*SUPER, "avb_enable", "avb_building_vbmeta_image", "init_boot", "vendor_boot")
    expected = dict.fromkeys(flags, "true")
    expected["build_type"] = "user"
    for part in sorted(PARTITIONS):
        expected[f"building_{part}_image"] = "true"
    for name, slot in images.CHAINS.items():
        expected[f"avb_{name}_rollback_index_location"] = str(slot)
    for name in target.DLKM:
        expected[f"avb_{name}"] = name.removeprefix("vbmeta_")
    for key, value in expected.items():
        if info.get(key) != value:
            blockers.append(f"{MISC} needs {key}={value}, found {info.get(key)!r}")
    for key in ("has_pvmfw", "no_boot", "userdata_img_with_data"):
        if info.get(key) == "true":
            blockers.append(f"{MISC} sets {key}=true")
    for key, parts in (("avb_vbmeta_system", ["product", "system", "system_ext"]),
                       ("avb_custom_vbmeta_images_partition_list", ["system_dlkm", "vendor_dlkm"])):
        if sorted(info.get(key, "").split()) != parts:
            blockers.append(f"{MISC} needs {key} to list {' '.join(parts)}")
    partitions = info.get("dynamic_partition_list", "").split()
    if sorted(partitions) != sorted(DYNAMIC):
        blockers.append(f"{MISC} has an unexpected dynamic_partition_list: {partitions}")
    groups = info.get("super_partition_groups", "").split()
    grouped = [p for group in groups for p in info.get(f"super_{group}_partition_list", "").split()]
    if sorted(grouped) != sorted(partitions):
        blockers.append(f"{MISC} super_partition_groups do not cover dynamic_partition_list exactly once")
    # ReplaceMiscInfoTxt only writes back fields already present before signing.
    for name in ("vbmeta", *images.CHAINS):
        if not info.get(f"avb_{name}_key_path"):
            blockers.append(f"{MISC} lacks avb_{name}_key_path")
    if "avb_system_other_key_path" in info:
        blockers.append("target.set_misc_info expects no avb_system_other_key_path")

    # Match the spelling that target.set_misc_info can actually rewrite, once per signed struct.
    indexes = {}
    for key, value in info.items():
        if "--rollback_index" in value:
            match = re.search(r"(?:^|\s)--rollback_index ([1-9][0-9]*)(?=\s|$)", value)
            if value.count("--rollback_index") != 1 or not match:
                blockers.append(f"{MISC} has invalid --rollback_index in {key}")
            else:
                indexes[key] = int(match[1])
    if indexes.keys() != target.ROLLBACK:
        blockers.append(f"unexpected or missing rollback fields: {sorted(indexes.keys() ^ target.ROLLBACK)}")
    if len(set(indexes.values())) > 1:
        blockers.append("rollback indexes disagree")
    return dict(superFlags={key: info.get(key) for key in SUPER}, dynamicPartitions=partitions,
                rollbackIndexes=indexes)


def package_removals(files, apks, apexes, blockers):
    """Only set aside the exact test shim and complete CompOS metadata pairs."""
    remove = set()
    if SHIM in files:
        row = apexes.get(Path(SHIM).name, {})
        fields = ("public_key", "private_key", "container_certificate", "container_private_key")
        if row.get("partition") == "system" and all(row.get(k) == "PRESIGNED" for k in fields):
            remove.add(SHIM)
        else:
            blockers.append(f"unexpected test shim registration for {SHIM}")
    for path in MANIFESTS:
        signature = path + ".idsig"
        if path not in files and signature not in files:
            continue
        if path not in files or signature not in files:
            blockers.append(f"expected both {path} and {signature}")
            continue
        row = apks.get(Path(path).name, {})
        if (row.get("partition") != path.partition("/")[0].lower()
                or row.get("certificate") != keys.TESTKEY + ".x509.pem"
                or row.get("private_key") != keys.TESTKEY + ".pk8"):
            blockers.append(f"unexpected build manifest registration for {path}")
            continue
        remove.update((path, signature))
    for name in sorted(files):
        if (name.endswith(".idsig") and not name.startswith(("IMAGES/", "META/"))
                and name.removesuffix(".idsig") not in MANIFESTS):
            blockers.append(f"unexpected detached signature: {name}")
    return remove


def signing(archive, files, manifest, blockers):
    """Check installed package names as target.signing_plan does, without extracting them."""
    packages = {p: Path(p).with_suffix(".apex").name if p.endswith(".capex") else Path(p).name
                for p in sorted(files) if p.endswith(PACKAGE_SUFFIXES)
                and not p.startswith(("IMAGES/", "META/"))}
    installed = set(packages.values())
    apks, apexes = registrations(archive, APK, installed), registrations(archive, APEX, installed)
    remove = package_removals(files, apks, apexes, blockers)
    certificates, payloads = keys.table()
    locations = {Path(path).name: path for path in (SHIM, *MANIFESTS)}
    platform = {"framework-res.apk", "SettingsProvider.apk", "SystemUI.apk",
                *(app["name"] + ".apk" for app in manifest["apps"])}
    overlays, unknown, payload_keys = {}, {}, {}
    for path, name in packages.items():
        if path in remove:
            continue
        if name in locations and locations[name] != path:
            blockers.append(f"unexpected location for {path}, expected {locations[name]}")
        if path.endswith(".capex"):
            # Keep reporting both key mappings even when the package format is wrong.
            blockers.append(f"unexpected compressed APEX: {path}")
        apk = name.endswith(".apk")
        row = (apks if apk else apexes).get(name)
        if not row:
            blockers.append(f"{path} has no registration in {APK if apk else APEX}")
            continue
        if "partition" in row and row["partition"] != path.partition("/")[0].lower():
            blockers.append(f"{path} is registered on {row['partition']!r}")
        prefix = "" if apk else "container_"
        pem = row.get(prefix + "certificate", "")
        cert = pem.removesuffix(".x509.pem")
        if cert not in certificates:
            unknown[path] = cert
        elif pem != cert + ".x509.pem" or row.get(prefix + "private_key") != cert + ".pk8":
            blockers.append(f"{path} has a mismatched certificate and private key registration")
        if not apk and row.get("private_key") not in payloads:
            payload_keys[path] = row.get("private_key")
        if apk and "/overlay/" in path:
            overlays[path] = cert
        if name in platform and cert != target.PLATFORM:
            blockers.append(f"{path} lacks the platform certificate registration")
    blockers.extend(f"{path} has no replacement certificate for {cert!r}" for path, cert in unknown.items())
    blockers.extend(f"{path} has no replacement payload key for {key!r}" for path, key in payload_keys.items())

    # Only EmulatteFrameworkOverlay is a named source APK. The other resources may
    # be built in or get generated RRO names. audit.verify expects the repack paths.
    repack = {f"{app['partition'].upper()}/overlay/{app['name']}.apk" for app in manifest["overlays"]}
    return dict(apkRegistrations=len(apks), apexRegistrations=len(apexes), overlays=overlays,
                removeBeforeSigning=sorted(remove),
                unmappedCertificates=unknown, unmappedPayloadKeys=payload_keys,
                absentRepackOverlays=sorted(repack - files),
                nonPlatformRepackOverlays=sorted(p for p in repack & files if overlays.get(p) != target.PLATFORM))


def inspect(path, build_number=None, *, tools=None, expect_avf="full", product_out=None):
    blockers = []
    checks = ["metadata", "composer stamp"]
    if product_out is not None:
        checks.append("guest files against the product output")
    if tools is not None:
        checks.extend(("compiled overlays", "virtualisation payload"))
    report = dict(kind="emulatte-source-target", format=1, targetFiles=path.name,
                  expectedTarget=f"{PRODUCT}-cp4a-user", blockers=blockers,
                  scope=f"Pre-signing checks cover {', '.join(checks)}. No image or signature verification.")
    try:
        report["targetFilesSha256"] = remix.sha256(path)
        with ZipFile(path) as archive:
            files = members(archive, blockers)
            check_guest_link(archive, blockers)
            if product_out is not None:
                report["guestFiles"] = source_guest.inspect(archive, product_out, blockers)
            manifest = json.loads((remix.HERE / "payload.json").read_text())
            required = {SYSTEM, PRODUCT_PROPS, VENDOR, MISC, APK, APEX, "OTA/android-info.txt",
                        "BOOT/kernel", system_other.FSTAB, system_other.KEY, fsverity.FRAMEWORK, *MANIFESTS,
                        f"SYSTEM_EXT/lib64/{GUEST_JNI}",
                        "SYSTEM_EXT/overlay/EmulatteFrameworkOverlay.apk", source_composer.APEX, source_composer.SCRIPT}
            required.update(f"{app['partition'].upper()}/priv-app/{app['name']}/{app['name']}.apk"
                            for app in manifest["apps"])
            required.update("IMAGES/" + name for name in IMAGES)
            for name in sorted(required - files):
                blockers.append(f"missing, empty or non-regular input: {name}")
            report["composerApexSha256"] = source_composer.inspect(archive, files, DYNAMIC, blockers)
            for part in sorted(TREES):
                if not any(name.startswith(part + "/") for name in files):
                    blockers.append(f"missing contents of {part}/")
            if system_other.FSTAB in files and system_other.STOCK not in system_other.entries(
                    archive.read(system_other.FSTAB).decode()):
                blockers.append(f"system_other.require_check cannot use {system_other.FSTAB}")
            if {SYSTEM, PRODUCT_PROPS, VENDOR} <= files:
                report["build"] = identity(archive, files, blockers)
                number = report["build"]["buildNumber"]
                if build_number is not None and number != build_number:
                    blockers.append(f"expected BUILD_NUMBER {build_number!r}, found {number!r}")
            if MISC in files:
                info = dict(assignments(archive, MISC))
                report.update(metadata(info, blockers))
                try:
                    report["otaCertificates"] = ota_certs.plan(archive, info)
                except ValueError as error:
                    blockers.append(str(error))
            if {APK, APEX} <= files:
                report["signing"] = signing(archive, files, manifest, blockers)
            try:
                report["virtualisation"] = check_virt.inspect_archive(archive, expect_avf, tools)
            except (BadZipFile, ET.ParseError, OSError, ValueError, subprocess.CalledProcessError) as error:
                blockers.append(f"virtualisation: {error}")
            report["fsVerity"] = fsverity.inspect_source(archive, files, blockers)
            report["policy"] = source_policy.inspect(archive, files, blockers)
            report["services"] = services.inspect_source(archive, files, blockers)
            if tools is not None and "signing" in report:
                try:
                    report["compiledOverlays"] = source_overlays.inspect(
                        archive, files, manifest["overlays"], report["signing"]["overlays"], tools)
                except (BadZipFile, ET.ParseError, OSError, ValueError, subprocess.CalledProcessError) as error:
                    blockers.append(f"compiled overlays: {error}")
            if USERDATA in files:
                # release.assemble copies this exact template. The signer skips userdata.
                report["userdataSha256"] = remix.sha256(ZipPath(archive, USERDATA))
    except (BadZipFile, EOFError, OSError, RuntimeError, ValueError, ZlibError) as error:
        blockers.append(str(error))
    return report


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="player target_files.zip from m dist")
    parser.add_argument("--build-number", help="require this exact BUILD_NUMBER from the build")
    parser.add_argument("--product-out", type=Path, help="compare the guest files with this build's ANDROID_PRODUCT_OUT")
    parser.add_argument("--tools", type=Path, help="use this build's host tools to check overlays and the AVF payload")
    parser.add_argument("--expect-avf", choices=("full", "reduced"), default="full",
                        help="require the reduced AVF layout only for a comparison build")
    args = parser.parse_args(argv)
    report = inspect(args.archive, args.build_number, tools=args.tools, expect_avf=args.expect_avf,
                     product_out=args.product_out)
    print(json.dumps(report, indent=2, sort_keys=True))
    return int(bool(report["blockers"]))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
