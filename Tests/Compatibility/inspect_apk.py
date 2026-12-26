#!/usr/bin/env python3
"""Inspect Android APK, APKS, and XAPK packages using only the Python standard library.

Reads package size, SHA-256, native ABIs under lib/, engine and version signals,
graphics API usage, and binary AndroidManifest.xml metadata (package, version,
SDK levels, launcher activity, screen orientation, required uses-feature
declarations and versions, OpenGL ES version, GL texture formats, screen
requirements, and required shared/native libraries).
"""

from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import io
import json
import re
import struct
import sys
import zipfile
import zlib
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

CHUNK_SIZE = 262144
STREAM_CHUNK_SIZE = 65536
DEFAULT_MANIFEST = Path(__file__).resolve().parent / "apps.json"

# Explicit safety bounds for inspecting untrusted APK/APKS/XAPK packages.
MAX_ARCHIVE_ENTRIES = 65536
MAX_TOTAL_ARCHIVE_ENTRIES = 65536  # shared cap across outer archive and all nested APKs
MAX_CENTRAL_DIRECTORY_BYTES = 16 * 1024 * 1024  # 16 MiB, read before the entries are counted
MAX_NESTED_APKS = 32
MAX_NESTED_DEPTH = 1
MAX_DECLARED_ENTRY_BYTES = 4 * 1024 * 1024 * 1024  # 4 GiB (e.g. XAPK OBB entry)
MAX_MANIFEST_BYTES = 16 * 1024 * 1024  # 16 MiB
MAX_META_JSON_BYTES = 4 * 1024 * 1024  # 4 MiB
MAX_MEMBER_BYTES = 256 * 1024 * 1024  # 256 MiB per read binary/asset member
MAX_NESTED_APK_BYTES = 512 * 1024 * 1024  # 512 MiB per nested split APK
MAX_TOTAL_READ_BYTES = 512 * 1024 * 1024  # 512 MiB total decompressed bytes read per package
MAX_COMPRESSION_RATIO = 100
COMPRESSION_RATIO_MIN_BYTES = 1024 * 1024  # enforce ratio check above 1 MiB
MAX_AXML_STRINGS = 65536
MAX_AXML_STRING_BYTES = 32 * 1024 * 1024  # 32 MiB decoded per document
MAX_CLASS_NAME_CHARS = 4096  # package plus component name
MAX_AXML_CHUNKS = 200000
MAX_AXML_DEPTH = 128
MAX_ELF_SECTIONS = 4096
MAX_ELF_DYNAMIC_ENTRIES = 4096
MAX_ELF_DYNAMIC_BYTES = MAX_ELF_DYNAMIC_ENTRIES * 16  # 64 KiB
MAX_ELF_STRTAB_BYTES = 16 * 1024 * 1024  # 16 MiB
MAX_ELF_SONAME_BYTES = 512

# Target game and cross-platform engines tracked for corpus coverage.
TARGET_ENGINES: Tuple[str, ...] = (
    "unity",
    "unreal",
    "godot",
    "cocos",
    "libgdx",
    "sdl",
    "flutter",
    "react-native",
    "dotnet",
    "qt",
    "defold",
    "gamemaker",
    "renpy",
    "love",
)

KNOWN_ENGINES: Tuple[str, ...] = TARGET_ENGINES + (
    "arc",
    "allegro",
    "ebitengine",
    "kivy",
    "libretro",
    "gecko",
    "chromium",
    "android-ndk",
    "android-sdk",
)

VALID_ENGINES = frozenset(KNOWN_ENGINES)
VALID_GRAPHICS_APIS = frozenset({"opengl_es", "vulkan", "both", "none"})

CHUNK_STRING_POOL = 0x0001
CHUNK_XML = 0x0003
CHUNK_XML_START_ELEM = 0x0102
CHUNK_XML_END_ELEM = 0x0103
CHUNK_XML_RES_MAP = 0x0180

# Verified against AOSP android-17.0.0_r2 core/res/res/values/public-final.xml.
ANDROID_ATTR_IDS = {
    0x01010003: "name",
    0x0101000E: "enabled",
    0x0101001E: "screenOrientation",
    0x01010202: "targetActivity",
    0x0101020C: "minSdkVersion",
    0x0101021B: "versionCode",
    0x0101021C: "versionName",
    0x0101026C: "anyDensity",
    0x01010270: "targetSdkVersion",
    0x01010271: "maxSdkVersion",
    0x01010281: "glEsVersion",
    0x01010284: "smallScreens",
    0x01010285: "normalScreens",
    0x01010286: "largeScreens",
    0x0101028D: "resizeable",
    0x0101028E: "required",
    0x010102BF: "xlargeScreens",
    0x010102CA: "screenSize",
    0x010102CB: "screenDensity",
    0x01010364: "requiresSmallestWidthDp",
    0x01010365: "compatibleWidthLimitDp",
    0x01010366: "largestWidthLimitDp",
    0x010104F6: "resizeableActivity",
    0x01010519: "version",
    0x01010576: "versionCodeMajor",
}

ORIENTATION_NAMES = {
    -1: "unspecified",
    0: "landscape",
    1: "portrait",
    2: "user",
    3: "behind",
    4: "sensor",
    5: "nosensor",
    6: "sensorLandscape",
    7: "sensorPortrait",
    8: "reverseLandscape",
    9: "reversePortrait",
    10: "fullSensor",
    11: "userLandscape",
    12: "userPortrait",
    13: "fullUser",
    14: "locked",
}

COMPATIBLE_SCREEN_SIZES = {
    200: "small",
    300: "normal",
    400: "large",
    500: "xlarge",
}

SUPPORTS_SCREENS_BOOL_ATTRS = (
    ("smallScreens", "small_screens"),
    ("normalScreens", "normal_screens"),
    ("largeScreens", "large_screens"),
    ("xlargeScreens", "xlarge_screens"),
    ("anyDensity", "any_density"),
    ("resizeable", "resizeable"),
)

SUPPORTS_SCREENS_INT_ATTRS = (
    ("requiresSmallestWidthDp", "requires_smallest_width_dp"),
    ("compatibleWidthLimitDp", "compatible_width_limit_dp"),
    ("largestWidthLimitDp", "largest_width_limit_dp"),
)

VALID_ORIENTATIONS = frozenset(ORIENTATION_NAMES.values())
LANDSCAPE_ORIENTATIONS = frozenset({"landscape", "sensorLandscape", "reverseLandscape", "userLandscape"})
PORTRAIT_ORIENTATIONS = frozenset({"portrait", "sensorPortrait", "reversePortrait", "userPortrait"})


def format_gles_version(packed: int) -> str:
    """Format an Android packed glEsVersion integer (0xMMMMmmmm) as 'major.minor'."""
    major = (packed >> 16) & 0xFFFF
    minor = packed & 0xFFFF
    return f"{major}.{minor}"


def compute_size_and_sha256(path: Path) -> Tuple[int, str]:
    """Return (byte_size, lowercase_sha256_hex) for path."""
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(CHUNK_SIZE)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    return size, digest.hexdigest()


