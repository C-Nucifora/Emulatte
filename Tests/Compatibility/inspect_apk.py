#!/usr/bin/env python3
"""Inspect Android APK and APKS packages using only the Python standard library.

Reads package size, SHA-256, native ABIs under lib/, and binary AndroidManifest.xml
metadata (package, version, SDK levels, launcher activity, screen orientation,
required uses-feature declarations and versions, OpenGL ES version, GL texture
formats, screen requirements, and required shared/native libraries).
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import struct
import sys
import zipfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

CHUNK_SIZE = 262144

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


def _parse_string_pool(chunk: bytes) -> List[str]:
    if len(chunk) < 28:
        raise ValueError("Truncated AXML string pool header")
    header_size = struct.unpack_from("<H", chunk, 2)[0]
    string_count, _style_count, flags, strings_start, _styles_start = struct.unpack_from(
        "<IIIII", chunk, 8
    )
    is_utf8 = bool(flags & 0x100)
    offsets = [
        struct.unpack_from("<I", chunk, header_size + i * 4)[0] for i in range(string_count)
    ]
    strings: List[str] = []
    for off in offsets:
        pos = strings_start + off
        if is_utf8:
            # UTF-16 code unit count (1 or 2 bytes), then UTF-8 byte count (1 or 2 bytes).
            first = chunk[pos]
            pos += 2 if (first & 0x80) else 1
            first = chunk[pos]
            if first & 0x80:
                byte_len = ((first & 0x7F) << 8) | chunk[pos + 1]
                pos += 2
            else:
                byte_len = first
                pos += 1
            text = chunk[pos : pos + byte_len].decode("utf-8", errors="replace")
        else:
            first = struct.unpack_from("<H", chunk, pos)[0]
            if first & 0x8000:
                second = struct.unpack_from("<H", chunk, pos + 2)[0]
                char_len = ((first & 0x7FFF) << 16) | second
                pos += 4
            else:
                char_len = first
                pos += 2
            text = chunk[pos : pos + char_len * 2].decode("utf-16-le", errors="replace")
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
    if len(data) < 8:
        raise ValueError("Truncated binary XML document")
    chunk_type, header_size, _total_size = struct.unpack_from("<HHI", data, 0)
    if chunk_type != CHUNK_XML:
        raise ValueError(f"Expected AXML header 0x0003, got 0x{chunk_type:04x}")

    pos = header_size
    strings: List[str] = []
    res_map: List[int] = []
    stack: List[Dict[str, Any]] = []
    root: Optional[Dict[str, Any]] = None

    while pos + 8 <= len(data):
        ctype, chdr, csize = struct.unpack_from("<HHI", data, pos)
        if csize < 8 or pos + csize > len(data):
            raise ValueError(f"Invalid AXML chunk size {csize} at offset {pos}")
        chunk = data[pos : pos + csize]
        if ctype == CHUNK_STRING_POOL:
            strings = _parse_string_pool(chunk)
        elif ctype == CHUNK_XML_RES_MAP:
            count = (csize - chdr) // 4
            res_map = list(struct.unpack_from(f"<{count}I", chunk, chdr))
        elif ctype == CHUNK_XML_START_ELEM:
            _ns_idx, name_idx = struct.unpack_from("<II", chunk, chdr)
            attr_start, attr_size, attr_count = struct.unpack_from("<HHH", chunk, chdr + 8)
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


def _read_manifest_and_abis(path: Path) -> Tuple[bytes, List[str]]:
    with zipfile.ZipFile(path, "r") as archive:
        names = set(archive.namelist())
        if "AndroidManifest.xml" in names:
            return archive.read("AndroidManifest.xml"), sorted(_abis_in_zip(archive))

        # Split APKS bundle: read base.apk manifest and union ABIs across APK parts.
        base_name = None
        for candidate in ("base.apk", "splits/base-master.apk"):
            if candidate in names:
                base_name = candidate
                break
        if base_name is None:
            raise ValueError(f"Archive {path.name} contains neither AndroidManifest.xml nor base.apk")

        abis: set[str] = set()
        manifest_bytes: Optional[bytes] = None
        for member in archive.namelist():
            if not member.endswith(".apk"):
                continue
            with zipfile.ZipFile(io.BytesIO(archive.read(member)), "r") as part:
                abis.update(_abis_in_zip(part))
                if member == base_name:
                    manifest_bytes = part.read("AndroidManifest.xml")
        if manifest_bytes is None:
            raise ValueError(f"Missing AndroidManifest.xml in {base_name}")
        return manifest_bytes, sorted(abis)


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
                if entry not in compatible_screens:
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
    """Inspect an APK or APKS file and return its verified metadata dictionary."""
    apk_path = Path(path)
    size, sha256 = compute_size_and_sha256(apk_path)
    manifest_bytes, abis = _read_manifest_and_abis(apk_path)
    root = parse_axml(manifest_bytes)
    meta = _parse_manifest_metadata(root, preferred_activity=preferred_activity)
    native_code = "arm64-v8a" if "arm64-v8a" in abis else ("none" if not abis else "unsupported")
    return {
        "file": apk_path.name,
        "size": size,
        "sha256": sha256,
        **meta,
        "abis": abis,
        "native_code": native_code,
    }


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Inspect Android APK/APKS metadata.")
    parser.add_argument("paths", nargs="+", type=Path, help="APK or APKS file(s) to inspect.")
    parser.add_argument(
        "--activity",
        help="Optional launcher activity name to select when reading orientation.",
    )
    args = parser.parse_args(argv)
    results = [inspect_apk(p, preferred_activity=args.activity) for p in args.paths]
    output = results[0] if len(results) == 1 else results
    print(json.dumps(output, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
