#!/usr/bin/env -S python3 -B
"""Read the facts of a release, or say whether NEW may replace OLD under an existing data disk.

    compare.py OLD NEW
    compare.py facts RELEASE

Every fact comes from the finished images, because those are what will run.
Exit 0 if NEW may replace OLD, 1 if a rule forbids it, 2 if a release cannot be read.
"""

import argparse
import configparser
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from pathlib import Path

if __name__ == "__main__":
    sys.dont_write_bytecode = True

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "remix")]

import engine
import images
import packages
import remix
import services
import target

# avo-vmm passes this as androidboot.fstab_suffix. libfstab reads the vendor
# partition's copy once it is mounted and the ramdisk's before (fstab.cpp:479).
FSTAB = "fstab.cf.f2fs.hctr2"
FSTABS = {f"vendor/etc/{FSTAB}", f"ramdisk/first_stage_ramdisk/system/etc/{FSTAB}"}
MOUNTS = ("/data", "/metadata")
PARTITIONS = ("system", "system_ext", "product", "vendor", "odm")
IMAGES = {f"{part}.img" for part in (*images.CHAINS, "vendor_boot", "super", "vbmeta", "userdata")}
# Android compares these to notice a new system (PackagePartitions.java:130).
FINGERPRINT = re.compile(r"ro\.(?:\w+\.)?build\.fingerprint")
# KeyMint binds its keys to these and the OS version (kmr hal env.rs:21, keymint_hal lib.rs:172).
PATCH_LEVELS = {"system": "ro.build.version.security_patch", "vendor": "ro.vendor.build.security_patch",
                "boot": "ro.vendor.boot_security_patch"}
# The engine selects this composer. Our signature changes its APEX, so name the program inside.
COMPOSER = "com.android.hardware.graphics.composer.ranchu.apex"
COMPOSER_PROGRAM = "bin/hw/android.hardware.graphics.composer3-service.ranchu"
# Only the full variant includes the nested kernels and U-Boot. Check the payload separately.
VIRTUALIZATION = "com.android.virt"
# These choose how vold reads the disk (MetadataCrypt.cpp:298, fscrypt.cpp:139, FsCrypt.cpp:364).
ENCRYPTION = re.compile(r"ro\.crypto\..*|ro\.product\.first_api_level|external_storage\..*")


# Reading a release ---------------------------------------------------------

def tools(cache, pins=HERE.parent / "remix/inputs.ini", *, offline=False):
    """Unpack the pinned signing tools and their JDK here."""
    config = configparser.ConfigParser(interpolation=None)
    config.optionxform = str
    with pins.open() as file:
        config.read_file(file)
    build = config[f"{remix.DEFAULT_BUILD} {remix.DEFAULT_TARGET}"]
    for name, section in (("otatools.zip", build), ("jdk.tar.gz", config["tools"])):
        remix.fetch(cache / name, *section[name].split(), offline=offline)
    Path("jdk").mkdir()
    subprocess.run(["tar", "-xf", cache / "jdk.tar.gz", "--strip-components=1", "-C", "jdk"], check=True)
    subprocess.run(["unzip", "-q", cache / "otatools.zip", "-d", "ota"], check=True)
    os.environ["JAVA_HOME"] = str(Path("jdk").absolute())
    os.environ["PATH"] = os.pathsep.join([str(Path(d).absolute()) for d in ("ota/bin", "jdk/bin")] +
                                         [os.environ["PATH"]])


