#!/usr/bin/env -S python3 -B
"""Find nested Android VM components in a trusted, signed set of nine player images."""

import argparse
from collections import Counter
from contextlib import contextmanager
import gzip
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from xml.etree import ElementTree as ET
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import boot_files
import check_virt
import compare
import remix
from sdk_inputs import inventory_hash
import virtualization as virt

# Android CI 17174557. After simg2img, fsck.f2fs found only the root and three quota inodes.
EMPTY_DATA = "b84babcd7cf7ef9bf66d024051b757ae98a45e14ce538f264ebdf879e0bf9a5c"
EROFS = bytes.fromhex("e2e1f5e0")
LZ4 = (bytes.fromhex("02214c18"), bytes.fromhex("04224d18"))
PINNED = {digest: name for name, (_, digest) in virt.BINARIES.items()}
FULL_NAMES = {Path(path).name for path in check_virt.FULL} | {
    "service-compos.jar", "features_com.android.virt.xml", "early_virtmgr", "vmnic",
    "cidata.iso", "linux_vm_manager",
}

# Android CI 17174557. The module names below apply only to these ELF paths and bytes.
MICRODROID = (virt.SYSTEM + "!/", "etc/microdroid_initrd_normal.img!/", "etc/microdroid_initrd_debuggable.img!/")
ELF_INVENTORY = "e9339393fe2410d7b18d8117ec5539a0ea71f199729184b1d4a19259a88d60de"
MODULE_INFO = "4485fd1fea3b8f92b1de545e20967b62a279c305ef7f49926a07318db9e66bf7"
MANIFEST = "7517f70efaad9ec5c712d70ee8754df3496a9f46fc71843295128c8c2c310c62"
MODULE_NAMES = {
    "system/bin/apexd": "apexd.microdroid", "system/bin/e2fsck": "e2fsck.microdroid",
    "system/bin/mke2fs": "mke2fs.microdroid", "system/bin/resize2fs": "resize2fs.microdroid",
    "init": "init_first_stage.microdroid", "system/bin/init": "init_second_stage.microdroid",
    "system/bin/init_debug_policy": "microdroid_init_debug_policy", "system/bin/kexec_load": "microdroid_kexec",
    "system/bin/prng_seeder": "prng_seeder_microdroid",
    "bin/crashdump": "microdroid_crashdump", "bin/crash_dump64": "crash_dump",
    "system/bin/bootstrap/linker64": "linker", "bin/linker64": "linker",
    "lib64/bionic/hwasan/libc.so": "libc_hwasan",
    "lib64/bionic/libclang_rt.hwasan-aarch64-android.so": "libclang_rt.hwasan",
}

# Terminal's arm64 guest media comes from a separate Android build. The byte
# ranges below apply only to this exact ISO. See Docs/Licences.md for the source.
CIDATA_BUILD = "16043602"
CIDATA_SHA256 = "8f87aa36f09cb11b1014a971f05e970088d24e0f5c616f983c6d0cf069234cd6"
CIDATA_ELF = {
    "root_files/usr/bin/linux_vm_manager": (178176, 5052928),
    "root_files/usr/lib64/libbase.so": (5236736, 440016),
    "root_files/usr/lib64/libbinder.so": (5677056, 1863704),
    "root_files/usr/lib64/libbinder_ndk.so": (7542784, 296544),
    "root_files/usr/lib64/libbinder_rpc_unstable.so": (7839744, 51352),
    "root_files/usr/lib64/libcutils.so": (7892992, 109528),
    "root_files/usr/lib64/libc_musl.so": (8003584, 1537320),
    "root_files/usr/lib64/libc++.so": (9541632, 1919648),
    "root_files/usr/lib64/liblog.so": (11462656, 81704),
    "root_files/usr/lib64/libutils.so": (11544576, 202016),
}


