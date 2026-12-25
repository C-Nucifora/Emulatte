#!/usr/bin/env -S python3 -B
"""Repack a stock development image with microG and its restricted signature spoofing."""

import configparser
import os
import re
import struct
import sys
import tempfile
import uuid
from pathlib import Path
from shlex import split
from subprocess import CalledProcessError, check_output
from xml.etree.ElementTree import ParseError
from zipfile import ZIP_STORED, ZipFile, ZipInfo

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "remix"))
if __name__ == "__main__":
    sys.dont_write_bytecode = True

import composer
import images
import packages
import payload
import remix

PATCH = HERE / "frameworks-base-microg.patch"
HELPER = "services/core/java/com/android/server/pm/parsing/MicrogSigning.java"
# https://microg.org/download.html publishes this fingerprint. fetch.sh pins it too.
SIGNER = "9bd06727e62796c0130eb6dab39b73157451582cbd138e86c468acc395d14165"
SERVICES = Path("system/system/framework/services.jar")
INSTALLED = b"/system/framework/services.jar"
PROPERTY = "ro.emulatte.microg"
FEATURES = "ro.emulatte.features"
APPS = {"EmulatteGmsCore": "microg/GmsCore.apk", "EmulatteMicroGCompanion": "microg/Companion.apk"}
SETTINGS = {
    "privapp-permissions-microg.xml": "system_ext/etc/permissions/privapp-permissions-microg.xml",
    "default-permissions-microg.xml": "system_ext/etc/default-permissions/default-permissions-microg.xml",
    "sysconfig-microg.xml": "system_ext/etc/sysconfig/microg.xml",
}


def pins(path=HERE / "repack.ini"):
    config = configparser.ConfigParser(interpolation=None)
    config.optionxform = str
    with path.open() as f:
        config.read_file(f)
    inputs = {name: value.split() for name, value in config["microg"].items()}
    for name, pin in inputs.items():
        if len(pin) != 2 or not re.fullmatch("[0-9a-f]{64}", pin[0]) or not pin[1].startswith("https://"):
            raise ValueError(f"invalid pin for {name} in {path}")
    return inputs


def added_file(patch, name):
    """Return a file the source patch creates, so both routes build the same Java."""
    _, _, rest = patch.partition(f"\n+++ b/{name}\n")
    lines = []
    for line in rest.splitlines()[1:]:
        if not line.startswith("+"):
            break
        lines.append(line[1:])
    if not lines:
        raise ValueError(f"{name} is not a new file in the patch")
    return "\n".join(lines) + "\n"


def shift_profile(data):
    """Rename each dex key for one more dex in front. Nothing else in the profile names a dex.

    ART keys the first dex by the jar name and later ones by jar!1, jar!2 and so on. It also
    compares the zip entry's CRC-32, which stays the same because the stock dex does not change.
    """
    if data[:8] != b"pro\x00015\x00":
        raise ValueError("unknown profile version")
    count, = struct.unpack_from("<I", data, 8)
    sections = [struct.unpack_from("<4I", data, 12 + 16 * i) for i in range(count)]
    kind, start, size, inflated = sections[0]
    if kind != 0 or inflated or start != 12 + 16 * count:
        raise ValueError("expected an uncompressed dex section first")
    old = data[start:start + size]
    dex_count, = struct.unpack_from("<H", old)
    new, at = bytearray(old[:2]), 2
    for index in range(dex_count):
        checksum, types, methods, length = struct.unpack_from("<3IH", old, at)
        key = old[at + 14:at + 14 + length]
        base, _, number = key.partition(b"!")
        if number != (str(index).encode() if index else b""):
            raise ValueError(f"unexpected profile key {key}")
        key = base + b"!" + str(index + 1).encode()
        new += struct.pack("<3IH", checksum, types, methods, len(key)) + key
        at += 14 + length
    if at != size:
        raise ValueError("trailing data in the dex section")
    delta = len(new) - size
    header = data[:12] + struct.pack("<4I", kind, start, len(new), 0)
    for kind, offset, length, inflated in sections[1:]:
        header += struct.pack("<4I", kind, offset + delta, length, inflated)
    return header + bytes(new) + data[start + size:]


def prepend_dex(stock, dex, output):
    """Put dex first, so its classes win. Keep the stock dex container byte for byte."""
    with ZipFile(stock) as old, ZipFile(output, "w") as new:
        names = [n for n in old.namelist() if n.endswith(".dex")]
        if names != ["classes.dex"]:
            raise ValueError(f"expected one dex container, found {names}")
        container = old.getinfo("classes.dex")
        for name, data in (("classes.dex", dex.read_bytes()), ("classes2.dex", old.read(container))):
            info = ZipInfo(name, container.date_time)
            info.external_attr = container.external_attr
            new.writestr(info, data, ZIP_STORED)
        for info in old.infolist():
            if info.filename != "classes.dex":
                new.writestr(info, old.read(info))