def out(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def entries(directory):
    """Propagate scan and stat errors. A partial inventory can hide missing files."""
    with os.scandir(directory) as scan:
        children = sorted(scan, key=lambda item: item.name)
    for item in children:
        path = Path(item.path)
        mode = item.stat(follow_symlinks=False).st_mode
        if stat.S_ISDIR(mode):
            yield from entries(path)
        elif stat.S_ISREG(mode) or stat.S_ISLNK(mode):
            yield path, stat.S_ISLNK(mode)


def parse_props(text):
    values = {}
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        if sep and not line.startswith("#"):
            values[key.rstrip("? ")] = value.strip()
    return values


def parse_fstab(text):
    """Keep the lines for the disks that outlive an update."""
    lines = [" ".join(line.split()) for line in text.splitlines()]
    return [line for line in lines if not line.startswith("#") and line.split()[1:2] and
            line.split()[1] in MOUNTS]


def parse_manifest(tree):
    """Read package, version code and shared user ID from aapt2 dump xmltree."""
    head = re.split(r"\n\s+E: ", tree[tree.index("E: manifest"):], maxsplit=1)[0]

    def attribute(name, pattern):
        match = re.search(rf"A: (?:\S*:)?{name}(?:\(0x[0-9a-f]+\))?={pattern}", head)
        return match[1] if match else None

    version = int(attribute("versionCode", r"(\d+)") or 0)
    major = int(attribute("versionCodeMajor", r"(\d+)") or 0)
    return dict(name=attribute("package", '"([^"]+)"'), version=major << 32 | version,
                shared=attribute("sharedUserId", '"([^"]+)"'))


def cpio(data, *, strict=False):
    """Yield the regular files of a newc archive."""
    at = 0
    while at + 110 <= len(data):
        magic = data[at:at + 6]
        if magic not in (b"070701", b"070702"):
            if strict and any(data[at:at + 4]):
                raise ValueError("unexpected data in vendor ramdisk")
            at += 4
            continue
        if not re.fullmatch(rb"[0-9A-Fa-f]{104}", data[at + 6:at + 110]):
            raise ValueError("invalid vendor ramdisk header")
        fields = [int(data[at + 6 + 8 * n:at + 14 + 8 * n], 16) for n in range(13)]
        end = at + 110 + fields[11]
        if strict and (not fields[11] or end > len(data) or data[end - 1] != 0):
            raise ValueError("invalid filename in vendor ramdisk")
        name = data[at + 110:end - 1].decode()
        start = end + 3 & ~3
        at = start + fields[6] + 3 & ~3
        if strict and (at > len(data) or not name or "\0" in name):
            raise ValueError(f"invalid vendor ramdisk entry {name!r}")
        contents = data[start:start + fields[6]]
        if strict and magic == b"070702" and sum(contents) & 0xffffffff != fields[12]:
            raise ValueError(f"invalid vendor ramdisk checksum for {name}")
        if fields[1] & 0o170000 == 0o100000:
            yield name, contents
        elif strict and name.endswith(".ko"):
            raise ValueError(f"expected a regular module in vendor ramdisk: {name}")
        elif strict and Path(name).name == "otacerts.zip":
            raise ValueError("expected a regular otacerts.zip in vendor ramdisk")
    if strict and any(data[at:]):
        raise ValueError("truncated vendor ramdisk")


def unpack_boot(folder, work):
    for name in ("boot", "vendor_boot"):
        out("unpack_bootimg", "--boot_img", folder / f"{name}.img", "--out", work / name)


def ramdisk_files(work, *, strict=False):
    for path in sorted((work / "vendor_boot").glob("vendor_ramdisk*")):
        if path.is_file():
            raw = subprocess.run(["lz4", "-dc", path], check=True, capture_output=True).stdout
            yield from cpio(raw, strict=strict)


def page_size(kernel):
    """Read the page size from an arm64 Image header."""
    if kernel[56:60] != b"ARM\x64":
        raise ValueError("boot.img holds no arm64 kernel")
    return {1: 4096, 2: 16384, 3: 65536}.get(engine.le(kernel, 24, 8) >> 1 & 3, 0)


class Reader:
    """Collect one release's facts in a folder of its own. Remember signers by content."""

    def __init__(self):
        self.signers = {}

    def signer(self, path):
        digest = remix.sha256(path)
        if digest not in self.signers:
            self.signers[digest] = packages.certificate(path)
        return self.signers[digest]

    def apk(self, path):
        release = parse_manifest(out("aapt2", "dump", "xmltree", "--file", "AndroidManifest.xml", path))
        return dict(release, signer=self.signer(path))

    def read(self, folder, work):
        (work / "fs").mkdir(parents=True)
        release = verified_boot(folder, work)
        for name in PARTITIONS:
            out("fsck.erofs", f"--extract={work}/fs/{name}", work / f"lp/{name}_a.img")
        fs = work / "fs"
        release["props"], release["fstab"], release["namespaces"] = {}, {}, {}
        for path in sorted(fs.rglob("build.prop")):
            release["props"][str(path.relative_to(fs))] = parse_props(path.read_text())
        for path in sorted(fs.rglob("*keystore2_key_contexts")):
            for line in path.read_text().splitlines():
                if line and not line.startswith("#"):
                    number, label = line.split()
                    release["namespaces"][number] = label
        if (fs / f"vendor/etc/{FSTAB}").is_file():
            release["fstab"][f"vendor/etc/{FSTAB}"] = parse_fstab((fs / f"vendor/etc/{FSTAB}").read_text())
        if (fs / f"odm/etc/{FSTAB}").is_file():  # libfstab would prefer it.
            release["fstab"][f"odm/etc/{FSTAB}"] = parse_fstab((fs / f"odm/etc/{FSTAB}").read_text())
        self.boot(folder, work, release)
        self.packages(fs, work, release)
        release["services"] = sorted(services.in_image(fs, work / "apex"))
        return release

    def boot(self, folder, work, release):
        unpack_boot(folder, work)
        with (work / "boot/kernel").open("rb") as file:
            release["page"] = page_size(file.read(64))
        for name, data in ramdisk_files(work):
            if name == f"first_stage_ramdisk/system/etc/{FSTAB}":
                release["fstab"][f"ramdisk/{name}"] = parse_fstab(data.decode())

    def packages(self, fs, work, release):
        apks, release["apexes"], release["composer"] = [], {}, None
        for path in target.packages(fs):
            rel = str(path.relative_to(fs))
            if path.suffix == ".apk":
                apks.append((rel, path))
                continue
            info = json.loads(out("deapexer", "info", path))
            key = subprocess.run(["unzip", "-p", path, "apex_pubkey"], check=True, capture_output=True).stdout
            release["apexes"][path.name] = dict(name=info["name"], version=int(info["version"]),
                                              payload=hashlib.sha256(key).hexdigest(), path=path)
            inner = work / "apex" / path.name
            inner.parent.mkdir(exist_ok=True)
            out("deapexer", "--debugfs_path", "ota/bin/debugfs_static", "--fsckerofs_path",
                "ota/bin/fsck.erofs", "extract", path, inner)
            if path.name == COMPOSER:
                release["composer"] = remix.sha256(inner / COMPOSER_PROGRAM)
            # The build number in the folder name changes with every CI build.
            apks += [(f"{rel}!{re.sub('@[^/]*', '', str(p.relative_to(inner)))}", p) for p in sorted(inner.rglob("*.apk"))]
        with ThreadPoolExecutor(os.cpu_count()) as pool:
            for apex, signer in zip(release["apexes"].values(),
                                    pool.map(lambda apex: self.signer(apex.pop("path")), list(release["apexes"].values()))):
                apex["signer"] = signer
            release["packages"] = dict(zip((rel for rel, _ in apks), pool.map(lambda item: self.apk(item[1]), apks)))


def verified_boot(folder, work):
    """Check a release as the engine would and read its key and rollback indexes."""
    raw = folder / "super.img"
    with raw.open("rb") as file:
        if file.read(4) == bytes.fromhex("3aff26ed"):  # An Android sparse image, as release.py once wrote.
            raw = work / "super.raw"
            out("simg2img", folder / "super.img", raw)
    data = engine.read(folder, "vbmeta")
    start = 256 + engine.be(data, 12, 8)
    key = engine.part(data, start + engine.be(data, 64, 8), engine.be(data, 72, 8))
    top = engine.vbmeta("vbmeta", data, key)
    with raw.open("rb") as file:
        other = engine.logical_partition(file, "system_b")
    engine.verify(key, folder, raw, top["index"], bool(other))
    indexes = {f"vbmeta at {top['location']}": top["index"]}
    found = list(top["descriptors"])
    for one in top["descriptors"]:
        if one["kind"] == "chain":
            image = engine.read(folder, one["name"])
            child = engine.vbmeta(one["name"], image if one["name"].startswith("vbmeta")
                                  else engine.behind_footer(image), one["key"])
            indexes[f"{one['name']} at {one['location']}"] = child["index"]
            found += child["descriptors"]
    if other:
        indexes["system_other"] = engine.vbmeta("system_other", engine.behind_footer(other), key)["index"]
    (work / "lp").mkdir()
    out("lpunpack", raw, work / "lp")
    (work / "super.raw").unlink(missing_ok=True)
    beside = folder.with_name(folder.name + ".avbpubkey")
    return dict(key=hashlib.sha256(key).hexdigest(), indexes=indexes, signed=engine.signed_android(found),
                beside=hashlib.sha256(beside.read_bytes()).hexdigest() if beside.is_file() else None)


# One function for each fact ------------------------------------------------

def values(release, key):
    return {part: props[key] for part, props in release["props"].items() if key in props}


def one(release, key):
    """Read a property whose copies on several partitions must agree."""
    found = values(release, key)
    if len(set(found.values())) != 1:
        raise ValueError(f"{key} is " + (", ".join(f"{v} in {p}" for p, v in found.items()) or "missing"))
    return next(iter(found.values()))


def avb_key(release):
    return release["key"]


def fingerprint(release):
    """Build.FINGERPRINT, put together as init does it (property_service.cpp:995)."""
    brand, name, device = (one(release, f"ro.product.product.{n}") for n in ("brand", "name", "device"))
    version, build, number, kind, tags = (one(release, f"ro.build.{n}") for n in (
        "version.release_or_codename", "id", "version.incremental", "type", "tags"))
    text = f"{brand}/{name}/{device}:{version}/{build}/{number}:{kind}/{tags}"
    if text != one(release, "ro.product.build.fingerprint"):
        raise ValueError(f"init would report {text}, unlike the product partition")
    return text


def release_number(release):
    """The number after the CI build, as release.py --version sets it."""
    match = re.fullmatch(r"\d+\.(\d+)", one(release, "ro.build.version.incremental"))
    if not match:
        raise ValueError("the build number names no release")
    return int(match[1])


def rollback_indexes(release):
    return release["indexes"]


def rollback_index(release):
    """The one index that every signed struct carries."""
    found = set(release["indexes"].values())
    if len(found) != 1:
        raise ValueError(f"the images carry different rollback indexes: {sorted(found)}")
    return found.pop()


def patch_levels(release):
    return {name: one(release, key) for name, key in PATCH_LEVELS.items()}


def os_version(release):
    return one(release, "ro.build.version.release")


def signed_problems(release):
    """Where the signed Android version and patch dates, which the engine reads, differ from Android's own."""
    own = {"os_version": os_version(release), **patch_levels(release)}
    return [f"{name} is {value}, and the signed one is {release['signed'][name] or 'missing'}"
            for name, value in own.items() if release["signed"][name] != value]


def sdk_level(release):
    return int(one(release, "ro.build.version.sdk"))


def signers(release):
    """Every package and APEX with its signers, sorted. An APEX has a container and a payload key."""
    lines = {f"package {p['name']} {p['signer']}" for p in release["packages"].values()}
    lines |= {f"apex {file} {a['signer']} {a['payload']}" for file, a in release["apexes"].items()}
    return sorted(lines)


def signers_digest(release):
    """Equal digests mean equal packages and signers. Different ones can also mean a new package."""
    return hashlib.sha256("\n".join(signers(release)).encode()).hexdigest()


def composer_service(release):
    """The program in the display composer's APEX.

    ro.emulatte.composer_sha256 is another value, the APEX before our signature.
    """
    if not release["composer"]:
        raise ValueError(f"there is no {COMPOSER}")
    return release["composer"]


def virtualization_module(release):
    """The version of the module, or None without one."""
    versions = [apex["version"] for apex in release["apexes"].values() if apex["name"] == VIRTUALIZATION]
    return max(versions, default=None)


def watched_services(release):
    """Which of the services in services.py the release defines."""
    return [name for name in services.WATCHED if name in release["services"]]


def debuggable(release):
    return one(release, "ro.debuggable") != "0"


def secure(release):
    return one(release, "ro.secure") == "1"


# The names in the facts file. Change them here and nowhere else. Tools/Release/image-package.md
# sets the form of the file and what "android" holds. The packager ignores the rest.
ANDROID = {
    "avbKeySha256": avb_key,
    "fingerprint": fingerprint,
    "rollbackIndex": rollback_index,
    "securityPatch": patch_levels,
}
OTHERS = {
    "release": release_number,
    "sdk": sdk_level,
    "osVersion": os_version,
    "rollbackIndexes": rollback_indexes,
    "signersSha256": signers_digest,
    "composerServiceSha256": composer_service,
    "virtualizationModule": virtualization_module,
    "debuggable": debuggable,
    "secure": secure,
    "watchedServices": watched_services,
}


def facts(release):
    return {"android": {name: read(release) for name, read in ANDROID.items()},
            **{name: read(release) for name, read in OTHERS.items()}}


def check_images(folder):
    paths = list(folder.glob("*.img"))
    if {path.name for path in paths} != IMAGES:
        raise ValueError("expected the nine release images")
    for path in paths:
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"expected a nonempty regular image: {path.name}")


