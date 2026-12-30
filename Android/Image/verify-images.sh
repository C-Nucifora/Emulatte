#!/usr/bin/env bash
# Audits a player image folder before anyone tries to boot it. Changes nothing.
#
# Usage: verify-images.sh IMAGE_DIR [TARGET_FILES_ZIP]
#
# Exit 0: no FAIL. Read the WARN and GAP lines.
# Exit 1: at least one FAIL.
# Exit 2: wrong usage, or no Python 3.8 or later.
#
# This reads metadata. It does not verify signatures or authenticity, and a
# pass does not mean the image boots or is ready to ship. See verify-images.md.

set -u

usage() {
  printf 'usage: %s IMAGE_DIR [TARGET_FILES_ZIP]\n' "${0##*/}" >&2
  exit 2
}

if [ $# -lt 1 ] || [ $# -gt 2 ]; then usage; fi
[ -d "$1" ] || { printf '%s: not a folder: %s\n' "${0##*/}" "$1" >&2; usage; }
[ $# -eq 1 ] || [ -f "$2" ] || { printf '%s: not a file: %s\n' "${0##*/}" "$2" >&2; usage; }

if ! python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 8))' 2>/dev/null; then
  printf '%s: needs python3 3.8 or later on PATH\n' "${0##*/}" >&2
  exit 2
fi

# -I keeps Python from importing anything from the current folder.
exec python3 -I - "$@" <<'PYTHON'
import hashlib
import io
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

# The package list in Runtime/ImageStore/Manifest.swift includes userdata.
NAMES = (
    "boot", "init_boot", "vendor_boot", "super", "userdata", "vbmeta",
    "vbmeta_system", "vbmeta_system_dlkm", "vbmeta_vendor_dlkm",
)
# Partitions carrying vbmeta that avo-vmm 8758854 puts on the guest disk
# (cuttlefish.rs, composite_disk).
CHAINABLE = (
    "boot", "init_boot", "vendor_boot",
    "vbmeta_system", "vbmeta_system_dlkm", "vbmeta_vendor_dlkm",
)
# Cuttlefish sets a partition-specific AVB key for these five. Make and
# Soong include vendor_boot's descriptors directly unless it has its own key.
EXPECTED_CHAINS = (
    "boot", "init_boot",
    "vbmeta_system", "vbmeta_system_dlkm", "vbmeta_vendor_dlkm",
)
PRODUCT = "aosp_player_cf_arm64"
PACKAGE = "org.local.emulatte.guest"
DOMAIN = "player_guest_app"
SPARSE_MAGIC = b"\x3a\xff\x26\xed"
# libfs_avb's VBMetaData::kMaxVBMetaSize excludes partition padding.
MAX_VBMETA_SIZE = 64 * 1024

counts = {"FAIL": 0, "WARN": 0, "GAP": 0}


def say(level, message):
    if level in counts:
        counts[level] += 1
    print("%-5s %s" % (level, message))


def round_up(value, to):
    return (value + to - 1) // to * to