def candidate(name):
    """Names catch rebuilds. A library with Microdroid in its name ships in both layouts."""
    return name in FULL_NAMES or name.lower().startswith(("microdroid_", "microdroid.", "u-boot", "crosvm"))


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def microdroid_origins(files, inputs):
    """Identify each ELF's build rule. Static dependencies need separate evidence."""
    if inventory_hash(files) != ELF_INVENTORY:
        raise ValueError("Microdroid ELF inventory differs from Android CI 17174557")

    def read(name, expected):
        data = (inputs / name).read_bytes()
        if sha256(data) != expected:
            raise ValueError(f"{name} differs from Android CI 17174557")
        return data

    modules = json.loads(read("module-info.json", MODULE_INFO))
    manifest = ET.fromstring(read("manifest_17174557.xml", MANIFEST))
    projects = {p.attrib["path"]: p.attrib for p in manifest.findall("project")}
    origins = {}
    for path in sorted(files):
        inner = path.rsplit("!/", 1)[-1]
        module = MODULE_NAMES.get(inner, Path(inner).name.removesuffix(".so"))
        path_module = module
        if module == "prng_seeder_microdroid" and module not in modules:
            # module-info.json omits the guest rule. Both seeders share system/security/prng_seeder/Android.bp.
            path_module = "prng_seeder"
        directory, = modules[path_module]["path"]
        root = max((p for p in projects if directory == p or directory.startswith(p + "/")), key=len)
        project = projects[root]
        origins[path] = dict(module=module, directory=directory, project=project["name"], revision=project["revision"])
    return origins


def terminal_media(root, label):
    """Read the regular APK in the checked APEX, even when its directory has a build suffix."""
    apps = [p for p, link in compare.entries(root)
            if not link and check_virt.payload_name(root, p) == check_virt.TERMINAL]
    if len(apps) != 1:
        raise ValueError("expected one Terminal APK in the AVF module")
    with ZipFile(apps[0]) as apk:
        build = virt.member(apk, "assets/cidata.build_id")
        data = virt.member(apk, "assets/cidata.iso")
    if build != (CIDATA_BUILD + "\n").encode() or sha256(data) != CIDATA_SHA256:
        raise ValueError("unreviewed Terminal guest media or build ID")
    programs = {}
    for name, (offset, size) in CIDATA_ELF.items():
        body = memoryview(data)[offset:offset + size]
        if len(body) != size or body[:4] != b"\x7fELF" or body[18:20] != b"\xb7\x00":
            raise ValueError(f"expected an arm64 ELF in Terminal media: {name}")
        programs[name] = dict(size=size, sha256=sha256(body))
    path = f"{label}!/apex_payload.img!/{apps[0].relative_to(root).as_posix()}!/assets/cidata.iso"
    return dict(path=path, buildId=CIDATA_BUILD, size=len(data), sha256=CIDATA_SHA256, programs=programs)


def match(data):
    """Match by content even under another name, including a re-signed Microdroid kernel."""
    digest = sha256(data)
    if digest in PINNED:
        return PINNED[digest]
    if data[-64:-60] == b"AVBf":
        size = int.from_bytes(data[-52:-44], "big")
        if 0 < size < len(data) and sha256(data[:size]) == virt.BINARIES[virt.KERNEL][1]:
            virt.microdroid_image(data, None)
            return virt.KERNEL
    return None


@contextmanager
def materialize(data, name, work):
    """Give a host tool a private input and output path. Never extract to a member name."""
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        path = Path(tmp, name)
        path.write_bytes(data)
        yield path, Path(tmp, "files")