def identity(folder):
    """The digest over the images that the packager and the app use to name an image set."""
    lines = [f"{image.name}\0{remix.sha256(image)}\n" for image in sorted(folder.glob("*.img"))]
    return hashlib.sha256("".join(lines).encode()).hexdigest()


def refuse_used(version, paths):
    """Stop if a facts file or a package manifest already has this release number.

    Android notices an update by the fingerprint. That holds the number and not
    the patch level, so two releases with one number look the same to it.
    """
    for path in paths:
        try:
            text = json.loads(path.read_text())["android"]["fingerprint"]
            used = int(re.search(r"/\d+\.(\d+):", text)[1])
        except (ValueError, KeyError, TypeError) as error:
            raise ValueError(f"{path} is no facts file or manifest of a release") from error
        if used == version:
            raise ValueError(f"{path.name} already has release {version}. Raise --version. "
                             "If nobody ever got that release, delete the file")


def facts_text(release, folder):
    head = {"kind": "emulatte-image-facts", "format": 1, "identity": identity(folder)}
    return json.dumps(head | facts(release), indent=2) + "\n"


def write_facts(folder, path, version, index, keep=()):
    """Write the facts of what release.py built. Stop if that is not what was asked for."""
    release = Reader().read(folder, Path("facts"))
    check_facts(release, version, index, keep)
    path.write_text(facts_text(release, folder))