def _parse_string_pool(chunk: bytes, budget: _ReadBudget) -> List[str]:
    if len(chunk) < 28:
        raise ValueError("Truncated AXML string pool header")
    header_size = struct.unpack_from("<H", chunk, 2)[0]
    string_count, _style_count, flags, strings_start, _styles_start = struct.unpack_from(
        "<IIIII", chunk, 8
    )
    if string_count > MAX_AXML_STRINGS:
        raise ValueError(f"AXML string pool count {string_count} exceeds limit {MAX_AXML_STRINGS}")
    if header_size + string_count * 4 > len(chunk) or strings_start > len(chunk):
        raise ValueError("Truncated AXML string pool offsets")
    is_utf8 = bool(flags & 0x100)
    offsets = [
        struct.unpack_from("<I", chunk, header_size + i * 4)[0] for i in range(string_count)
    ]
    strings: List[str] = []
    decoded: Dict[int, str] = {}
    chunk_len = len(chunk)
    for off in offsets:
        if off in decoded:
            strings.append(decoded[off])
            continue
        pos = strings_start + off
        if pos >= chunk_len:
            raise ValueError("AXML string offset out of bounds")
        if is_utf8:
            # UTF-16 code unit count (1 or 2 bytes), then UTF-8 byte count (1 or 2 bytes).
            first = chunk[pos]
            pos += 2 if (first & 0x80) else 1
            if pos >= chunk_len:
                raise ValueError("Truncated AXML UTF-8 string length")
            first = chunk[pos]
            if first & 0x80:
                if pos + 2 > chunk_len:
                    raise ValueError("Truncated AXML UTF-8 string length")
                byte_len = ((first & 0x7F) << 8) | chunk[pos + 1]
                pos += 2
            else:
                byte_len = first
                pos += 1
            if pos + byte_len > chunk_len:
                raise ValueError("Truncated AXML UTF-8 string data")
            budget.consume(byte_len, "AXML strings")
            text = chunk[pos : pos + byte_len].decode("utf-8", errors="replace")
        else:
            if pos + 2 > chunk_len:
                raise ValueError("Truncated AXML UTF-16 string length")
            first = struct.unpack_from("<H", chunk, pos)[0]
            if first & 0x8000:
                if pos + 4 > chunk_len:
                    raise ValueError("Truncated AXML UTF-16 string length")
                second = struct.unpack_from("<H", chunk, pos + 2)[0]
                char_len = ((first & 0x7FFF) << 16) | second
                pos += 4
            else:
                char_len = first
                pos += 2
            if pos + char_len * 2 > chunk_len:
                raise ValueError("Truncated AXML UTF-16 string data")
            budget.consume(char_len * 2, "AXML strings")
            text = chunk[pos : pos + char_len * 2].decode("utf-16-le", errors="replace")
        decoded[off] = text
        strings.append(text)
    return strings


def _decode_value(val_type: int, data: int, raw_idx: int, strings: Sequence[str]) -> Any:
    if val_type == 0x00:
        return None
    if val_type == 0x03:
        return strings[data] if 0 <= data < len(strings) else None
    if val_type in (0x10, 0x11):
        return data - 0x100000000 if data >= 0x80000000 else data
    if val_type == 0x12:
        return data != 0
    if val_type in (0x01, 0x07):
        if raw_idx != 0xFFFFFFFF and 0 <= raw_idx < len(strings):
            return strings[raw_idx]
        return f"@0x{data:08x}"
    if raw_idx != 0xFFFFFFFF and 0 <= raw_idx < len(strings):
        return strings[raw_idx]
    return data


def parse_axml(data: bytes) -> Dict[str, Any]:
    """Parse an Android binary XML (AXML) document into a nested dict tree."""
    if len(data) > MAX_MANIFEST_BYTES:
        raise ValueError(f"AXML document exceeds limit of {MAX_MANIFEST_BYTES} bytes")
    if len(data) < 8:
        raise ValueError("Truncated binary XML document")
    chunk_type, header_size, _total_size = struct.unpack_from("<HHI", data, 0)
    if chunk_type != CHUNK_XML:
        raise ValueError(f"Expected AXML header 0x0003, got 0x{chunk_type:04x}")
    if header_size < 8 or header_size > len(data):
        raise ValueError(f"Invalid AXML header size {header_size}")

    pos = header_size
    strings: List[str] = []
    res_map: List[int] = []
    stack: List[Dict[str, Any]] = []
    root: Optional[Dict[str, Any]] = None
    chunks_seen = 0
    string_budget = _ReadBudget(MAX_AXML_STRING_BYTES)

    while pos + 8 <= len(data):
        chunks_seen += 1
        if chunks_seen > MAX_AXML_CHUNKS:
            raise ValueError(f"AXML chunk count exceeds limit {MAX_AXML_CHUNKS}")
        ctype, chdr, csize = struct.unpack_from("<HHI", data, pos)
        if csize < 8 or chdr < 8 or chdr > csize or pos + csize > len(data):
            raise ValueError(f"Invalid AXML chunk size {csize} at offset {pos}")
        chunk = data[pos : pos + csize]
        if ctype == CHUNK_STRING_POOL:
            strings = _parse_string_pool(chunk, string_budget)
        elif ctype == CHUNK_XML_RES_MAP:
            count = (csize - chdr) // 4
            res_map = list(struct.unpack_from(f"<{count}I", chunk, chdr))
        elif ctype == CHUNK_XML_START_ELEM:
            if chdr + 14 > csize:
                raise ValueError("Truncated AXML start element header")
            _ns_idx, name_idx = struct.unpack_from("<II", chunk, chdr)
            attr_start, attr_size, attr_count = struct.unpack_from("<HHH", chunk, chdr + 8)
            if attr_count > 0 and (attr_size < 20 or chdr + attr_start + attr_count * attr_size > csize):
                raise ValueError("Truncated AXML attribute table")
            elem_name = strings[name_idx] if name_idx < len(strings) else ""
            attrs: Dict[str, Any] = {}
            for i in range(attr_count):
                aoff = chdr + attr_start + i * attr_size
                _a_ns, a_name, a_raw = struct.unpack_from("<III", chunk, aoff)
                _v_size, _v_res0, v_type, v_data = struct.unpack_from("<HBBI", chunk, aoff + 12)
                aname = strings[a_name] if a_name < len(strings) else ""
                rid = res_map[a_name] if a_name < len(res_map) else 0
                key = ANDROID_ATTR_IDS.get(rid, aname)
                val = _decode_value(v_type, v_data, a_raw, strings)
                attrs[key] = val
                if aname and aname != key and aname not in attrs:
                    attrs[aname] = val
            if len(stack) >= MAX_AXML_DEPTH:
                raise ValueError(f"AXML element nesting depth exceeds limit {MAX_AXML_DEPTH}")
            node = {"tag": elem_name, "attrs": attrs, "children": []}
            if stack:
                stack[-1]["children"].append(node)
            else:
                root = node
            stack.append(node)
        elif ctype == CHUNK_XML_END_ELEM:
            if not stack:
                raise ValueError("Unbalanced AXML end element")
            stack.pop()
        pos += csize

    if root is None:
        raise ValueError("Empty binary XML document")
    return root


def _resolve_class_name(package: str, name: str) -> str:
    if not name:
        return ""
    if len(package) + len(name) > MAX_CLASS_NAME_CHARS:
        raise ValueError(f"Class name exceeds limit of {MAX_CLASS_NAME_CHARS} characters")
    if name.startswith("."):
        return package + name
    if "." not in name:
        return package + "." + name
    return name


def _abis_in_zip(archive: zipfile.ZipFile) -> set[str]:
    abis: set[str] = set()
    for name in archive.namelist():
        if name.startswith("lib/") and name.endswith(".so"):
            parts = name.split("/")
            if len(parts) == 3 and parts[1]:
                abis.add(parts[1])
    return abis


class _ReadBudget:
    """Tracks remaining decompressed bytes allowed across a package inspection."""

    def __init__(self, limit: int = MAX_TOTAL_READ_BYTES) -> None:
        self.limit = limit
        self.used = 0

    def consume(self, count: int, label: str) -> None:
        self.used += count
        if self.used > self.limit:
            raise ValueError(
                f"Total decompressed bytes while reading {label} exceeds limit {self.limit}"
            )