class Inventory:
    def __init__(self, full):
        self.full = full
        self.work = None
        self.counts = Counter()
        self.apexes = {}
        self.partitions = {}
        self.matches = {}
        self.indicators = set()
        self.modules = []

    def tree(self, root, label):
        if root.is_symlink() or not root.is_dir():
            raise ValueError(f"missing extracted filesystem for {label}")
        for path, link in compare.entries(root):
            name = f"{label}!/{path.relative_to(root).as_posix()}"
            if link:
                self.counts["links"] += 1
                if candidate(path.name) or candidate(path.readlink().name):
                    self.indicators.add(name)
            else:
                self.file(name, path.read_bytes())

    def apex(self, label, data):
        with materialize(data, "module.apex", self.work) as (source, root):
            manifest = json.loads(compare.out("deapexer", "info", source))
            name = manifest.get("name") if isinstance(manifest, dict) else None
            if not isinstance(name, str) or not name:
                raise ValueError(f"invalid APEX manifest in {label}")
            self.apexes[label] = name
            compare.out("deapexer", "--debugfs_path", "ota/bin/debugfs_static", "--fsckerofs_path",
                        "ota/bin/fsck.erofs", "extract", source, root)
            if name == compare.VIRTUALIZATION:
                if str(manifest["version"]) != str(virt.MODULE_VERSION):
                    raise ValueError(f"unexpected AVF version in {label}")
                files = check_virt.payload(root, self.full)
                module = dict(path=label, sha256=sha256(data), entries=len(files))
                if self.full:
                    module["terminal"] = terminal_media(root, label)
                    module["microdroid"] = {"elfSha256": {}}
                self.modules.append(module)
            if name == "com.android.compos":
                self.indicators.add(label)
            self.tree(root, label + "!/apex_payload.img")

    def archive(self, label, data):
        self.counts["zip"] += 1
        with ZipFile(BytesIO(data)) as archive:
            names = archive.namelist()
            if len(names) != len(set(names)):
                raise ValueError(f"duplicate archive member in {label}")
            apex = "apex_payload.img" in names
            if apex:
                self.apex(label, data)
            elif label.lower().endswith(".apex"):
                raise ValueError(f"missing APEX payload in {label}")
            if label.lower().endswith(".capex") and "original_apex" not in names:
                raise ValueError(f"missing original APEX in {label}")
            for item in archive.infolist():
                if item.filename != item.orig_filename or (item.is_dir() and item.file_size):
                    raise ValueError(f"invalid archive member in {label}")
                if item.is_dir() or item.filename == "apex_payload.img":
                    continue
                self.file(f"{label}!/{item.filename}", archive.read(item))

    def file(self, label, data):
        self.counts["files"] += 1
        if self.full and self.modules and data.startswith(b"\x7fELF"):
            module = self.modules[0]
            prefix = module["path"] + "!/apex_payload.img!/"
            if label.startswith(prefix) and label[len(prefix):].startswith(MICRODROID):
                path = label[len(prefix):]
                files = module["microdroid"]["elfSha256"]
                if path in files:
                    raise ValueError(f"duplicate Microdroid ELF path: {path}")
                files[path] = sha256(data)
        name = Path(label).name
        binary = match(data)
        if binary:
            self.matches[label] = binary
        if (binary or candidate(name) or
                (data[56:60] == b"ARM\x64" and label != "boot.img!/kernel")):
            self.indicators.add(label)
        lower = name.lower()
        if lower.endswith(".iso") or data[32769:32774] == b"CD001":
            if sha256(data) != CIDATA_SHA256:
                raise ValueError(f"unreviewed ISO image in {label}")
            self.indicators.add(label)
        elif data.startswith((b"PK\x03\x04", b"PK\x05\x06")) or lower.endswith(
                (".apex", ".capex", ".jar", ".apk", ".zip")) or name == "original_apex":
            self.archive(label, data)
        elif data[1024:1028] == EROFS:
            with materialize(data, "nested.img", self.work) as (source, root):
                self.erofs(label, source, root)
        elif data.startswith(LZ4 + (b"070701", b"070702")):
            self.counts["ramdisks"] += 1
            for path, member in boot_files.ramdisk(data):
                self.file(f"{label}!/{path}", member)
        elif data.startswith(b"\x1f\x8b\x08") or lower.endswith(".gz"):
            self.counts["gzip"] += 1
            inner = name[:-3] if lower.endswith(".gz") else "contents"
            self.file(f"{label}!/{inner}", gzip.decompress(data))
        elif lower.endswith(".img") and not data.startswith(b"AVB0"):
            raise ValueError(f"unrecognised nested image in {label}")

    def erofs(self, label, source, root):
        self.counts["erofs"] += 1
        compare.out("fsck.erofs", f"--extract={root}", source)
        self.tree(root, label)

    def scan(self, folder, work):
        """Read the logical partitions left by compare.verified_boot and the three boot images."""
        self.work = work
        data = remix.sha256(folder / "userdata.img")
        if data != EMPTY_DATA:
            raise ValueError("uninspected userdata.img: expected the empty 17174557 template")
        for part in sorted((work / "lp").iterdir()):
            if part.is_symlink() or not part.is_file() or part.suffix != ".img":
                raise ValueError(f"unexpected logical partition {part.name}")
            self.partitions[part.name] = part.stat().st_size
            if self.partitions[part.name]:
                with tempfile.TemporaryDirectory(dir=work) as tmp:
                    self.erofs(part.name, part, Path(tmp, "files"))
        for name in (*compare.PARTITIONS, "system_dlkm", "vendor_dlkm", "odm_dlkm"):
            if not self.partitions.get(name + "_a.img"):
                raise ValueError(f"missing logical partition {name}_a.img")
            if name + "_b.img" not in self.partitions:
                raise ValueError(f"missing logical partition {name}_b.img")
        boot = Counter()
        for label, contents in boot_files.files(folder, work):
            boot[label.rsplit("!/", 1)[0]] += 1
            self.file(label, contents)
        if len(self.modules) != 1:
            raise ValueError(f"expected one AVF module, found {len(self.modules)}")
        if self.full:
            prefix = self.modules[0]["path"] + "!/apex_payload.img!/"
            expected = {prefix + virt.KERNEL: virt.KERNEL, prefix + virt.LOADER: virt.LOADER,
                        prefix + virt.SYSTEM + "!/" + virt.CRASH: virt.CRASH}
            if ("com.android.compos" not in self.apexes.values()
                    or any(self.matches.get(path) != name for path, name in expected.items())):
                raise ValueError("incomplete full AVF inventory")
        elif self.indicators:
            raise ValueError(f"nested VM indicators in reduced build: {sorted(self.indicators)}")
        return dict(scope="Known components, filenames and arm64 images in supported containers only",
                    variant="full" if self.full else "reduced", avf=self.modules[0],
                    userdataSha256=data, logicalPartitions=self.partitions, bootFiles=boot,
                    inspected=self.counts, apexes=self.apexes, binaries=self.matches,
                    indicators=sorted(self.indicators))