def check_facts(release, version, index, keep=()):
    if release_number(release) != version:
        raise ValueError(f"the images call themselves release {release_number(release)}")
    if set(rollback_indexes(release).values()) != {index}:
        raise ValueError("the images carry other rollback indexes")
    check_release(release, keep)


def check_release(release, keep=()):
    problems = signed_problems(release)
    if problems:
        raise ValueError("the images are signed for another Android: " + "; ".join(problems))
    if debuggable(release) or not secure(release):
        raise ValueError("the images are debuggable")
    left = [name for name in watched_services(release) if name in services.REMOVED and name not in keep]
    if left:
        raise ValueError(f"the images still have {', '.join(left)}")


# Rules between two releases -------------------------------------------------

class Report:
    def __init__(self):
        self.failed = 0

    def line(self, name, problems, evidence, fix, why):
        """Print one line for a check and more for what is wrong with it."""
        if not problems:
            print(f"PASS  {name}: {evidence}")
            return
        self.failed += 1
        print(f"FAIL  {name}: {problems[0]}" + (f" and {len(problems) - 1} more" if len(problems) > 1 else ""))
        for problem in problems[1:]:
            print(f"        {problem}")
        print(f"      Why: {why}")
        print(f"      Fix: {fix}")


def number(text):
    """Order versions and dates part by part."""
    if not re.fullmatch(r"\d+([.-]\d+)*", text):
        raise ValueError(f"not a version: {text}")
    return tuple(int(n) for n in re.split("[.-]", text))