def _validate_zip_member_name(name: str) -> None:
    """Reject archive entry names containing traversal, absolute paths, backslashes, or control chars."""
    if not name:
        raise ValueError("Archive contains an empty member name")
    if "\\" in name:
        raise ValueError(f"Archive member contains backslash: {name!r}")
    if name.startswith("/"):
        raise ValueError(f"Archive member is an absolute path: {name!r}")
    if len(name) >= 2 and name[1] == ":" and name[0].isalpha():
        raise ValueError(f"Archive member contains a drive prefix: {name!r}")
    if any(ord(ch) < 32 for ch in name):
        raise ValueError(f"Archive member contains control characters: {name!r}")
    parts = name.split("/")
    if ".." in parts:
        raise ValueError(f"Archive member contains path traversal: {name!r}")


def _validate_archive_entries(archive: zipfile.ZipFile) -> List[zipfile.ZipInfo]:
    """Validate archive entry count, entry names, and declared sizes before reading."""
    infos = archive.infolist()
    seen: set[str] = set()
    if len(infos) > MAX_ARCHIVE_ENTRIES:
        raise ValueError(
            f"Archive contains {len(infos)} entries, exceeding limit {MAX_ARCHIVE_ENTRIES}"
        )
    for info in infos:
        # filename stops at a NUL, so check the name as stored.
        _validate_zip_member_name(info.orig_filename)
        if info.filename in seen:
            raise ValueError(f"Archive member appears twice: {info.filename!r}")
        seen.add(info.filename)
        # zipfile bounds its output only for DEFLATE. One bzip2 read can return gigabytes.
        if info.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            raise ValueError(
                f"Archive member {info.filename!r} uses unsupported compression {info.compress_type}"
            )
        if info.file_size < 0 or info.file_size > MAX_DECLARED_ENTRY_BYTES:
            raise ValueError(
                f"Archive member {info.filename!r} declares size {info.file_size}, "
                f"exceeding limit {MAX_DECLARED_ENTRY_BYTES}"
            )
    return infos


_EOCD_SIG = b"PK\x05\x06"
_EOCD_MIN_SIZE = 22
_MAX_ZIP_COMMENT = 65535
_ZIP64_LOCATOR_SIG = b"PK\x06\x07"
_ZIP64_LOCATOR_SIZE = 20
_ZIP64_EOCD_SIG = b"PK\x06\x06"
_ZIP64_EOCD_MIN_SIZE = 56


def _read_zip_eocd(handle: Any) -> Optional[Tuple[int, int]]:
    """Read (central_directory_entries, central_directory_bytes) from ZIP/ZIP64 end records."""
    handle.seek(0, io.SEEK_END)
    file_size = handle.tell()
    if file_size < _EOCD_MIN_SIZE:
        handle.seek(0)
        return None

    tail_len = min(file_size, _MAX_ZIP_COMMENT + _EOCD_MIN_SIZE)
    tail_start = file_size - tail_len
    handle.seek(tail_start)
    tail = handle.read(tail_len)

    pos = len(tail) - _EOCD_MIN_SIZE
    eocd_pos = -1
    while pos >= 0:
        pos = tail.rfind(_EOCD_SIG, 0, pos + 4)
        if pos == -1:
            break
        if pos + _EOCD_MIN_SIZE <= len(tail):
            comment_len = struct.unpack_from("<H", tail, pos + 20)[0]
            if pos + _EOCD_MIN_SIZE + comment_len == len(tail):
                eocd_pos = pos
                break
        pos -= 1

    if eocd_pos == -1:
        handle.seek(0)
        return None

    cd_entries = struct.unpack_from("<H", tail, eocd_pos + 10)[0]
    cd_size = struct.unpack_from("<I", tail, eocd_pos + 12)[0]
    eocd_abs_offset = tail_start + eocd_pos

    if eocd_abs_offset >= _ZIP64_LOCATOR_SIZE:
        handle.seek(eocd_abs_offset - _ZIP64_LOCATOR_SIZE)
        locator = handle.read(_ZIP64_LOCATOR_SIZE)
        if len(locator) == _ZIP64_LOCATOR_SIZE and locator.startswith(_ZIP64_LOCATOR_SIG):
            z64_offset = struct.unpack_from("<Q", locator, 8)[0]
            if z64_offset + _ZIP64_EOCD_MIN_SIZE <= file_size:
                handle.seek(z64_offset)
                z64 = handle.read(_ZIP64_EOCD_MIN_SIZE)
                if len(z64) == _ZIP64_EOCD_MIN_SIZE and z64.startswith(_ZIP64_EOCD_SIG):
                    z64_entries = struct.unpack_from("<Q", z64, 32)[0]
                    z64_size = struct.unpack_from("<Q", z64, 40)[0]
                    if cd_entries == 0xFFFF or z64_entries > cd_entries:
                        cd_entries = z64_entries
                    if cd_size == 0xFFFFFFFF or z64_size > cd_size:
                        cd_size = z64_size

    handle.seek(0)
    return cd_entries, cd_size


def _open_archive(
    source: Any,
    entries_used: int = 0,
    total_entries_limit: Optional[int] = None,
) -> zipfile.ZipFile:
    """Open a ZIP after checking central directory size and entry count from its end record."""
    handle = open(source, "rb") if isinstance(source, Path) else source
    try:
        eocd = _read_zip_eocd(handle)
    finally:
        if handle is not source:
            handle.close()
    if eocd is not None:
        cd_entries, cd_size = eocd
        if cd_size > MAX_CENTRAL_DIRECTORY_BYTES:
            raise ValueError(
                f"Archive central directory exceeds limit of {MAX_CENTRAL_DIRECTORY_BYTES} bytes"
            )
        if cd_entries > MAX_ARCHIVE_ENTRIES:
            raise ValueError(
                f"Archive contains {cd_entries} entries, exceeding limit {MAX_ARCHIVE_ENTRIES}"
            )
        if total_entries_limit is not None and entries_used + cd_entries > total_entries_limit:
            raise ValueError(
                f"Total archive entries across package exceed limit {total_entries_limit}"
            )
    return zipfile.ZipFile(source, "r")


def _read_zip_member_bounded(
    archive: zipfile.ZipFile,
    info: zipfile.ZipInfo,
    max_bytes: int,
    budget: _ReadBudget,
) -> bytes:
    """Stream one ZIP member into memory with strict size, ratio, and total-budget limits."""
    if info.file_size > max_bytes:
        raise ValueError(
            f"Archive member {info.filename!r} declares {info.file_size} bytes, exceeding limit {max_bytes}"
        )
    if budget.used + info.file_size > budget.limit:
        raise ValueError(
            f"Archive member {info.filename!r} would exceed total read limit {budget.limit}"
        )
    buf = io.BytesIO()
    total = 0
    compress_size = info.compress_size
    with archive.open(info, "r") as stream:
        while True:
            chunk = stream.read(STREAM_CHUNK_SIZE)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise ValueError(
                    f"Archive member {info.filename!r} decompressed past limit {max_bytes}"
                )
            budget.consume(len(chunk), info.filename)
            if total > COMPRESSION_RATIO_MIN_BYTES:
                if compress_size <= 0 or total > compress_size * MAX_COMPRESSION_RATIO:
                    raise ValueError(
                        f"Archive member {info.filename!r} exceeds maximum compression ratio "
                        f"({MAX_COMPRESSION_RATIO}:1)"
                    )
            buf.write(chunk)
    # getvalue shares the buffer; bytes(bytearray) would hold a second copy.
    return buf.getvalue()