def inspect(folder, work, full):
    compare.check_images(folder)
    identity = compare.identity(folder)
    cache = work / "cache" / f"{remix.DEFAULT_BUILD}-{remix.DEFAULT_TARGET}"
    with tempfile.TemporaryDirectory(dir=work, prefix="avf-") as tmp:
        previous = Path.cwd()
        environment = os.environ.copy()
        try:
            os.chdir(tmp)
            os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
            compare.tools(cache, offline=True)
            boot = compare.verified_boot(folder, Path(tmp))
            facts = Inventory(full).scan(folder, Path(tmp))
        finally:
            os.chdir(previous)
            for key in ("HOME", "TMPDIR", "TZ", "JAVA_HOME", "PATH"):
                if key in environment:
                    os.environ[key] = environment[key]
                else:
                    os.environ.pop(key, None)
    compare.check_images(folder)
    if compare.identity(folder) != identity:
        raise ValueError("images changed during the AVF inventory")
    return dict(kind="emulatte-image-avf", format=1, identity=identity, avbKey=boot["key"], **facts)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path, help="directory with the nine signed images")
    parser.add_argument("--work", type=Path, help="release.py work directory with the offline tool cache")
    parser.add_argument("--expect", choices=("full", "reduced"), required=True)
    parser.add_argument("--microdroid-inputs", type=Path, help="directory with CI 17174557 module-info.json and XML")
    args = parser.parse_args(argv)
    if args.microdroid_inputs and args.expect != "full":
        parser.error("--microdroid-inputs requires --expect full")
    folder = args.release.resolve(strict=True)
    work = (args.work or folder.parent).resolve(strict=True)
    if work.is_relative_to(compare.HERE.parents[2]):
        parser.error("choose a work directory outside the repository")
    result = inspect(folder, work, args.expect == "full")
    if args.microdroid_inputs:
        guest = result["avf"]["microdroid"]
        guest["origins"] = microdroid_origins(guest["elfSha256"], args.microdroid_inputs)
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (BadZipFile, EOFError, ZlibError, OSError, ValueError, KeyError, RuntimeError,
            subprocess.CalledProcessError) as error:
        sys.exit(f"virt_inventory: {error}")