def by_name(release):
    """Group installed APKs by package. Variants of one APEX may carry the same app."""
    groups = {}
    for path, package in release["packages"].items():
        groups.setdefault(package["name"], []).append(dict(package, path=path))
    return groups


def shared_users(release):
    users = {}
    for path, package in release["packages"].items():
        if package["shared"]:
            users.setdefault(package["shared"], {}).setdefault(package["signer"], []).append(package["name"])
    return users


def short(digest):
    return digest[:12]


def compare(old, new, report):
    check_keys(old, new, report)
    check_shared_users(old, new, report)
    check_versions(old, new, report)
    check_disks(old, new, report)
    check_exposure(old, new, report)


def check_exposure(old, new, report):
    """Rules about NEW itself. Data would survive, but nobody should run it."""
    report.line("not debuggable", ["NEW is debuggable"] * (debuggable(new) or not secure(new)),
                "ro.debuggable=0, ro.secure=1", "Build NEW with release.py",
                "adb could become root and read every app's data (adb daemon/main.cpp, should_drop_privileges)")
    was, now = ([s for s in watched_services(release) if s in services.REMOVED] for release in (old, new))
    report.line("services that report to the host", [f"NEW regains {name}" for name in now if name not in was],
                f"none regained, {', '.join(now) or 'none'} in NEW", "Leave it out of NEW again, as services.py says",
                "They send logs, crash dumps or an adb port out of Android (services.py)")