def _find_nested_base_apk(
    archive: zipfile.ZipFile,
    info_by_name: Dict[str, zipfile.ZipInfo],
    budget: _ReadBudget,
) -> Optional[str]:
    names = set(info_by_name)
    for candidate in ("base.apk", "splits/base-master.apk"):
        if candidate in names:
            return candidate
    if "manifest.json" in info_by_name:
        try:
            raw_meta = _read_zip_member_bounded(
                archive, info_by_name["manifest.json"], MAX_META_JSON_BYTES, budget
            )
            meta = json.loads(raw_meta.decode("utf-8", errors="replace"))
        except ValueError as exc:
            if "exceed" in str(exc).lower():
                raise
            meta = {}
        if isinstance(meta, dict):
            split_apks = meta.get("split_apks")
            if isinstance(split_apks, list):
                for item in split_apks:
                    if isinstance(item, dict) and item.get("id") == "base":
                        fname = item.get("file")
                        if isinstance(fname, str) and fname in names:
                            return fname
            pkg = meta.get("package_name")
            if isinstance(pkg, str) and f"{pkg}.apk" in names:
                return f"{pkg}.apk"
    apk_members = sorted(n for n in names if n.endswith(".apk") and not Path(n).name.startswith("config."))
    return apk_members[0] if apk_members else None


def _should_read_blob(member: str) -> bool:
    """Return True for APK members worth reading for ELF, Vulkan, and engine version signals."""
    low = member.lower()
    if low.startswith("lib/arm64-v8a/") and low.endswith(".so"):
        return True
    if low in (
        "assets/bin/data/globalgamemanagers",
        "assets/bin/data/data.unity3d",
        "assets/bin/data/boot.config",
    ):
        return True
    if ("renpy" in low) and low.endswith(("vc_version.py", "version.txt", "__init__.py")):
        return True
    if low.endswith(("x-script_version.txt", "script_version.txt")):
        return True
    return False


def _read_package_contents(
    path: Path,
) -> Tuple[bytes, List[str], List[str], Dict[str, bytes]]:
    """Read manifest bytes, sorted ABIs, member file list, and selected binary blobs."""
    budget = _ReadBudget(MAX_TOTAL_READ_BYTES)
    entries_used = 0
    with _open_archive(path, entries_used=entries_used, total_entries_limit=MAX_TOTAL_ARCHIVE_ENTRIES) as archive:
        infos = _validate_archive_entries(archive)
        entries_used += len(infos)
        if entries_used > MAX_TOTAL_ARCHIVE_ENTRIES:
            raise ValueError(
                f"Total archive entries across package exceed limit {MAX_TOTAL_ARCHIVE_ENTRIES}"
            )
        names_list = [info.filename for info in infos]
        info_by_name = {info.filename: info for info in infos}
        if "AndroidManifest.xml" in info_by_name:
            abis = sorted(_abis_in_zip(archive))
            manifest_bytes = _read_zip_member_bounded(
                archive, info_by_name["AndroidManifest.xml"], MAX_MANIFEST_BYTES, budget
            )
            blobs: Dict[str, bytes] = {}
            for info in infos:
                if _should_read_blob(info.filename):
                    blobs[info.filename] = _read_zip_member_bounded(
                        archive, info, MAX_MEMBER_BYTES, budget
                    )
            return manifest_bytes, abis, names_list, blobs

        for info in infos:
            if info.filename.endswith((".apks", ".xapk")):
                raise ValueError(
                    f"Nested archive depth exceeds limit ({MAX_NESTED_DEPTH}) for {info.filename!r}"
                )

        apk_infos = [info for info in infos if info.filename.endswith(".apk")]
        if len(apk_infos) > MAX_NESTED_APKS:
            raise ValueError(
                f"Archive {path.name} contains {len(apk_infos)} nested APKs, exceeding limit {MAX_NESTED_APKS}"
            )
        base_name = _find_nested_base_apk(archive, info_by_name, budget)
        if base_name is None:
            raise ValueError(f"Archive {path.name} contains neither AndroidManifest.xml nor a base APK")

        abis_set: set[str] = set()
        manifest_bytes = None
        all_files: List[str] = list(names_list)
        blobs = {}
        for info in apk_infos:
            nested_bytes = _read_zip_member_bounded(archive, info, MAX_NESTED_APK_BYTES, budget)
            with _open_archive(
                io.BytesIO(nested_bytes),
                entries_used=entries_used,
                total_entries_limit=MAX_TOTAL_ARCHIVE_ENTRIES,
            ) as part:
                part_infos = _validate_archive_entries(part)
                entries_used += len(part_infos)
                if entries_used > MAX_TOTAL_ARCHIVE_ENTRIES:
                    raise ValueError(
                        f"Total archive entries across package exceed limit {MAX_TOTAL_ARCHIVE_ENTRIES}"
                    )
                part_names = [pinfo.filename for pinfo in part_infos]
                part_by_name = {pinfo.filename: pinfo for pinfo in part_infos}
                # Only reject depth > 1 when a nested archive lacks a manifest and wraps archives;
                # legitimate APKs (like App Manager) can bundle .apk files as opaque assets that we never open.
                if "AndroidManifest.xml" not in part_by_name and any(
                    pname.endswith((".apk", ".apks", ".xapk")) for pname in part_names
                ):
                    raise ValueError(
                        f"Nested archive depth exceeds limit ({MAX_NESTED_DEPTH}) inside {info.filename!r}"
                    )
                all_files.extend(part_names)
                abis_set.update(_abis_in_zip(part))
                if info.filename == base_name and "AndroidManifest.xml" in part_by_name:
                    manifest_bytes = _read_zip_member_bounded(
                        part, part_by_name["AndroidManifest.xml"], MAX_MANIFEST_BYTES, budget
                    )
                for pinfo in part_infos:
                    if _should_read_blob(pinfo.filename) and pinfo.filename not in blobs:
                        blobs[pinfo.filename] = _read_zip_member_bounded(
                            part, pinfo, MAX_MEMBER_BYTES, budget
                        )
        if manifest_bytes is None:
            raise ValueError(f"Missing AndroidManifest.xml in {base_name}")
        return manifest_bytes, sorted(abis_set), all_files, blobs


def _read_manifest_and_abis(path: Path) -> Tuple[bytes, List[str]]:
    manifest_bytes, abis, _files, _blobs = _read_package_contents(path)
    return manifest_bytes, abis