def stale_artifacts(fs):
    """Find compiled code that recorded the stock jar's checksum, with its sidecar files.

    The later system server jars were compiled with services.jar on their class path, so
    changing the jar invalidates them as well.
    """
    found = []
    for odex in sorted(fs.rglob("oat/arm64/*.odex")):
        if not odex.is_symlink() and INSTALLED in odex.read_bytes():
            found += [path for suffix in (".odex", ".vdex", ".art")
                      for path in (odex.with_suffix(suffix), odex.with_suffix(suffix + ".fsv_meta"))
                      if path.exists()]
    return found


def install_spoofing():
    source = Path("microg/src/MicrogSigning.java")
    source.parent.mkdir()
    source.write_text(added_file(PATCH.read_text(), HELPER))
    images.call("javac", "--release", "17", "-classpath", "android.jar", "-d", "microg/classes", source)
    images.call("jar", "cf", "microg/helper.jar", "-C", "microg/classes", ".")
    Path("microg/dex").mkdir()
    images.call("d8", "--min-api", "36", "--lib", "android.jar", "--output", "microg/dex",
                "microg/helper.jar")

    jar = "fs" / SERVICES
    images.call("java", "-cp", "microg/baksmali.jar", HERE / "RedirectSigning.java",
                jar, "microg/dex/classes.dex", "microg/redirect.dex")
    jar.rename("microg/stock-services.jar")
    prepend_dex("microg/stock-services.jar", Path("microg/redirect.dex"), "microg/services.jar")
    images.call("zipalign", "4", "microg/services.jar", jar)
    profile = jar.with_name(jar.name + ".prof")
    profile.write_bytes(shift_profile(profile.read_bytes()))
    # The sidecars hold fs-verity digests of the stock files. dm-verity still covers the partition.
    for path in (jar, profile):
        path.with_name(path.name + ".fsv_meta").unlink()
    removed = stale_artifacts(Path("fs"))
    for path in removed:
        path.unlink()
    print(f"Removed {len(removed)} compiled files that no longer match services.jar")


def rebuild_system(target):
    """Pack system like AOSP's build_image.py, which mounts it at / with the root folders.

    With an untouched tree these arguments reproduce the pinned stock filesystem byte for byte.
    """
    images.call("unzip", "-q", target, "META/filesystem_config.txt")
    meta = dict(line.split("=", 1) for line in Path("META/misc_info.txt").read_text().splitlines()
                if "=" in line and not line.startswith("#"))
    old, new = Path("lp/system_a.img"), Path("system.img")
    with old.open("rb") as f:
        f.seek(1024 + 48)
        fsid = uuid.UUID(bytes=f.read(16))
    config = Path("META/merged_filesystem_config.txt")
    config.write_text(Path("META/root_filesystem_config.txt").read_text()
                      + Path("META/filesystem_config.txt").read_text())
    images.call("mkfs.erofs", "-z", meta["system_erofs_compressor"], "-b", "4096",
                "--compress-hints", "META/system_erofs_compress_hints.txt", "--mount-point", "/",
                "--fs-config-file", config, "--file-contexts", "META/file_contexts.bin",
                "-T", "1230768000", "-U", str(fsid), new, "fs/system")
    images.call("fsck.erofs", "--extract", new)
    info = check_output(["avbtool", "info_image", "--image", old], text=True)
    salt = next(line.split()[-1] for line in info.splitlines() if line.strip().startswith("Salt:"))
    images.call("avbtool", "add_hashtree_footer", "--image", new, "--partition_name", "system",
                "--salt", salt, *split(meta["avb_system_add_hashtree_footer_args"]))
    new.replace(old)


def app_files():
    """Lay out both apps like the source product, with their signed APKs intact."""
    files = [{"source": HERE / name, "destination": path} for name, path in SETTINGS.items()]
    for name, apk in APPS.items():
        if packages.certificate(apk) != SIGNER:
            raise ValueError(f"unexpected signer on {apk}")
        files.append({"source": Path(apk), "destination": f"system_ext/priv-app/{name}/{name}.apk"})
    # Android does not extract native libraries for apps on a system partition.
    with ZipFile("microg/GmsCore.apk") as z:
        for name in sorted(n for n in z.namelist() if re.fullmatch(r"lib/arm64-v8a/[^/]+\.so", n)):
            path = Path("microg/lib", Path(name).name)
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(z.read(name))
            files.append({"source": path, "destination":
                          f"system_ext/priv-app/EmulatteGmsCore/lib/arm64/{path.name}"})
    return files