def check_keys(old, new, report):
    problems, was = [], avb_key(old)
    if was != avb_key(new):
        problems.append(f"{short(was)} became {short(avb_key(new))}")
    for label, release in (("OLD", old), ("NEW", new)):
        if release["beside"] not in (None, avb_key(release)):
            problems.append(f"the .avbpubkey file beside {label} is not the key in its vbmeta")
    report.line("AVB key", problems, was, "Sign NEW with the avb.pem that signed OLD",
                "KeyMint mixes the boot key into every key blob, so nothing would open the data disk "
                "(keymint ta lib.rs:457, 631). The engine exits with 79 first")

    # Packages and APEXes that vanish take their data along.
    before, after = by_name(old), by_name(new)
    gone = [f"{name} ({before[name][0]['path']})" for name in sorted(before.keys() - after.keys())]
    report.line("packages present", gone, f"all {len(before)} of OLD's, and {len(after.keys() - before.keys())} new",
                "Keep the package in NEW, or accept that its data goes",
                "Android deletes the data of a system package that is gone (InstallPackageHelper.java:3990)")
    gone = sorted(old["apexes"].keys() - new["apexes"].keys())
    report.line("APEXes present", gone, f"all {len(old['apexes'])} of OLD's",
                "Keep the APEX in NEW. The engine names some of them, such as KeyMint and Gatekeeper",
                "Its services would be missing. Without the KeyMint one nothing opens the data disk")

    changed, different = [], {avb_key(old)}
    for name in sorted(before.keys() & after.keys()):
        was, now = ({p["signer"] for p in group} for group in (before[name], after[name]))
        different |= was
        if was != now or len(was) != 1:
            changed.append(f"{name} {', '.join(map(short, sorted(was)))} became {', '.join(map(short, sorted(now)))}")
    for file in sorted(old["apexes"].keys() & new["apexes"].keys()):
        for what in ("signer", "payload"):
            was, now = old["apexes"][file][what], new["apexes"][file][what]
            different.add(was)
            if was != now:
                changed.append(f"{file} {what} {short(was)} became {short(now)}")
    report.line("signers", changed,
                f"{len(old['packages'])} APKs and {len(old['apexes'])} APEXes, {len(different)} different signers with the AVB key, digest {short(signers_digest(new))}",
                "Build NEW with the key folder that signed OLD",
                "Signature permissions and shared user IDs depend on the signer, and an APEX or app that "
                "someone updated on the data disk no longer matches (ReconcilePackageUtils.java:278)")


def check_shared_users(old, new, report):
    before, after = shared_users(old), shared_users(new)
    problems = []
    for name in sorted(by_name(old).keys() & by_name(new).keys()):
        was, now = ({p["shared"] for p in by_name(release)[name]} for release in (old, new))
        if was != now:
            problems.append(f"{name} moved from {', '.join(map(str, was))} to {', '.join(map(str, now))}")
    count = sum(len(names) for users in before.values() for names in users.values())
    report.line("shared user IDs", problems, f"{count} packages in {len(before)} shared users",
                "Restore the sharedUserId that OLD declares",
                "The package gets a new user ID and loses the files it owns (ScanPackageUtils.java:183)")

    problems = []
    for user in sorted(before.keys() | after.keys()):
        for label, users in (("OLD", before), ("NEW", after)):
            if len(users.get(user, {})) > 1:
                problems.append(f"{user} has {len(users[user])} signers in {label}: " + "; ".join(
                    f"{short(s)} {', '.join(sorted(set(names)))}" for s, names in sorted(users[user].items())))
        if user in before and user in after and before[user].keys() != after[user].keys():
            problems.append(f"{user} changed its signer")
    report.line("one signer per shared user", problems,
                ", ".join(f"{user} {short(next(iter(after[user])))}" for user in sorted(after)),
                "Sign every package of a shared user with the same key, and with OLD's",
                "Two signers in one shared user stop system_server at boot (ReconcilePackageUtils.java:285). "
                "After a change, members that were updated on the data disk no longer match")