class Image:
    """Reads an image as the guest sees it, expanding Android sparse files."""

    def __init__(self, stream):
        self.file = stream
        self.file_size = os.fstat(self.file.fileno()).st_size
        self.segments = None
        self.size = self.file_size
        if self.file.read(4) == SPARSE_MAGIC:
            self._index_sparse()

    def _raw(self, offset, length):
        self.file.seek(offset)
        return self.file.read(length)

    def _index_sparse(self):
        header = self._raw(0, 28)
        if len(header) < 28:
            raise ValueError("truncated sparse header")
        _, major, _, header_size, chunk_size, block, blocks, chunks, _ = struct.unpack(
            "<IHHHHIIII", header)
        if major != 1 or header_size < 28 or chunk_size < 12 or not block or block % 4:
            raise ValueError("unsupported sparse header")
        self.segments = []
        at, position = header_size, 0
        for _ in range(chunks):
            chunk = self._raw(at, 12)
            if len(chunk) < 12:
                raise ValueError("truncated sparse image")
            kind, _, count, total = struct.unpack("<HHII", chunk)
            length = count * block
            sizes = {0xCAC1: length, 0xCAC2: 4, 0xCAC3: 0, 0xCAC4: 4}
            if kind not in sizes:
                raise ValueError("unknown sparse chunk type 0x%04x" % kind)
            data = at + chunk_size
            if total != chunk_size + sizes[kind] or data + sizes[kind] > self.file_size:
                raise ValueError("truncated or inconsistent sparse chunk")
            if kind != 0xCAC4:
                self.segments.append((position, length, kind, data))
                position += length
            at += total
        if position != blocks * block:
            raise ValueError("sparse chunks do not add up to the declared size")
        self.size = position

    def read(self, offset, length):
        if offset < 0 or length < 0 or offset >= self.size:
            return b""
        length = min(length, self.size - offset)
        if self.segments is None:
            return self._raw(offset, length)
        out = bytearray(length)
        for start, span, kind, data in self.segments:
            low, high = max(start, offset), min(start + span, offset + length)
            if low >= high:
                continue
            if kind == 0xCAC1:
                piece = self._raw(data + low - start, high - low)
            elif kind == 0xCAC2:
                skip = (low - start) % 4
                piece = (self._raw(data, 4) * ((high - low) // 4 + 2))[skip:skip + high - low]
            else:
                continue
            out[low - offset:high - offset] = piece
        return bytes(out)


def u32le(data, at):
    return struct.unpack_from("<I", data, at)[0]


def check_header_size(kind, version, size, v3, v4):
    # Packed structures in system/tools/mkbootimg/include/bootimg/bootimg.h.
    if version not in (3, 4):
        raise ValueError("%s header v%d, expected v3 or v4" % (kind, version))
    expected = v3 if version == 3 else v4
    if size != expected:
        raise ValueError("%s v%d header size is %d bytes, expected %d"
                         % (kind, version, size, expected))


def check_boot(name, image, original_size):
    head = image.read(0, 4096)
    if len(head) < 4096 or head[:8] != b"ANDROID!":
        raise ValueError("no ANDROID! boot header")
    kernel, ramdisk, version = u32le(head, 8), u32le(head, 12), u32le(head, 40)
    check_header_size("boot", version, u32le(head, 20), 1580, 1584)
    end = 4096 + round_up(kernel, 4096) + round_up(ramdisk, 4096)
    if version == 4:
        end += round_up(u32le(head, 1580), 4096)  # boot_img_hdr_v4.signature_size
    if end > original_size:
        raise ValueError("boot sections need %d bytes, original image has %d" % (end, original_size))
    if name == "boot":
        if kernel < 64 or image.read(4096 + 56, 4) != b"ARM\x64":
            raise ValueError("the kernel is not an uncompressed arm64 Image")
    elif not ramdisk:
        raise ValueError("no ramdisk")
    return "boot header v%d%s" % (version, ", arm64 kernel" if name == "boot" else "")


def check_vendor_ramdisks(image, table_at, entries, entry_size, ramdisk):
    names, spans = set(), []
    normal_boot = False
    for index in range(entries):
        row = image.read(table_at + index * entry_size, 44)
        size, offset, kind, name = struct.unpack("<III32s", row)
        if offset + size > ramdisk:
            raise ValueError("vendor ramdisk fragment %d extends past the ramdisk" % index)
        name = name.split(b"\0", 1)[0]
        if name in names:
            raise ValueError("duplicate vendor ramdisk name in entry %d" % index)
        names.add(name)
        if size:
            spans.append((offset, offset + size))
            if kind != 2:  # avo-vmm skips recovery fragments.
                normal_boot = True
    if not normal_boot:
        raise ValueError("no vendor ramdisk data for a normal boot")
    # The fragments are concatenated, even if the table lists them out of order.
    end = 0
    for start, stop in sorted(spans):
        if start != end:
            raise ValueError("gap or overlap in vendor ramdisk fragments at byte %d" % start)
        end = stop
    if end != ramdisk:
        raise ValueError("vendor ramdisk fragments cover %d of %d bytes" % (end, ramdisk))


def check_vendor_boot(image, original_size):
    head = image.read(0, 2128)
    if len(head) < 2128 or head[:8] != b"VNDRBOOT":
        raise ValueError("no VNDRBOOT header")
    version, page, ramdisk = u32le(head, 8), u32le(head, 12), u32le(head, 24)
    header_size, dtb = struct.unpack_from("<II", head, 2096)
    check_header_size("vendor boot", version, header_size, 2112, 2128)
    if page not in (2048, 4096, 8192, 16384):  # mkbootimg.py --pagesize
        raise ValueError("unsupported vendor boot page size %d" % page)
    if not ramdisk:
        raise ValueError("empty vendor ramdisk")
    end = round_up(header_size, page) + round_up(ramdisk, page) + round_up(dtb, page)
    if version == 4:
        table, entries, entry, config = struct.unpack_from("<IIII", head, 2112)
        if not entries or entry != 108 or table != entries * entry:
            raise ValueError("vendor ramdisk table has %d bytes for %d entries of %d bytes."
                             " Expected one or more 108-byte entries" % (table, entries, entry))
        table_at = end
        end += round_up(table, page) + round_up(config, page)
    if end > original_size:
        raise ValueError("vendor boot sections need %d bytes, original image has %d"
                         % (end, original_size))
    if version == 4:
        check_vendor_ramdisks(image, table_at, entries, entry, ramdisk)
    else:
        say("WARN", "vendor_boot.img has header v%d, Cuttlefish builds v4" % version)
    return "vendor boot header v%d" % version


def check_super(image):
    if image.read(4096, 4) != b"gDla":
        raise ValueError("no liblp geometry at byte 4096 of the expanded image")
    return "%s liblp image" % ("sparse" if image.segments is not None else "raw")


def check_userdata(image):
    form = "sparse" if image.segments is not None else "raw"
    if image.read(1024, 4) == b"\x10\x20\xf5\xf2":
        return "%s f2fs" % form
    if image.read(1080, 2) == b"\x53\xef":
        say("WARN", "userdata.img is ext4, but the engine selects the f2fs fstab")
    else:
        say("WARN", "userdata.img has no f2fs or ext4 superblock")
    return "%s image" % form


def avb_footer(image):
    """Return the original image size and the extent of any embedded vbmeta."""
    footer_at = image.size - 64
    footer = image.read(footer_at, 64)
    if footer[:4] != b"AVBf":
        return image.size, None, None
    major, _, original, offset, size = struct.unpack_from(">IIQQQ", footer, 4)
    if major > 1:
        raise ValueError("unsupported AVB footer version %d" % major)
    if original > offset:
        raise ValueError("AVB footer places vbmeta at byte %d inside the %d-byte original image"
                         % (offset, original))
    if size < 256 or offset + size > footer_at:
        raise ValueError("AVB footer gives an invalid vbmeta range [%d, %d) before byte %d"
                         % (offset, offset + size, footer_at))
    return original, offset, size


# avbtool.py descriptor layouts. All offsets include the 16-byte common header.
# Tag: description, fixed size, offset and format of lengths, extra NUL bytes.
DESCRIPTORS = {
    0: ("property", 32, 16, ">QQ", 2),
    1: ("hashtree", 180, 104, ">III", 0),
    2: ("hash", 132, 56, ">III", 0),
    3: ("kernel command line", 24, 20, ">I", 0),
    4: ("chain partition", 92, 20, ">II", 0),
}


def chained_partitions(data):
    at = 0
    chains = []
    while at < len(data):
        if len(data) - at < 16:
            raise ValueError("incomplete vbmeta descriptor header at byte %d of the block" % at)
        tag, following = struct.unpack_from(">QQ", data, at)
        end = at + 16 + following
        if end > len(data):
            raise ValueError("vbmeta descriptor runs past its block")
        if following % 8:
            raise ValueError("vbmeta descriptor length %d is not a multiple of 8" % following)
        if tag in DESCRIPTORS:
            kind, fixed, offset, fmt, extra = DESCRIPTORS[tag]
            if at + fixed > end:
                raise ValueError("truncated %s descriptor" % kind)
            lengths = struct.unpack_from(fmt, data, at + offset)
            if round_up(fixed + sum(lengths) + extra, 8) != end - at:
                raise ValueError("inconsistent lengths in %s descriptor" % kind)
            if tag == 4:
                if not struct.unpack_from(">I", data, at + 16)[0]:
                    raise ValueError("chain partition has rollback index location zero")
                if not lengths[0]:
                    raise ValueError("empty chain partition name")
                name = data[at + fixed:at + fixed + lengths[0]]
                try:
                    chains.append(name.decode("utf-8"))
                except UnicodeDecodeError:
                    raise ValueError("invalid UTF-8 in chain partition name")
        at = end
    return chains


def parse_vbmeta(image, offset=0, footer_size=None):
    """Read the vbmeta header and descriptors, excluding partition padding."""
    head = image.read(offset, 256)
    if len(head) < 256 or head[:4] != b"AVB0":
        raise ValueError("no AVB0 vbmeta header at byte %d" % offset)
    auth, aux = struct.unpack_from(">QQ", head, 12)
    size = 256 + auth + aux
    if footer_size is not None and footer_size != size:
        raise ValueError("AVB footer says vbmeta is %d bytes, its header says %d"
                         % (footer_size, size))
    if size > MAX_VBMETA_SIZE:
        raise ValueError("vbmeta exceeds Android's %d-byte limit" % MAX_VBMETA_SIZE)
    if offset + size > image.size:
        raise ValueError("truncated vbmeta")
    if auth % 64 or aux % 64:
        raise ValueError("vbmeta block sizes must be multiples of 64")
    desc, length = struct.unpack_from(">QQ", head, 96)
    if desc + length > aux:
        raise ValueError("vbmeta descriptors extend past the auxiliary block")
    flags = struct.unpack_from(">I", head, 120)[0]
    data = image.read(offset + 256 + auth + desc, length)
    if len(data) != length:
        raise ValueError("truncated vbmeta descriptors")
    return flags, chained_partitions(data)


def check_image(name, image):
    # cuttlefish.rs expands only these writable images.
    if image.segments is not None and name not in ("super", "userdata", "vbmeta"):
        raise ValueError("sparse, but the engine reads this image as raw")
    if name == "super":
        return check_super(image), None
    if name == "userdata":
        return check_userdata(image), None
    if name.startswith("vbmeta"):
        return "vbmeta", parse_vbmeta(image)

    original, offset, size = avb_footer(image)
    if name == "vendor_boot":
        detail = check_vendor_boot(image, original)
    else:
        detail = check_boot(name, image, original)
    return detail, parse_vbmeta(image, offset, size) if offset is not None else None


def check_files(folder):
    metadata = {}
    for name in NAMES:
        path = os.path.join(folder, name + ".img")
        try:
            info = os.lstat(path)
            if stat.S_ISLNK(info.st_mode):
                raise ValueError("symlink, which the app rejects")
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("not a regular file")
            if not info.st_size:
                raise ValueError("empty file")
            with open(path, "rb") as stream:
                detail, metadata[name] = check_image(name, Image(stream))
            say("PASS", "%s.img: %s" % (name, detail))
        except FileNotFoundError:
            say("FAIL", "%s.img is missing" % name)
        except (OSError, ValueError, struct.error) as error:
            say("FAIL", "%s.img: %s" % (name, error))
    return metadata


def find_avbtool():
    explicit = os.environ.get("AVBTOOL")
    if explicit:
        return explicit
    found = shutil.which("avbtool")
    if found:
        return found
    for variable, tail in (("ANDROID_HOST_OUT", "bin/avbtool"),
                           ("ANDROID_BUILD_TOP", "external/avb/avbtool.py")):
        root = os.environ.get(variable)
        if root and os.path.isfile(os.path.join(root, tail)):
            return os.path.join(root, tail)
    return None


def run_avbtool(tool, path):
    command = [sys.executable, "-I", tool] if tool.endswith(".py") else [tool]
    result = subprocess.run(
        command + ["info_image", "--image", os.path.abspath(path)],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        lines = result.stderr.decode("utf-8", "replace").strip().splitlines()
        raise ValueError(lines[-1] if lines else "exit %d" % result.returncode)
    return result.stdout.decode("utf-8", "replace")


def check_chain(folder, metadata):
    if "vbmeta" not in metadata:
        say("GAP", "vbmeta chain not checked, there is no readable vbmeta.img")
        return
    flags, chains = metadata["vbmeta"]
    before = counts["FAIL"]
    say("INFO", "vbmeta.img chains: %s" % (", ".join(chains) or "nothing"))
    if flags:
        say("FAIL", "vbmeta.img has flags %d, the player requires zero" % flags)
    if len(chains) != len(set(chains)):
        say("FAIL", "vbmeta.img chains the same partition twice")

    for name in chains:
        if name not in CHAINABLE:
            hint = ""
            if name == "pvmfw":
                hint = (" Check the player product's PRODUCT_BUILD_PVMFW_IMAGE := false"
                        " override and rebuild.")
            say("FAIL", "vbmeta.img chains '%s', which avo-vmm does not put on the guest disk."
                " First-stage init stops when a chained partition is missing.%s" % (name, hint))
            continue
        if name not in metadata:  # check_files already reported the error.
            continue
        if metadata[name] is None:
            say("FAIL", "chained %s.img has no AVB footer" % name)
            continue
        child_flags, nested = metadata[name]
        if child_flags:
            say("FAIL", "chained %s.img has vbmeta flags %d, Android requires zero"
                % (name, child_flags))
        if nested:
            say("FAIL", "%s.img chains further (%s). avo-vmm digests one level only"
                % (name, ", ".join(nested)))
    missing = [name for name in EXPECTED_CHAINS if name not in chains]
    if missing:
        say("FAIL", "vbmeta.img does not chain %s, unlike the pinned Cuttlefish config"
            % ", ".join(missing))
    if counts["FAIL"] == before and all(name in metadata for name in chains):
        say("PASS", "every chained partition is one avo-vmm serves, with vbmeta of its own")

    tool = find_avbtool()
    if not tool:
        say("GAP", "avbtool not found, so the chain was read by this script only."
            " Set AVBTOOL to cross-check")
        return
    try:
        output = run_avbtool(tool, os.path.join(folder, "vbmeta.img"))
        theirs = re.findall(r"Chain Partition descriptor:\s*\n\s*Partition Name:\s*(\S+)", output)
        if sorted(theirs) != sorted(chains):
            say("FAIL", "avbtool reads a different chain: %s" % (", ".join(theirs) or "nothing"))
            return
        for name in theirs:
            if name in CHAINABLE and metadata.get(name) is not None:
                run_avbtool(tool, os.path.join(folder, name + ".img"))
        say("PASS", "avbtool info_image agrees on the chain")
    except (OSError, ValueError) as error:
        say("FAIL", "avbtool info_image failed: %s" % error)


def unique_zip_names(archive):
    names = set()
    for name in archive.namelist():
        if name in names:
            raise zipfile.BadZipFile("duplicate entry %r" % name)
        names.add(name)
    return names


def digest(stream):
    hasher = hashlib.sha256()
    for block in iter(lambda: stream.read(1 << 20), b""):
        hasher.update(block)
    return hasher.digest()


def check_match(folder, archive, names):
    wanted = [name for name in NAMES if name != "super"] + ["pvmfw"]
    matched, complete = 0, True
    for name in wanted:
        path = os.path.join(folder, name + ".img")
        try:
            info = os.lstat(path)
        except FileNotFoundError:
            if name != "pvmfw":  # The only optional image in this comparison.
                complete = False
            continue
        # check_files already reported invalid required paths. Do not read a link's target.
        if not stat.S_ISREG(info.st_mode):
            complete = False
            continue
        entry = "IMAGES/%s.img" % name
        if entry not in names:
            complete = False
            say("WARN", "%s is not in target_files, so %s.img is unmatched" % (entry, name))
            continue
        same = archive.getinfo(entry).file_size == info.st_size
        if same:
            with archive.open(entry) as theirs, open(path, "rb") as ours:
                same = digest(theirs) == digest(ours)
        if same:
            matched += 1
        else:
            complete = False
            say("FAIL", "%s.img differs from %s. Use the img and target_files zips of one build"
                % (name, entry))
    if matched and complete:
        say("PASS", "%d images are byte-identical to target_files IMAGES/" % matched)
    say("GAP", "super.img is not compared. The checks below read the target_files partition trees")


def read_props(archive, names):
    props = {}
    for entry in sorted(names):
        if entry.startswith("IMAGES/"):
            continue
        if entry.rsplit("/", 1)[-1] not in ("build.prop", "prop.default", "default.prop"):
            continue
        values = props.setdefault(entry, {})
        for line in archive.read(entry).decode("utf-8", "replace").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                key, value = line.split("=", 1)
                # Keep every value, so a later safe line cannot hide an unsafe one.
                values.setdefault(key.rstrip("? "), []).append(value.strip())
    return props


def check_props(archive, names):
    props = read_props(archive, names)
    system = props.get("SYSTEM/build.prop")
    if system is None:
        say("FAIL", "target_files has no SYSTEM/build.prop")
        return
    every = [(entry, key, value) for entry, values in props.items()
             for key, found in values.items() for value in found]

    before = counts["FAIL"]
    if system.get("ro.build.type") != ["user"]:
        say("FAIL", "SYSTEM/build.prop ro.build.type is %s, not user"
            % system.get("ro.build.type", ["unset"])[0])
    if "0" not in system.get("ro.debuggable", []):
        say("FAIL", "SYSTEM/build.prop does not set ro.debuggable=0")
    for entry, key, value in every:
        if key == "ro.debuggable" and value != "0":
            say("FAIL", "%s sets ro.debuggable=%s" % (entry, value))
        elif re.match(r"ro\.(\w+\.)?build\.type$", key) and value != "user":
            if entry != "SYSTEM/build.prop" or key != "ro.build.type":
                say("FAIL", "%s sets %s=%s" % (entry, key, value))
    found = []
    for entry, partition in (("PRODUCT/etc/build.prop", "product"), ("VENDOR/build.prop", "vendor")):
        key = "ro.product.%s.name" % partition
        found += [(entry, value) for value in props.get(entry, {}).get(key, [])]
    if not found:
        say("FAIL", "no product or vendor product name in target_files")
    for entry, value in found:
        if value != PRODUCT:
            say("FAIL", "%s names product %s, not %s" % (entry, value, PRODUCT))
    if counts["FAIL"] == before:
        say("PASS", "%s user build with ro.debuggable=0" % PRODUCT)

    before = counts["FAIL"]
    for entry, key, value in every:
        if key == "ro.adb.secure" and value != "1":
            say("FAIL", "%s sets ro.adb.secure=%s" % (entry, value))
        elif key in ("persist.adb.tcp.port", "service.adb.tcp.port") and value not in ("", "0", "-1"):
            say("FAIL", "%s sets %s=%s" % (entry, key, value))
        elif key == "service.adb.listen_addrs" and value:
            say("FAIL", "%s sets %s=%s" % (entry, key, value))
        elif key == "persist.sys.usb.config" and "adb" in value.split(","):
            say("FAIL", "%s turns USB adb on (%s=%s)" % (entry, key, value))
        elif key == "remote_provisioning.hostname" and "preprod" in value:
            say("WARN", "%s points provisioning at %s. Is cuttlefish.patch applied?" % (entry, value))
    for entry in sorted(names):
        base = entry.rstrip("/").rsplit("/", 1)[-1]
        if entry.startswith("IMAGES/"):
            continue
        if base.startswith("set_adb"):
            say("FAIL", "%s: set_adb turns adb on at every boot. Apply cuttlefish.patch" % entry)
        elif (base in ("force_debuggable", "adb_debug.prop")
              and entry.startswith(("BOOT/RAMDISK/", "INIT_BOOT/RAMDISK/", "VENDOR_BOOT/RAMDISK"))):
            say("FAIL", "%s: debug ramdisk file in a user build" % entry)
    if not any(key == "ro.adb.secure" and value == "1" for _, key, value in every):
        say("WARN", "no ro.adb.secure=1 in any property file")
    if counts["FAIL"] == before:
        say("PASS", "no set_adb, debug ramdisk file or insecure adb property found")


def text_of(archive, names, entry, why):
    if entry not in names:
        say("FAIL", "%s is missing. %s" % (entry, why))
        return None
    return archive.read(entry).decode("utf-8", "replace")


def is_arm64_elf(data):
    return data[:6] == b"\x7fELF\x02\x01" and data[18:20] == b"\xb7\x00"


def check_service(archive, names):
    apk_entry = "SYSTEM_EXT/priv-app/EmulatteGuestService/EmulatteGuestService.apk"
    library = "libplayerguest_jni.so"
    native = None
    apk_unreadable = False
    if apk_entry not in names:
        say("FAIL", "%s is missing" % apk_entry)
    else:
        try:
            with zipfile.ZipFile(io.BytesIO(archive.read(apk_entry))) as apk:
                inside = unique_zip_names(apk)
                manifest = apk.read("AndroidManifest.xml") if "AndroidManifest.xml" in inside else b""
                if PACKAGE.encode() not in manifest and PACKAGE.encode("utf-16-le") not in manifest:
                    say("FAIL", "EmulatteGuestService.apk has no manifest naming %s" % PACKAGE)
                else:
                    say("PASS", "EmulatteGuestService.apk is a priv-app for %s" % PACKAGE)
                if "classes.dex" not in inside:
                    say("WARN", "EmulatteGuestService.apk has no classes.dex")
                if "lib/arm64-v8a/" + library in inside:
                    native = apk.read("lib/arm64-v8a/" + library)
        except (zipfile.BadZipFile, KeyError) as error:
            apk_unreadable = True
            say("FAIL", "EmulatteGuestService.apk: %s" % error)

    if "SYSTEM_EXT/lib64/" + library in names:
        native = archive.read("SYSTEM_EXT/lib64/" + library)
    if native is None and apk_unreadable:
        say("GAP", "could not check %s inside the APK" % library)
    elif native is None:
        say("FAIL", "%s is in neither SYSTEM_EXT/lib64 nor the APK" % library)
    elif not is_arm64_elf(native):
        say("FAIL", "%s is not an arm64 ELF library" % library)
    else:
        say("PASS", "%s is arm64" % library)

    entry = "SYSTEM_EXT/etc/permissions/privapp-permissions-%s.xml" % PACKAGE
    text = text_of(archive, names, entry, "Privileged permissions need this allowlist")
    if text is not None:
        try:
            allowed = {item.get("name")
                       for block in ET.fromstring(text).findall("privapp-permissions")
                       if block.get("package") == PACKAGE for item in block.findall("permission")}
            lacking = [p for p in ("android.permission.REBOOT",
                                   "android.permission.START_ACTIVITIES_FROM_BACKGROUND")
                       if p not in allowed]
            if lacking:
                say("FAIL", "%s does not allow %s" % (entry, ", ".join(lacking)))
            else:
                say("PASS", "privapp allowlist is present")
        except ET.ParseError as error:
            say("FAIL", "%s: %s" % (entry, error))

    before = counts["FAIL"]
    policy = text_of(archive, names, "SYSTEM_EXT/etc/selinux/system_ext_sepolicy.cil",
                     "The service needs its SELinux domain to listen on vsock")
    if policy is not None:
        # Match declarations, ignoring CIL comments and quoted text as in source_policy.py.
        rules = re.sub(r';[^\r\n]*|"[^"\r\n]*"', " ", policy)
        if not re.search(r"\(\s*type\s+%s\s*\)" % DOMAIN, rules):
            say("FAIL", "system_ext_sepolicy.cil does not declare %s" % DOMAIN)
        elif not re.search(r"\(\s*allow\s+%s\s+self\s+\(\s*vsock_socket\b" % DOMAIN, rules):
            say("WARN", "no vsock_socket rule for %s found in system_ext_sepolicy.cil" % DOMAIN)
    contexts = text_of(archive, names, "SYSTEM_EXT/etc/selinux/system_ext_seapp_contexts",
                       "Without it the app runs as platform_app")
    if contexts is not None:
        wanted = {"name=" + PACKAGE, "domain=" + DOMAIN}
        if not any(wanted <= set(line.split()) for line in contexts.splitlines()
                   if not line.lstrip().startswith("#")):
            say("FAIL", "system_ext_seapp_contexts does not put %s in %s" % (PACKAGE, DOMAIN))
    if counts["FAIL"] == before:
        say("PASS", "SELinux sources map the service to %s" % DOMAIN)


def check_input(archive, names):
    entry = "VENDOR/etc/input-port-associations.xml"
    if "ODM/etc/input-port-associations.xml" in names:
        say("FAIL", "ODM/etc/input-port-associations.xml would replace the vendor file")
    text = text_of(archive, names, entry, "Touches on every display would go to display 0")
    if text is None:
        return
    try:
        root = ET.fromstring(text)
    except ET.ParseError as error:
        say("FAIL", "%s: %s" % (entry, error))
        return
    ports = [(port.get("display"), port.get("input")) for port in root.findall("port")]
    # Android/Image/input/README.md, "How the input keys are made".
    expected = [
        (str(n), hashlib.sha1(
            (":1af4:%04x:uniqueId:avo_touch_screen_%d" % (0x100 + n, n)).encode()).hexdigest())
        for n in range(16)
    ]
    if root.tag != "ports" or sorted(ports, key=str) != sorted(expected, key=str):
        say("FAIL", "%s does not map the engine's 16 touchscreens to ports 0 to 15" % entry)
    else:
        say("PASS", "input ports map all 16 touchscreens")


def main():
    folder = sys.argv[1]
    metadata = check_files(folder)
    check_chain(folder, metadata)
    if len(sys.argv) < 3:
        say("GAP", "no target_files zip: build type, adb, guest service, SELinux and input"
            " configuration are not checked")
    else:
        try:
            with zipfile.ZipFile(sys.argv[2]) as archive:
                names = unique_zip_names(archive)
                check_match(folder, archive, names)
                check_props(archive, names)
                check_service(archive, names)
                check_input(archive, names)
                say("GAP", "not checked: the compiled SELinux binary, the framework display"
                    " overlay and who signed the APK")
        except Exception as error:  # A damaged zip raises many different types.
            say("FAIL", "could not read target_files: %s: %s" % (type(error).__name__, error))

    print()
    print("%d failed, %d warnings, %d not checked" % (counts["FAIL"], counts["WARN"], counts["GAP"]))
    print("Metadata checks only. No signature or authenticity was verified, and this says nothing"
          " about whether the image boots or is fit to ship.")
    return 1 if counts["FAIL"] else 0


sys.exit(main())
PYTHON