def verify_spoofing(fs):
    """Check the jar, profile, compiled code and app signers read back from super.img."""
    jar = fs / SERVICES
    with ZipFile("microg/stock-services.jar") as stock, ZipFile(jar) as z:
        dexes = [n for n in z.namelist() if n.endswith(".dex")]
        if dexes != ["classes.dex", "classes2.dex"] or z.testzip():
            raise ValueError(f"unexpected dex files in services.jar: {dexes}")
        if z.read("classes2.dex") != stock.read("classes.dex"):
            raise ValueError("the stock dex container changed")
        Path("audit/classes.dex").write_bytes(z.read("classes.dex"))
    images.call("zipalign", "-c", "4", jar)
    listing = check_output(["dexdump", "-d", "audit/classes.dex"], text=True)
    classes = re.findall(r"Class descriptor +: 'Lcom/android/server/pm/parsing/(\w+);'", listing)
    calls = re.findall(r"invoke-static .*MicrogSigning;\.getReportedSigningDetails:", listing)
    if sorted(classes) != ["MicrogSigning", "PackageInfoUtils"] or len(calls) != 1:
        raise ValueError("the signer lookup is missing from services.jar")
    if f"{PROPERTY}=true" not in (fs / "system_ext/etc/build.prop").read_text().splitlines():
        raise ValueError(f"{PROPERTY} is missing, so the signer lookup would do nothing")
    if stale_artifacts(fs):
        raise ValueError("compiled code still matches the stock services.jar")
    for name in APPS:
        if packages.certificate(fs / f"system_ext/priv-app/{name}/{name}.apk") != SIGNER:
            raise ValueError(f"unexpected signer on {name}")
    print("Verified microG apps, the signer lookup and the unchanged stock dex")


def mark(manifest):
    """Set the properties that the source product sets too.

    MicrogSigning does nothing without the first. The Mac reads the second to tell images apart.
    """
    if any(PROPERTY in section for section in manifest["properties"].values()):
        raise ValueError(f"reserved image property: {PROPERTY}")
    props = manifest["properties"].setdefault("system_ext", {})
    props[PROPERTY] = "true"
    props[FEATURES] = f"{props.get(FEATURES, '')} microg".strip()
    # remix.stamp has already printed the default words.
    for key in (PROPERTY, FEATURES):
        print(f"{key}={props[key]}")


def main(argv):
    args = remix.arguments(argv)
    if args.guest_only:
        raise ValueError("use remix.py --guest-only for the guest service")
    inputs, archive, target = remix.pins(args)
    inputs |= pins()
    path = remix.HERE / "payload.json"
    manifest = payload.load(path, vdm=args.vdm)
    remix.stamp(manifest, args.build, path)
    mark(manifest)
    print(f"Development only. {args.target} build {args.build} uses public keys and starts adb.")
    os.umask(0o077)
    args.work.mkdir(parents=True, exist_ok=True)
    cache = args.work / "cache" / f"{args.build}-{args.target}"
    with tempfile.TemporaryDirectory(dir=args.work, prefix="build-") as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with remix.step("Check inputs and unpack tools"):
            remix.prepare(cache, inputs, target)
            Path("microg").mkdir()
            for name in pins():
                Path(name).symlink_to(cache / name)
        with remix.step("Build APKs"):
            packages.build(manifest)
        with remix.step("Unpack stock"):
            images.unpack(cache / archive, cache / target)
        if manifest["composer"]:
            with remix.step("Build the composer"):
                manifest["composer"]["apex"] = composer.build(manifest["composer"],
                                                              args.work / "cache/composer")
        with remix.step("Install payload and compile policy"):
            manifest["files"] += app_files()
            changed = payload.install(manifest)
            install_spoofing()
        with remix.step("Rebuild partitions and sign images"):
            rebuild_system(cache / target)
            images.pack(changed)
        with remix.step("Verify images from disk"):
            images.verify(cache / target, manifest)
            verify_spoofing(Path("audit/fs"))
            for path in sorted(Path("result").glob("*.img")):
                print(f"{remix.sha256(path)}  {path.name}")
        output = args.work / Path(tmp).name.replace("build-", f"images-microg-{args.build}-")
        Path("result").rename(output)
        print(f"Development images with microG in {output}")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, ParseError, configparser.Error, CalledProcessError) as error:
        sys.exit(f"repack: {error}")