def check_versions(old, new, report):
    prints = [{(part, key): value for part, props in release["props"].items() for key, value in props.items()
               if FINGERPRINT.fullmatch(key)} for release in (old, new)]
    moved = sum(prints[0].get(key) != value for key, value in prints[1].items())
    report.line("fingerprint", [] if moved else ["every fingerprint is the same"],
                f"{moved} of {len(prints[1])} differ, {fingerprint(old)} became {fingerprint(new)}", "Raise --version",
                "Android runs its update steps only when the fingerprint changes (PackageManagerService.java:2445). "
                "The engine's update does not compare it")

    before, after = rollback_indexes(old), rollback_indexes(new)
    problems = [f"{name} is missing in NEW" for name in before.keys() - after.keys() if name != "system_other"]
    problems += [f"{name} went from {old['indexes'][name]} to {new['indexes'][name]}"
                 for name in sorted(before.keys() & after.keys())
                 if after[name] < before[name]]
    report.line("rollback indexes", problems, ", ".join(
        f"{name} {index} to {new['indexes'].get(name)}" for name, index in sorted(before.items())),
        "Raise --version, or --rollback if you set it", "The engine refuses a lower one with exit code 78 (avb.rs)")
    report.line("signed Android version and patch dates", [f"NEW's {problem}" for problem in signed_problems(new)],
                ", ".join(new["signed"][name] or "missing" for name in ("os_version", "system", "vendor", "boot")),
                "Build NEW with release.py",
                "The engine's update goes by the signed ones and refuses a release without them (instance.rs, older)")

    keymint = ("KeyMint upgrades key blobs to a higher level and then refuses them under a lower one, "
               "so the data disk stays shut (keymint ta lib.rs:497)")
    levels = [("SDK level", sdk_level, "Apps already wrote their data for the higher level"),
              ("full SDK level", lambda release: one(release, "ro.build.version.sdk_full"),
               "Apps already wrote their data for the higher level"),
              ("OS version", os_version, keymint)]
    levels += [(f"patch level of {name}", lambda release, name=name: patch_levels(release)[name], keymint)
               for name in PATCH_LEVELS]
    for label, read, why in levels:
        was, now = read(old), read(new)
        report.line(label, [f"{was} became {now}"] if number(str(now)) < number(str(was)) else [], f"{was} to {now}",
                    "Base NEW on a build that is at least as new", why)

    lower = []
    before, after = by_name(old), by_name(new)
    for name in sorted(before.keys() & after.keys()):
        was, now = (max(p["version"] for p in group) for group in (before[name], after[name]))
        if now < was:
            lower.append(f"{name} went from {was} to {now}")
    raised = sum(max(p["version"] for p in after[n]) > max(p["version"] for p in before[n])
                 for n in before.keys() & after.keys())
    report.line("app versions", lower, f"none lower, {raised} higher",
                "Base NEW on a build with at least these versions",
                "An app meets a database from its own future. SQLiteOpenHelper then throws by default "
                "(SQLiteOpenHelper.java:567)")
    lower = [f"{file} went from {old['apexes'][file]['version']} to {new['apexes'][file]['version']}"
             for file in sorted(old["apexes"].keys() & new["apexes"].keys())
             if new["apexes"][file]["version"] < old["apexes"][file]["version"]]
    raised = sum(new["apexes"][f]["version"] > old["apexes"][f]["version"] for f in old["apexes"].keys() & new["apexes"].keys())
    report.line("APEX versions", lower, f"none lower, {raised} higher",
                "Base NEW on a build with at least these versions",
                "The module would read data that a newer version of itself wrote")