def _read_elf64_needed(data: bytes) -> List[str]:
    """Read DT_NEEDED sonames from an ELF64 little-endian shared object with strict bounds."""
    if not data.startswith(b"\x7fELF"):
        return []
    if len(data) < 64:
        raise ValueError(f"Truncated ELF header ({len(data)} bytes)")
    elf_class = data[4]
    elf_data = data[5]
    if elf_class not in (1, 2) or elf_data not in (1, 2):
        raise ValueError(f"Invalid ELF header class={elf_class} data={elf_data}")
    if elf_class != 2 or elf_data != 1:
        return []
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
    if e_shnum > MAX_ELF_SECTIONS:
        raise ValueError(f"ELF section header count {e_shnum} exceeds limit {MAX_ELF_SECTIONS}")
    if e_shnum == 0:
        return []
    if e_shoff == 0 or e_shentsize < 64 or e_shentsize > 1024:
        raise ValueError(
            f"Invalid ELF section header table (e_shoff={e_shoff}, e_shentsize={e_shentsize})"
        )
    sh_table_end = e_shoff + e_shentsize * e_shnum
    if sh_table_end > len(data):
        raise ValueError(
            f"ELF section header table end {sh_table_end} exceeds file size {len(data)}"
        )
    sections: List[Tuple[int, int, int, int]] = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sh_type = struct.unpack_from("<I", data, off + 4)[0]
        sh_offset, sh_size = struct.unpack_from("<QQ", data, off + 24)
        sh_link = struct.unpack_from("<I", data, off + 40)[0]
        sections.append((sh_type, sh_offset, sh_size, sh_link))
    needed: List[str] = []
    dynamic = [section for section in sections if section[0] == 6]  # SHT_DYNAMIC
    if len(dynamic) > 1:
        raise ValueError(f"ELF has {len(dynamic)} dynamic sections")
    for sh_type, sh_offset, sh_size, sh_link in dynamic:
        if sh_size > MAX_ELF_DYNAMIC_BYTES:
            raise ValueError(
                f"ELF SHT_DYNAMIC size {sh_size} exceeds limit {MAX_ELF_DYNAMIC_BYTES}"
            )
        if sh_offset + sh_size > len(data):
            raise ValueError(
                f"ELF SHT_DYNAMIC range [{sh_offset}, {sh_offset + sh_size}) exceeds file size {len(data)}"
            )
        if sh_link == 0 or sh_link >= len(sections):
            raise ValueError(f"ELF SHT_DYNAMIC sh_link {sh_link} out of range")
        _, str_off, str_size, _ = sections[sh_link]
        if str_size > MAX_ELF_STRTAB_BYTES:
            raise ValueError(
                f"ELF string table size {str_size} exceeds limit {MAX_ELF_STRTAB_BYTES}"
            )
        if str_off + str_size > len(data):
            raise ValueError(
                f"ELF string table range [{str_off}, {str_off + str_size}) exceeds file size {len(data)}"
            )
        strtab = data[str_off : str_off + str_size]
        pos = sh_offset
        end_pos = sh_offset + sh_size
        entries_seen = 0
        while pos + 16 <= end_pos:
            entries_seen += 1
            if entries_seen > MAX_ELF_DYNAMIC_ENTRIES:
                raise ValueError(
                    f"ELF dynamic section entries exceed limit {MAX_ELF_DYNAMIC_ENTRIES}"
                )
            d_tag, d_val = struct.unpack_from("<qQ", data, pos)
            pos += 16
            if d_tag == 0:  # DT_NULL
                break
            if d_tag == 1:  # DT_NEEDED
                if d_val >= len(strtab):
                    raise ValueError(
                        f"ELF DT_NEEDED offset {d_val} exceeds string table size {len(strtab)}"
                    )
                nul = strtab.find(b"\x00", d_val)
                if nul == -1:
                    raise ValueError(f"ELF DT_NEEDED string at offset {d_val} is not NUL-terminated")
                if nul - d_val > MAX_ELF_SONAME_BYTES:
                    raise ValueError(
                        f"ELF DT_NEEDED soname length {nul - d_val} exceeds limit {MAX_ELF_SONAME_BYTES}"
                    )
                needed.append(strtab[d_val:nul].decode("utf-8", errors="replace"))
    return needed