def check_disks(old, new, report):
    problems = []
    for label, release in (("OLD", old), ("NEW", new)):
        problems += [f"{label} has no {path}" for path in sorted(FSTABS - release["fstab"].keys())]
        problems += [f"{path} in {label} does not mount {mount}" for path, lines in sorted(release["fstab"].items())
                     for mount in MOUNTS if not any(line.split()[1] == mount for line in lines)]
    for path in sorted(old["fstab"].keys() | new["fstab"].keys()):
        was, now = old["fstab"].get(path, []), new["fstab"].get(path, [])
        problems += [f"{path} lost: {line}" for line in was if line not in now]
        problems += [f"{path} gained: {line}" for line in now if line not in was]
        if sorted(was) == sorted(now) and was != now:
            problems.append(f"{path} tries its lines in another order")
    lines = [line for lines in new["fstab"].values() for line in lines]
    options = sorted(set(re.findall(r"fileencryption=[^,\s]+", " ".join(lines))))
    report.line("fstab of userdata and metadata", problems,
                f"{len(lines)} lines in {len(new['fstab'])} files are the same, {', '.join(options)}",
                "Restore OLD's lines. A new disk layout needs a new data disk",
                "With other encryption options init asks recovery to wipe the disk (init builtins.cpp:465). "
                "With another file system or key folder /data does not mount and Android hangs (fs_mgr.cpp:1784)")

    settings = [{f"{part}:{key}": value for part, props in release["props"].items() for key, value in props.items()
                 if ENCRYPTION.fullmatch(key)} for release in (old, new)]
    changed = [f"{key} went from {settings[0].get(key)} to {settings[1].get(key)}"
               for key in sorted(settings[0].keys() | settings[1].keys()) if settings[0].get(key) != settings[1].get(key)]
    report.line("disk encryption settings", changed, f"{len(settings[0])} properties are the same",
                "Restore OLD's values", "vold picks the format of the encrypted disk from them "
                "(vold MetadataCrypt.cpp:298, libfscrypt fscrypt.cpp:139)")

    changed = [f"namespace {n} went from {label} to {new['namespaces'].get(n)}"
               for n, label in sorted(old["namespaces"].items()) if new["namespaces"].get(n) != label]
    report.line("Keystore namespaces", changed, f"{len(old['namespaces'])} of OLD's are the same",
                "Restore the number", "Stored keys carry the number. The lock screen's are in 103 "
                "(sepolicy private/keystore2_key_contexts)")

    report.line("page size", [] if old["page"] == new["page"] else [f"{old['page']} became {new['page']}"],
                f"{new['page']} bytes", "Use a kernel with OLD's page size",
                "F2FS mounts only with blocks as large as a page (fs_mgr.cpp:1531)")


def guidance(old):
    """What to do once every check passed. It depends on the engine."""
    return ("If avo-vmm --features lists updates-in-place, use its update command. "
            "Any older engine needs super.img and vbmeta.img swapped in one step.\n"
            f"Pass --avb-min-rollback {min(rollback_indexes(old).values())} or less until the update is confirmed. "
            "A higher one refuses OLD, so nobody can go back.")


def main(argv):
    single = argv[:1] == ["facts"]
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     usage="%(prog)s [facts] RELEASE [NEW] [--work DIR]")
    parser.add_argument("releases", type=Path, nargs=1 if single else 2, metavar="RELEASE", help="image folder")
    parser.add_argument("--work", type=Path, help="work directory of release.py, by default the folder of the last release")
    args = parser.parse_args(argv[1:] if single else argv)
    folders = [folder.resolve(strict=True) for folder in args.releases]
    work = (args.work or folders[-1].parent).resolve(strict=True)
    if work.is_relative_to(HERE.parents[2]):
        parser.error("choose a work directory outside the repository")
    if single:
        check_images(folders[0])
    cache = work / "cache" / f"{remix.DEFAULT_BUILD}-{remix.DEFAULT_TARGET}"
    with tempfile.TemporaryDirectory(dir=work, prefix="compare-") as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with redirect_stdout(sys.stderr if single else sys.stdout):
            tools(cache)
            reader = Reader()
            releases = [reader.read(folder, Path(str(n))) for n, folder in enumerate(folders)]
        os.chdir(work)
    if single:
        check_release(releases[0])
        print(facts_text(releases[0], folders[0]), end="")
        return 0
    print(f"OLD {folders[0].name}\nNEW {folders[1].name}\n")
    report = Report()
    compare(*releases, report)
    if report.failed:
        print(f"\nNEW must not replace OLD. {report.failed} checks failed.")
        return 1
    print("\nNEW may replace OLD under an existing data disk.")
    print(guidance(releases[0]))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        detail = getattr(error, "stderr", None)
        print(f"compare: {error}" + (f"\n{detail.strip()[-600:]}" if isinstance(detail, str) else ""), file=sys.stderr)
        sys.exit(2)