def _collect_manifest_signals(root: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    components: set[str] = set()
    meta_names: set[str] = set()
    has_gles_feature = False
    has_vulkan_feature = False
    if not root or root.get("tag") != "manifest":
        return {
            "components": components,
            "meta_names": meta_names,
            "has_gles_feature": False,
            "has_vulkan_feature": False,
        }
    package = str(root.get("attrs", {}).get("package") or "")

    def walk(node: Dict[str, Any]) -> None:
        nonlocal has_gles_feature, has_vulkan_feature
        tag = node.get("tag", "")
        attrs = node.get("attrs", {})
        if tag == "uses-feature":
            fname = attrs.get("name")
            if _parse_int(attrs.get("glEsVersion")) is not None:
                has_gles_feature = True
            if isinstance(fname, str):
                if fname.startswith("android.hardware.vulkan."):
                    has_vulkan_feature = True
                elif fname == "android.hardware.opengles.aep":
                    has_gles_feature = True
        elif tag in ("activity", "activity-alias", "service", "provider", "receiver", "application"):
            raw = attrs.get("name")
            if isinstance(raw, str) and raw:
                components.add(raw)
                if package:
                    components.add(_resolve_class_name(package, raw))
        elif tag == "meta-data":
            mname = attrs.get("name")
            if isinstance(mname, str) and mname:
                meta_names.add(mname)
        for ch in node.get("children", ()):
            walk(ch)

    walk(root)
    return {
        "components": components,
        "meta_names": meta_names,
        "has_gles_feature": has_gles_feature,
        "has_vulkan_feature": has_vulkan_feature,
    }


def _first_regex_match(blobs: Dict[str, bytes], keys: Sequence[str], pattern: bytes, group: int = 1) -> Optional[str]:
    for key in keys:
        raw = blobs.get(key)
        if not raw:
            continue
        match = re.search(pattern, raw)
        if match:
            return match.group(group).decode("utf-8", errors="replace")
    return None


def _matching_blob_keys(blobs: Dict[str, bytes], predicate: Any) -> List[str]:
    return sorted(k for k in blobs if predicate(k.lower()))


def detect_engine(
    file_list: Sequence[str],
    manifest_root: Optional[Dict[str, Any]] = None,
    binary_blobs: Optional[Dict[str, bytes]] = None,
) -> Dict[str, Any]:
    """Detect engine, engine version (if present), and graphics API from APK contents.

    Works on synthetic archive file lists as well as full APKs with manifest and binary data.
    """
    files = [str(f).replace("\\", "/") for f in file_list]
    files_low = [f.lower() for f in files]
    files_low_set = set(files_low)
    so_names = {
        Path(f).name
        for f in files
        if f.startswith("lib/") and f.endswith(".so")
    }
    so_low = {s.lower() for s in so_names}
    blobs = binary_blobs or {}
    msig = _collect_manifest_signals(manifest_root)
    comps = msig["components"]
    comps_low = {c.lower() for c in comps}
    metas_low = {m.lower() for m in msig["meta_names"]}

    def has_comp_prefix(*prefixes: str) -> bool:
        return any(c.startswith(p) for c in comps_low for p in prefixes)

    def has_comp_exact(*names: str) -> bool:
        return any(n in comps_low for n in names)

    def has_file_prefix(*prefixes: str) -> bool:
        return any(f.startswith(p) for f in files_low for p in prefixes)

    engine = "android-sdk"
    version: Optional[str] = None

    # 1. Unity
    if (
        "libunity.so" in so_low
        or ("libil2cpp.so" in so_low and ("libmain.so" in so_low or has_file_prefix("assets/bin/data/")))
        or any(
            f in files_low_set
            for f in (
                "assets/bin/data/globalgamemanagers",
                "assets/bin/data/data.unity3d",
                "assets/bin/data/unity default resources",
                "assets/bin/data/boot.config",
            )
        )
        or has_comp_prefix("com.unity3d.player.")
        or "unity.splash-mode" in metas_low
    ):
        engine = "unity"
        data_keys = _matching_blob_keys(
            blobs, lambda k: k in ("assets/bin/data/globalgamemanagers", "assets/bin/data/data.unity3d")
        )
        lib_keys = _matching_blob_keys(blobs, lambda k: k.endswith("/libunity.so"))
        version = _first_regex_match(
            blobs,
            data_keys + lib_keys,
            rb"((?:20[12][0-9]|6000)\.[0-9]+\.[0-9]+[abfp][0-9]+)",
        )

    # 2. Unreal Engine
    elif (
        "libunreal.so" in so_low
        or "libue4.so" in so_low
        or "assets/ue4commandline.txt" in files_low_set
        or "assets/main.obb.png" in files_low_set
        or has_comp_prefix("com.epicgames.unreal.", "com.epicgames.ue4.")
    ):
        engine = "unreal"
        ue_keys = _matching_blob_keys(blobs, lambda k: k.endswith(("/libue4.so", "/libunreal.so")))
        version = _first_regex_match(
            blobs, ue_keys, rb"\+\+UE[45]\+Release-([0-9]+\.[0-9]+(?:\.[0-9]+)?)"
        )
        if version is None:
            if "libunreal.so" in so_low or has_comp_prefix("com.epicgames.unreal."):
                version = "5"
            elif "libue4.so" in so_low or has_comp_prefix("com.epicgames.ue4."):
                version = "4"

    # 3. Godot
    elif (
        "libgodot_android.so" in so_low
        or "libgodot.so" in so_low
        or has_file_prefix("assets/.godot/", "assets/.import/")
        or "assets/project.binary" in files_low_set
        or has_comp_prefix("org.godotengine.godot.", "com.godot.game.")
    ):
        engine = "godot"
        godot_keys = _matching_blob_keys(blobs, lambda k: "libgodot" in k and k.endswith(".so"))
        version = _first_regex_match(
            blobs,
            godot_keys,
            rb"Godot Engine v([0-9]+\.[0-9]+(?:\.[0-9]+)?(?:\.[a-z0-9]+)?)",
        )
        if version is None:
            if has_file_prefix("assets/.godot/"):
                version = "4"
            elif has_file_prefix("assets/.import/"):
                version = "3"

    # 4. Defold
    elif (
        "libdmengine.so" in so_low
        or any(
            f in files_low_set
            for f in (
                "assets/game.dmanifest",
                "assets/game.arcd",
                "assets/game.arci",
                "assets/game.projectc",
            )
        )
        or has_comp_prefix("com.dynamo.android.")
    ):
        engine = "defold"
        dm_keys = _matching_blob_keys(blobs, lambda k: k.endswith("/libdmengine.so"))
        version = _first_regex_match(blobs, dm_keys, rb"Defold ([0-9]+\.[0-9]+\.[0-9]+)")

    # 5. GameMaker
    elif (
        "libyoyo.so" in so_low
        or "assets/game.droid" in files_low_set
        or has_comp_prefix("com.yoyogames.runner.")
    ):
        engine = "gamemaker"
        yy_keys = _matching_blob_keys(blobs, lambda k: k.endswith("/libyoyo.so"))
        version = _first_regex_match(
            blobs, yy_keys, rb"YoYo[^0-9\x00]{0,16}((?:202[0-9]|2)\.[0-9]+\.[0-9]+\.[0-9]+)"
        )

    # 6. Ren'Py
    elif (
        "librenpython.so" in so_low
        or has_file_prefix("assets/x-renpy/", "assets/renpy/")
        or has_comp_prefix("org.renpy.android.")
    ):
        engine = "renpy"
        sv_keys = _matching_blob_keys(
            blobs, lambda k: k.endswith(("x-script_version.txt", "script_version.txt"))
        )
        for key in sv_keys:
            m = re.search(rb"\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*\)", blobs[key])
            if m:
                version = f"{m.group(1).decode()}.{m.group(2).decode()}.{m.group(3).decode()}"
                break
        if version is None:
            rp_keys = _matching_blob_keys(
                blobs, lambda k: k.endswith("/librenpython.so") or ("renpy" in k and k.endswith((".py", ".txt")))
            )
            version = _first_regex_match(
                blobs, rp_keys, rb"Ren'Py ([0-9]+\.[0-9]+(?:\.[0-9]+)?)"
            )

    # 7. LÖVE (Love2D)
    elif (
        "liblove.so" in so_low
        or "libliblove.so" in so_low
        or "assets/game.love" in files_low_set
        or has_comp_prefix("org.love2d.android.")
    ):
        engine = "love"
        love_keys = _matching_blob_keys(blobs, lambda k: k.endswith(("/liblove.so", "/libliblove.so")))
        version = _first_regex_match(blobs, love_keys, rb"\b(1[12]\.[0-9]+(?:\.[0-9]+)?)\b")

    # 8. Cocos (Cocos2d-x, Cocos Creator, and Axmol)
    elif (
        any(
            s in so_low
            for s in (
                "libcocos.so",
                "libcocos2dcpp.so",
                "libcocos2dlua.so",
                "libcocos2djs.so",
                "libcocos2d.so",
                "libcocos2dx.so",
                "libaxmol.so",
            )
        )
        or has_file_prefix("assets/src/cocos-js/", "assets/jsb-adapter/", "assets/axslc/")
        or has_comp_prefix("org.cocos2dx.lib.", "com.cocos.lib.", "dev.axmol.app.")
    ):
        engine = "cocos"
        so_keys = _matching_blob_keys(blobs, lambda k: k.endswith(".so"))
        version = _first_regex_match(
            blobs,
            so_keys,
            rb"(axmol-[0-9]+\.[0-9]+\.[0-9]+|cocos2d-x-[0-9]+\.[0-9]+(?:\.[0-9]+)?)",
        )

    # 9. Flutter
    elif (
        "libflutter.so" in so_low
        or has_file_prefix("assets/flutter_assets/")
        or has_comp_prefix("io.flutter.embedding.android.")
    ):
        engine = "flutter"

    # 10. React Native
    elif (
        any(s in so_low for s in ("libreactnative.so", "libreactnativejni.so", "libhermes.so"))
        or "assets/index.android.bundle" in files_low_set
        or has_comp_prefix("com.facebook.react.")
    ):
        engine = "react-native"

    # 11. Xamarin / .NET / .NET MAUI
    elif (
        any(
            s in so_low
            for s in (
                "libmonodroid.so",
                "libmonosgen-2.0.so",
                "libxamarin-app.so",
                "libmonodroid_bundle_app.so",
                "libsystem.native.so",
            )
        )
        or any(s.startswith("libaot-") and s.endswith(".dll.so") for s in so_low)
        or has_file_prefix("assemblies/")
        or has_comp_exact("mono.monoruntimeprovider", "microsoft.maui.essentials.fileprovider")
    ):
        engine = "dotnet"

    # 12. Qt
    elif (
        any(
            s.startswith(("libqt5core", "libqt6core", "libplugins_platforms_qtforandroid"))
            for s in so_low
        )
        or has_file_prefix("assets/--added-by-androiddeployqt--/")
        or "assets/android_rcc_bundle.rcc" in files_low_set
        or has_comp_prefix("org.qtproject.qt.android.", "org.qtproject.qt5.android.")
        or "android.app.qt_libs_resource_id" in metas_low
    ):
        engine = "qt"
        qt_keys = _matching_blob_keys(
            blobs, lambda k: ("libqt5core" in k or "libqt6core" in k) and k.endswith(".so")
        )
        version = _first_regex_match(blobs, qt_keys, rb"Qt ([56]\.[0-9]+\.[0-9]+)")
        if version is None:
            if any(s.startswith("libqt6") for s in so_low):
                version = "6"
            elif any(s.startswith("libqt5") for s in so_low):
                version = "5"

    # 13. libGDX (exclude standalone libgdx-box2d.so JNI wrappers without libgdx.so)
    elif "libgdx.so" in so_low or has_file_prefix("assets/gdx/"):
        engine = "libgdx"

    # 14. Arc (Anuken's libGDX fork)
    elif "libarc.so" in so_low:
        engine = "arc"

    # 15. Allegro
    elif (
        "liballegro.so" in so_low
        or "liballegro_main.so" in so_low
        or has_comp_prefix("org.liballeg.android.")
    ):
        engine = "allegro"
        al_keys = _matching_blob_keys(blobs, lambda k: k.endswith("/liballegro.so"))
        version = _first_regex_match(blobs, al_keys, rb"\b(5\.[0-9]+\.[0-9]+)\b")

    # 16. Ebitengine (Go)
    elif "libebitenmobile.so" in so_low or any(
        b"hajimehoshi/ebiten" in raw for k, raw in blobs.items() if k.endswith(".so")
    ):
        engine = "ebitengine"
        go_keys = _matching_blob_keys(blobs, lambda k: k.endswith(".so"))
        version = _first_regex_match(
            blobs,
            go_keys,
            rb"hajimehoshi/ebiten(?:/v\d+)?[\t ]+v([0-9]+\.[0-9]+\.[0-9]+)",
        )
        if version is None:
            version = _first_regex_match(blobs, go_keys, rb"hajimehoshi/ebiten/(v[0-9]+)")

    # 17. SDL (dynamic or statically linked)
    elif (
        any(
            s in so_low
            for s in (
                "libsdl3.so",
                "libsdl2.so",
                "libsdl-1.2.so",
                "libsdl.so",
                "libsdl2_image.so",
                "libsdl3_image.so",
            )
        )
        or has_comp_prefix("org.libsdl.app.")
        or any(
            b"SDL_Init\x00" in raw or b"SDL_CreateWindow\x00" in raw
            for k, raw in blobs.items()
            if k.endswith(".so")
        )
    ):
        engine = "sdl"
        dedicated_sdl = _matching_blob_keys(
            blobs, lambda k: k.endswith(".so") and "sdl" in Path(k).name
        )
        version = _first_regex_match(
            blobs,
            dedicated_sdl,
            rb"(?:release-|SDL[_ -]+|libsdl-)([123]\.[0-9]+(?:\.[0-9]+)?)",
        )
        if version is None:
            if "libsdl3.so" in so_low or "libsdl3_image.so" in so_low:
                version = "3"
            elif "libsdl2.so" in so_low or "libsdl2_image.so" in so_low:
                version = "2"
            elif "libsdl-1.2.so" in so_low:
                version = "1.2"

    # 18. Kivy (python-for-android)
    elif has_comp_prefix("org.kivy.android.") or (
        any(s.startswith("libpython") for s in so_low) and "assets/private.tar" in files_low_set
    ):
        engine = "kivy"

    # 19. Libretro
    elif "liblibretrodroid.so" in so_low or any(s.endswith("_libretro_android.so") for s in so_low):
        engine = "libretro"

    # 20. GeckoView
    elif "libxul.so" in so_low:
        engine = "gecko"

    # 21. Chromium
    elif "libchrome.so" in so_low or "libmonochrome.so" in so_low:
        engine = "chromium"

    # 22. NativeActivity (custom NDK without a recognized engine)
    elif has_comp_exact("android.app.nativeactivity"):
        engine = "android-ndk"

    # Graphics API detection from manifest, ELF64 DT_NEEDED, dynamic loader strings, and engine defaults.
    uses_gles = bool(msig["has_gles_feature"])
    uses_vulkan = bool(msig["has_vulkan_feature"])

    for key, raw in blobs.items():
        if not key.endswith(".so"):
            continue
        for dep in _read_elf64_needed(raw):
            if dep.startswith(("libGLES", "libEGL")):
                uses_gles = True
            elif "vulkan" in dep.lower():
                uses_vulkan = True
        if b"libGLESv3.so\x00" in raw or b"libGLESv2.so\x00" in raw or b"libGLESv1_CM.so\x00" in raw or b"libEGL.so\x00" in raw:
            uses_gles = True
        if b"libvulkan.so\x00" in raw or b"vkCreateInstance\x00" in raw:
            uses_vulkan = True

    if engine in ("libgdx", "arc"):
        # libGDX and Arc call OpenGL ES through android.opengl.GLES20 in Java bytecode.
        uses_gles = True

    if uses_gles and uses_vulkan:
        graphics_api = "both"
    elif uses_vulkan:
        graphics_api = "vulkan"
    elif uses_gles:
        graphics_api = "opengl_es"
    else:
        graphics_api = "none"

    return {
        "engine": engine,
        "engine_version": version,
        "graphics_api": graphics_api,
    }


def _parse_bool(raw_value: Any, default: Optional[bool] = None) -> Optional[bool]:
    if raw_value is None:
        return default
    if isinstance(raw_value, bool):
        return raw_value
    if isinstance(raw_value, int):
        return raw_value != 0
    if isinstance(raw_value, str):
        low = raw_value.strip().lower()
        if low == "true":
            return True
        if low == "false":
            return False
    return default


def _parse_int(raw_value: Any) -> Optional[int]:
    if raw_value is None or isinstance(raw_value, bool):
        return None
    if isinstance(raw_value, int):
        return raw_value
    if isinstance(raw_value, str):
        try:
            return int(raw_value.strip(), 0)
        except ValueError:
            return None
    return None


def _orientation_name(raw_value: Any) -> str:
    if raw_value is None:
        return "unspecified"
    if isinstance(raw_value, int):
        return ORIENTATION_NAMES.get(raw_value, f"unknown({raw_value})")
    if isinstance(raw_value, str) and raw_value in VALID_ORIENTATIONS:
        return raw_value
    return "unspecified"


def _parse_manifest_metadata(root: Dict[str, Any], preferred_activity: Optional[str] = None) -> Dict[str, Any]:
    if root.get("tag") != "manifest":
        raise ValueError(f"Unexpected root element: {root.get('tag')}")
    attrs = root["attrs"]
    package = str(attrs.get("package") or "")
    if not package:
        raise ValueError("Manifest is missing package attribute")

    vcode = attrs.get("versionCode")
    vmajor = attrs.get("versionCodeMajor")
    if vcode is not None:
        vcode = int(vcode)
        if vmajor is not None:
            vcode = (int(vmajor) << 32) | (vcode & 0xFFFFFFFF)
    vname = attrs.get("versionName")

    min_sdk: Optional[int] = None
    target_sdk: Optional[int] = None
    max_sdk: Optional[int] = None
    required_features: set[str] = set()
    required_feature_versions: Dict[str, int] = {}
    optional_features: set[str] = set()
    max_required_gles: Optional[int] = None
    required_gl_textures: set[str] = set()
    screen_requirements: Dict[str, Any] = {}
    compatible_screens: List[Dict[str, Any]] = []
    seen_screens: set[Tuple[Any, Any]] = set()
    required_libraries: set[str] = set()
    required_native_libraries: set[str] = set()
    activities_by_name: Dict[str, Dict[str, Any]] = {}
    launchers: List[Dict[str, Any]] = []

    for child in root["children"]:
        tag = child["tag"]
        c_attrs = child["attrs"]
        if tag == "uses-sdk":
            val = _parse_int(c_attrs.get("minSdkVersion"))
            if val is not None:
                min_sdk = val
            val = _parse_int(c_attrs.get("targetSdkVersion"))
            if val is not None:
                target_sdk = val
            val = _parse_int(c_attrs.get("maxSdkVersion"))
            if val is not None:
                max_sdk = val
        elif tag == "uses-feature":
            is_required = bool(_parse_bool(c_attrs.get("required"), default=True))
            fname = c_attrs.get("name")
            gles = _parse_int(c_attrs.get("glEsVersion"))
            fver = _parse_int(c_attrs.get("version"))
            if gles is not None and is_required:
                if max_required_gles is None or gles > max_required_gles:
                    max_required_gles = gles
            if isinstance(fname, str) and fname:
                if is_required:
                    required_features.add(fname)
                    if fver is not None:
                        prev = required_feature_versions.get(fname)
                        if prev is None or fver > prev:
                            required_feature_versions[fname] = fver
                else:
                    optional_features.add(fname)
        elif tag == "supports-gl-texture":
            tname = c_attrs.get("name")
            if isinstance(tname, str) and tname:
                required_gl_textures.add(tname)
        elif tag == "supports-screens":
            for attr_name, key in SUPPORTS_SCREENS_BOOL_ATTRS:
                val = _parse_bool(c_attrs.get(attr_name), default=None)
                if val is not None:
                    screen_requirements[key] = val
            for attr_name, key in SUPPORTS_SCREENS_INT_ATTRS:
                val = _parse_int(c_attrs.get(attr_name))
                if val is not None and val > 0:
                    screen_requirements[key] = val
        elif tag == "compatible-screens":
            for sc in child["children"]:
                if sc["tag"] != "screen":
                    continue
                s_raw = sc["attrs"].get("screenSize")
                d_raw = sc["attrs"].get("screenDensity")
                if isinstance(s_raw, int):
                    s_val: Any = COMPATIBLE_SCREEN_SIZES.get(s_raw, str(s_raw))
                elif isinstance(s_raw, str):
                    s_val = s_raw
                else:
                    continue
                if isinstance(d_raw, int) and not isinstance(d_raw, bool):
                    d_val: Any = d_raw
                elif isinstance(d_raw, str) and d_raw:
                    d_val = d_raw
                else:
                    continue
                entry = {"size": s_val, "density": d_val}
                if (s_val, d_val) not in seen_screens:
                    seen_screens.add((s_val, d_val))
                    compatible_screens.append(entry)
        elif tag == "application":
            for ac in child["children"]:
                if ac["tag"] == "uses-library":
                    lname = ac["attrs"].get("name")
                    if isinstance(lname, str) and lname and _parse_bool(ac["attrs"].get("required"), default=True):
                        required_libraries.add(lname)
                elif ac["tag"] == "uses-native-library":
                    lname = ac["attrs"].get("name")
                    if isinstance(lname, str) and lname and _parse_bool(ac["attrs"].get("required"), default=True):
                        required_native_libraries.add(lname)
                elif ac["tag"] == "activity":
                    cname = _resolve_class_name(package, str(ac["attrs"].get("name") or ""))
                    if cname:
                        activities_by_name[cname] = ac
            for ac in child["children"]:
                if ac["tag"] not in ("activity", "activity-alias"):
                    continue
                cname = _resolve_class_name(package, str(ac["attrs"].get("name") or ""))
                enabled_default = bool(_parse_bool(ac["attrs"].get("enabled"), default=True))
                orient_raw = ac["attrs"].get("screenOrientation")
                target_act = None
                if ac["tag"] == "activity-alias":
                    tname = _resolve_class_name(package, str(ac["attrs"].get("targetActivity") or ""))
                    target_act = tname or None
                    if orient_raw is None and tname in activities_by_name:
                        orient_raw = activities_by_name[tname]["attrs"].get("screenOrientation")
                orient = _orientation_name(orient_raw)
                for flt in ac["children"]:
                    if flt["tag"] != "intent-filter":
                        continue
                    actions = [x["attrs"].get("name") for x in flt["children"] if x["tag"] == "action"]
                    cats = [x["attrs"].get("name") for x in flt["children"] if x["tag"] == "category"]
                    if "android.intent.action.MAIN" in actions and "android.intent.category.LAUNCHER" in cats:
                        launchers.append(
                            {
                                "activity": cname,
                                "tag": ac["tag"],
                                "target": target_act,
                                "enabled": enabled_default,
                                "orientation": orient,
                            }
                        )
                        break

    if compatible_screens:
        screen_requirements["compatible_screens"] = sorted(
            compatible_screens, key=lambda item: (str(item["size"]), str(item["density"]))
        )

    chosen = None
    if preferred_activity:
        for item in launchers:
            if item["activity"] == preferred_activity:
                chosen = item
                break
        if chosen is None and preferred_activity in activities_by_name:
            orient = _orientation_name(activities_by_name[preferred_activity]["attrs"].get("screenOrientation"))
            chosen = {
                "activity": preferred_activity,
                "tag": "activity",
                "target": None,
                "enabled": True,
                "orientation": orient,
            }
    if chosen is None:
        enabled_launchers = [item for item in launchers if item["enabled"]]
        chosen = enabled_launchers[0] if enabled_launchers else (launchers[0] if launchers else None)

    gles_hex = f"0x{max_required_gles:08x}" if max_required_gles is not None else None
    gles_str = format_gles_version(max_required_gles) if max_required_gles is not None else None

    return {
        "package_name": package,
        "version_name": str(vname) if vname is not None else None,
        "version_code": vcode,
        "min_sdk": min_sdk,
        "target_sdk": target_sdk,
        "max_sdk": max_sdk,
        "launcher_activity": chosen["activity"] if chosen else None,
        "orientation": chosen["orientation"] if chosen else "unspecified",
        "launchers": launchers,
        "required_features": sorted(required_features),
        "required_feature_versions": {k: required_feature_versions[k] for k in sorted(required_feature_versions)},
        "optional_features": sorted(optional_features),
        "gles_version": gles_hex,
        "required_gles_version": gles_str,
        "required_gl_textures": sorted(required_gl_textures),
        "screen_requirements": screen_requirements,
        "required_libraries": sorted(required_libraries),
        "required_native_libraries": sorted(required_native_libraries),
    }


def inspect_apk(path: Path, preferred_activity: Optional[str] = None) -> Dict[str, Any]:
    """Inspect an APK, APKS, or XAPK file and return its verified metadata dictionary."""
    apk_path = Path(path)
    size, sha256 = compute_size_and_sha256(apk_path)
    try:
        manifest_bytes, abis, file_list, blobs = _read_package_contents(apk_path)
        root = parse_axml(manifest_bytes)
        meta = _parse_manifest_metadata(root, preferred_activity=preferred_activity)
        engine_info = detect_engine(file_list, manifest_root=root, binary_blobs=blobs)
    except (zipfile.BadZipFile, zlib.error, struct.error, EOFError, RuntimeError) as exc:
        # RuntimeError covers encrypted members and JSON nested too deep.
        raise ValueError(f"Invalid package {apk_path.name}: {exc}") from exc
    native_code = "arm64-v8a" if "arm64-v8a" in abis else ("none" if not abis else "unsupported")
    return {
        "file": apk_path.name,
        "size": size,
        "sha256": sha256,
        **meta,
        **engine_info,
        "abis": abis,
        "native_code": native_code,
    }


def summarize_engines(manifest: Dict[str, Any]) -> Dict[str, Any]:
    """Return engine counts and uncovered target engines for an apps.json manifest."""
    apps = manifest.get("apps", [])
    counts = Counter(str(app.get("engine") or "unknown") for app in apps)
    ordered_counts = dict(sorted(counts.items(), key=lambda item: (-item[1], item[0])))
    uncovered = [eng for eng in TARGET_ENGINES if counts.get(eng, 0) == 0]
    under_three = [eng for eng in TARGET_ENGINES if 0 < counts.get(eng, 0) < 3]
    return {
        "total": len(apps),
        "counts": ordered_counts,
        "uncovered_engines": uncovered,
        "under_three_engines": under_three,
    }


def format_engine_summary(summary: Dict[str, Any]) -> str:
    """Format an engine coverage summary as plain text."""
    lines = [f"Engine summary ({summary['total']} apps):"]
    counts = summary["counts"]
    width = max((len(name) for name in counts), default=6)
    for name, count in counts.items():
        lines.append(f"  {name:<{width}}  {count:3d}")
    uncovered = summary["uncovered_engines"]
    lines.append("")
    lines.append(
        "Uncovered target engines: " + (", ".join(uncovered) if uncovered else "none")
    )
    under_three = summary.get("under_three_engines") or []
    if under_three:
        lines.append("Target engines with fewer than 3 apps: " + ", ".join(under_three))
    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Inspect Android APK/APKS/XAPK metadata.")
    parser.add_argument("paths", nargs="*", type=Path, help="APK, APKS, or XAPK file(s) to inspect.")
    parser.add_argument(
        "--activity",
        help="Optional launcher activity name to select when reading orientation.",
    )
    parser.add_argument(
        "--engines",
        action="store_true",
        help="Print engine coverage summary from apps.json instead of inspecting files.",
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=DEFAULT_MANIFEST,
        help="Path to apps.json when using --engines.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="Emit JSON output when using --engines.",
    )
    args = parser.parse_args(argv)
    if args.engines:
        manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
        summary = summarize_engines(manifest)
        if args.as_json:
            print(json.dumps(summary, indent=2))
        else:
            print(format_engine_summary(summary))
        return 0
    if not args.paths:
        parser.error("provide one or more package paths, or pass --engines")
    try:
        results = [inspect_apk(p, preferred_activity=args.activity) for p in args.paths]
    except (OSError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    output = results[0] if len(results) == 1 else results
    print(json.dumps(output, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
