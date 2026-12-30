#!/usr/bin/env python3
"""Predict which compatibility-corpus apps can run on a probed Android guest.

Reads Tests/Compatibility/apps.json and a schema 1 or 2 JSON report from Tests/Probe,
compares each app's APK-declared requirements against the exact probe fields that
answer them, and prints one line per app plus a summary by reason.

Uses the standard library and exits 0 on valid inputs.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections import Counter
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

COMPAT_DIR = Path(__file__).resolve().parent
DEFAULT_MANIFEST = COMPAT_DIR / "apps.json"

STATUS_RUN = "expected_to_run"
STATUS_FAIL = "expected_to_fail"
STATUS_MAY = "may_not_work"
STATUS_UNKNOWN = "unknown"

# Android PackageManager.FEATURE_VULKAN_HARDWARE_LEVEL requirements (AOSP android-17.0.0_r2).
VULKAN_LEVEL_0_FEATURES = (
    "textureCompressionETC2",
)
VULKAN_LEVEL_1_FEATURES = VULKAN_LEVEL_0_FEATURES + (
    "fullDrawIndexUint32",
    "imageCubeArray",
    "independentBlend",
    "geometryShader",
    "tessellationShader",
    "sampleRateShading",
    "textureCompressionASTC_LDR",
    "fragmentStoresAndAtomics",
    "shaderImageGatherExtended",
    "shaderUniformBufferArrayDynamicIndexing",
    "shaderSampledImageArrayDynamicIndexing",
)

# Android Sensor.TYPE_* / Sensor.STRING_TYPE_* mapping for android.hardware.sensor.* features.
SENSOR_FEATURE_MAP: Dict[str, Tuple[int, str]] = {
    "android.hardware.sensor.accelerometer": (1, "android.sensor.accelerometer"),
    "android.hardware.sensor.compass": (2, "android.sensor.magnetic_field"),
    "android.hardware.sensor.gyroscope": (4, "android.sensor.gyroscope"),
    "android.hardware.sensor.light": (5, "android.sensor.light"),
    "android.hardware.sensor.barometer": (6, "android.sensor.pressure"),
    "android.hardware.sensor.proximity": (8, "android.sensor.proximity"),
    "android.hardware.sensor.relative_humidity": (12, "android.sensor.relative_humidity"),
    "android.hardware.sensor.ambient_temperature": (13, "android.sensor.ambient_temperature"),
    "android.hardware.sensor.stepdetector": (18, "android.sensor.step_detector"),
    "android.hardware.sensor.stepcounter": (19, "android.sensor.step_counter"),
    "android.hardware.sensor.heartrate": (21, "android.sensor.heart_rate"),
    "android.hardware.sensor.hinge_angle": (36, "android.sensor.hinge_angle"),
}

# CameraCharacteristics.LENS_FACING integer constants.
CAMERA_FEATURE_FACING: Dict[str, Optional[int]] = {
    "android.hardware.camera.any": None,       # any camera
    "android.hardware.camera": 1,              # LENS_FACING_BACK
    "android.hardware.camera.front": 0,        # LENS_FACING_FRONT
    "android.hardware.camera.external": 2,     # LENS_FACING_EXTERNAL
}

# Standard OpenGL ES compressed texture format enums corresponding to <supports-gl-texture> names.
GL_TEXTURE_FORMATS: Dict[str, Tuple[int, ...]] = {
    "GL_OES_compressed_ETC1_RGB8_texture": (0x8D64,),
    "GL_ARB_texture_compression_etc2": (0x9274, 0x9278),
    "GL_KHR_texture_compression_astc_ldr": tuple(range(0x93B0, 0x93BE)),
    "GL_IMG_texture_compression_pvrtc": (0x8C00, 0x8C01, 0x8C02, 0x8C03),
    "GL_EXT_texture_compression_dxt1": (0x83F0, 0x83F1),
    "GL_EXT_texture_compression_s3tc": (0x83F0, 0x83F1, 0x83F2, 0x83F3),
    "GL_AMD_compressed_ATC_texture": (0x8C92, 0x8C93, 0x87EE),
    "GL_ATI_texture_compression_atitc": (0x8C92, 0x8C93, 0x87EE),
    "GL_OES_compressed_paletted_texture": tuple(range(0x8B90, 0x8B9A)),
}

SCREEN_DENSITY_NAMES: Dict[str, int] = {
    "ldpi": 120,
    "mdpi": 160,
    "hdpi": 240,
    "xhdpi": 320,
    "xxhdpi": 480,
    "xxxhdpi": 640,
}

_GLES_RE = re.compile(r"(\d+)\.(\d+)")
_SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")


def parse_gles_tuple(text: Optional[str]) -> Optional[Tuple[int, int]]:
    """Parse '3.2' or 'OpenGL ES 3.2 ...' into (major, minor)."""
    if not isinstance(text, str):
        return None
    match = _GLES_RE.search(text)
    if not match:
        return None
    return int(match.group(1)), int(match.group(2))


def parse_vulkan_tuple(text: Optional[str]) -> Optional[Tuple[int, int, int]]:
    """Parse '1.3.250' into (major, minor, patch)."""
    if not isinstance(text, str):
        return None
    match = _SEMVER_RE.match(text.strip())
    if not match:
        return None
    return int(match.group(1)), int(match.group(2)), int(match.group(3))


def unpack_vulkan_version(packed: int) -> Tuple[int, int, int]:
    """Decode Android VK_MAKE_VERSION integer into (major, minor, patch)."""
    return ((packed >> 22) & 0x7F, (packed >> 12) & 0x3FF, packed & 0xFFF)


def format_vulkan_version(version: Tuple[int, int, int]) -> str:
    return f"{version[0]}.{version[1]}.{version[2]}"


def _probe_errors(report: Dict[str, Any]) -> Dict[str, Dict[str, Any]]:
    result: Dict[str, Dict[str, Any]] = {}
    errors = report.get("errors")
    if isinstance(errors, list):
        for item in errors:
            if isinstance(item, dict) and isinstance(item.get("path"), str):
                result[item["path"]] = item
    return result


def _section_error(errors: Dict[str, Dict[str, Any]], path: str) -> Optional[str]:
    if path in errors:
        err = errors[path]
        cls = err.get("class", "Error")
        msg = err.get("message")
        return f"{cls}: {msg}" if msg else str(cls)
    return None


def _display_size_bucket(width_px: int, height_px: int, density_dpi: int) -> Tuple[str, float, float]:
    """Compute Android screen size bucket and (smallest_dp, largest_dp)."""
    scale = 160.0 / density_dpi
    w_dp = width_px * scale
    h_dp = height_px * scale
    small_dp = min(w_dp, h_dp)
    large_dp = max(w_dp, h_dp)
    if small_dp >= 720.0 and large_dp >= 960.0:
        bucket = "xlarge"
    elif small_dp >= 480.0 and large_dp >= 640.0:
        bucket = "large"
    elif small_dp >= 320.0 and large_dp >= 470.0:
        bucket = "normal"
    else:
        bucket = "small"
    return bucket, small_dp, large_dp


def _density_bucket_dpi(density_dpi: int) -> int:
    """Map an integer dpi to the closest standard compatible-screens density bucket."""
    buckets = (120, 160, 240, 320, 480, 640)
    return min(buckets, key=lambda b: abs(b - density_dpi))


def _finding(status: str, requirement: str, probe_field: str, reason: str) -> Dict[str, str]:
    return {
        "status": status,
        "requirement": requirement,
        "probe_field": probe_field,
        "reason": reason,
    }


def _check_sdk(app: Dict[str, Any], report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]) -> List[Dict[str, str]]:
    out: List[Dict[str, str]] = []
    min_sdk = app.get("min_sdk")
    max_sdk = app.get("max_sdk")
    build = report.get("build")
    sdk = build.get("sdk") if isinstance(build, dict) else None
    if isinstance(min_sdk, int):
        if isinstance(sdk, int) and not isinstance(sdk, bool):
            if sdk < min_sdk:
                out.append(
                    _finding(
                        STATUS_FAIL,
                        f"min_sdk:{min_sdk}",
                        "build.sdk",
                        f"SDK {sdk} is below min_sdk {min_sdk}",
                    )
                )
        else:
            err = _section_error(errors, "build")
            detail = f" ({err})" if err else ""
            out.append(
                _finding(
                    STATUS_UNKNOWN,
                    f"min_sdk:{min_sdk}",
                    "build.sdk",
                    f"probe report is missing build.sdk{detail}",
                )
            )
    if type(sdk) is int and sdk == 37:
        # Only the inspector can distinguish a missing declaration from incomplete records.
        target = app.get("target_sdk")
        if target is None:
            target = app.get("effective_target_sdk")
        if type(target) is not int or target < 0:
            out.append(_finding(STATUS_UNKNOWN, "target_sdk", "build.sdk", "unknown Android target API"))
        elif target < 24:
            out.append(
                _finding(
                    STATUS_FAIL,
                    f"target_sdk:{target}",
                    "build.sdk",
                    f"target_sdk {target} is below the guest's minimum target of 24",
                )
            )
    if isinstance(max_sdk, int):
        if isinstance(sdk, int) and not isinstance(sdk, bool):
            if sdk > max_sdk:
                out.append(
                    _finding(
                        STATUS_MAY,
                        f"max_sdk:{max_sdk}",
                        "build.sdk",
                        f"SDK {sdk} exceeds max_sdk {max_sdk}",
                    )
                )
        elif not out:
            out.append(
                _finding(
                    STATUS_UNKNOWN,
                    f"max_sdk:{max_sdk}",
                    "build.sdk",
                    "probe report is missing build.sdk",
                )
            )
    return out


def _check_abis(app: Dict[str, Any], report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]) -> List[Dict[str, str]]:
    abis = app.get("abis")
    if abis is None:
        native = app.get("native_code")
        if native == "none":
            return []
        if isinstance(native, str) and native:
            abis = [native]
        else:
            return []
    if not abis:
        return []
    build = report.get("build")
    supported = build.get("abis") if isinstance(build, dict) else None
    if not isinstance(supported, list):
        err = _section_error(errors, "build")
        detail = f" ({err})" if err else ""
        return [
            _finding(
                STATUS_UNKNOWN,
                "abis",
                "build.abis",
                f"probe report is missing build.abis{detail}",
            )
        ]
    if set(abis).isdisjoint(supported):
        return [
            _finding(
                STATUS_FAIL,
                "abis",
                "build.abis",
                f"no matching ABI (app has {', '.join(abis)}; guest supports {', '.join(supported) or 'none'})",
            )
        ]
    return []


def _check_gles(app: Dict[str, Any], report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]) -> List[Dict[str, str]]:
    req_str = app.get("required_gles_version")
    if not req_str:
        return []
    req = parse_gles_tuple(req_str)
    if req is None:
        return []

    graphics = report.get("graphics") if isinstance(report.get("graphics"), dict) else {}
    features = report.get("features") if isinstance(report.get("features"), dict) else {}

    reported_str = graphics.get("reported")
    feat_gles_str = features.get("reqGlEsVersion")
    declared = parse_gles_tuple(reported_str) or parse_gles_tuple(feat_gles_str)
    declared_field = "graphics.reported" if parse_gles_tuple(reported_str) else "features.reqGlEsVersion"

    if declared is not None and declared < req:
        return [
            _finding(
                STATUS_MAY,
                f"required_gles_version:{req_str}",
                declared_field,
                f"declares OpenGL ES {req_str}, guest reports {declared[0]}.{declared[1]}",
            )
        ]

    if req[0] >= 3:
        es3 = graphics.get("es3") if isinstance(graphics.get("es3"), dict) else None
        es3_ver = parse_gles_tuple(es3.get("version")) if es3 else None
        if es3_ver is not None:
            if es3_ver < req:
                return [
                    _finding(
                        STATUS_MAY,
                        f"required_gles_version:{req_str}",
                        "graphics.es3.version",
                        f"declares OpenGL ES {req_str}, driver reports {es3_ver[0]}.{es3_ver[1]}",
                    )
                ]
            return []
        err = _section_error(errors, "graphics.es3")
        if err:
            return [
                _finding(
                    STATUS_MAY,
                    f"required_gles_version:{req_str}",
                    "graphics.es3",
                    f"OpenGL ES 3 context failed ({err}); app requires {req_str}",
                )
            ]
        return [
            _finding(
                STATUS_UNKNOWN,
                f"required_gles_version:{req_str}",
                "graphics.es3.version",
                f"probe report is missing graphics.es3.version for required OpenGL ES {req_str}",
            )
        ]

    if req[0] >= 2:
        es2 = graphics.get("es2") if isinstance(graphics.get("es2"), dict) else None
        es3 = graphics.get("es3") if isinstance(graphics.get("es3"), dict) else None
        driver_ver = (
            (parse_gles_tuple(es2.get("version")) if es2 else None)
            or (parse_gles_tuple(es3.get("version")) if es3 else None)
        )
        if driver_ver is not None:
            if driver_ver < req:
                return [
                    _finding(
                        STATUS_MAY,
                        f"required_gles_version:{req_str}",
                        "graphics.es2.version",
                        f"declares OpenGL ES {req_str}, driver reports {driver_ver[0]}.{driver_ver[1]}",
                    )
                ]
            return []
        err = _section_error(errors, "graphics.es2")
        if declared is None or err:
            detail = f" ({err})" if err else ""
            return [
                _finding(
                    STATUS_UNKNOWN,
                    f"required_gles_version:{req_str}",
                    "graphics.es2.version",
                    f"probe report is missing the driver version for required OpenGL ES {req_str}{detail}",
                )
            ]
    return []


def _check_gl_textures(
    app: Dict[str, Any], report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]
) -> List[Dict[str, str]]:
    textures = app.get("required_gl_textures") or []
    if not textures:
        return []
    graphics = report.get("graphics") if isinstance(report.get("graphics"), dict) else {}
    exts: set[str] = set()
    formats: set[int] = set()
    has_data = False
    for ctx_key in ("es3", "es2"):
        ctx = graphics.get(ctx_key)
        if not isinstance(ctx, dict):
            continue
        if isinstance(ctx.get("extensions"), list):
            exts.update(str(e) for e in ctx["extensions"])
            has_data = True
        if isinstance(ctx.get("compressedTextureFormats"), list):
            formats.update(int(x) for x in ctx["compressedTextureFormats"] if isinstance(x, int))
            has_data = True

    if not has_data:
        err = _section_error(errors, "graphics.es3") or _section_error(errors, "graphics.es2")
        detail = f" ({err})" if err else ""
        return [
            _finding(
                STATUS_UNKNOWN,
                "required_gl_textures",
                "graphics.es3.extensions",
                f"probe report is missing GL extension and texture format lists{detail}",
            )
        ]

    # Per Android manifest semantics, <supports-gl-texture> lists formats the app can use;
    # the device must support at least one of them.
    for tex in textures:
        if tex in exts:
            return []
        known_enums = GL_TEXTURE_FORMATS.get(tex)
        if known_enums and any(code in formats for code in known_enums):
            return []

    return [
        _finding(
            STATUS_MAY,
            "required_gl_textures",
            "graphics.es3.compressedTextureFormats",
            f"missing required GL texture compression format ({', '.join(textures)})",
        )
    ]


def _check_aep(report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]) -> Optional[Dict[str, str]]:
    features = report.get("features") if isinstance(report.get("features"), dict) else None
    graphics = report.get("graphics") if isinstance(report.get("graphics"), dict) else {}

    ext_pack = graphics.get("extensionPack")
    if ext_pack is False:
        return _finding(
            STATUS_MAY,
            "required_features:android.hardware.opengles.aep",
            "graphics.extensionPack",
            "missing Android Extension Pack (android.hardware.opengles.aep)",
        )
    if features is not None and "android.hardware.opengles.aep" not in features:
        return _finding(
            STATUS_MAY,
            "required_features:android.hardware.opengles.aep",
            "features",
            "missing feature android.hardware.opengles.aep",
        )

    es3 = graphics.get("es3") if isinstance(graphics.get("es3"), dict) else None
    es3_exts = es3.get("extensions") if es3 else None
    if isinstance(es3_exts, list):
        if "GL_ANDROID_extension_pack_es31a" not in es3_exts:
            return _finding(
                STATUS_MAY,
                "required_features:android.hardware.opengles.aep",
                "graphics.es3.extensions",
                "missing GL_ANDROID_extension_pack_es31a in graphics.es3.extensions",
            )
        if ext_pack is True or (features is not None and "android.hardware.opengles.aep" in features):
            return None
        return _finding(
            STATUS_UNKNOWN,
            "required_features:android.hardware.opengles.aep",
            "graphics.extensionPack",
            "probe report is missing graphics.extensionPack and features",
        )

    err = _section_error(errors, "graphics.es3")
    if err:
        return _finding(
            STATUS_MAY,
            "required_features:android.hardware.opengles.aep",
            "graphics.es3",
            f"OpenGL ES 3 context failed ({err}); cannot verify GL_ANDROID_extension_pack_es31a",
        )
    return _finding(
        STATUS_UNKNOWN,
        "required_features:android.hardware.opengles.aep",
        "graphics.es3.extensions",
        "probe report is missing graphics.es3.extensions for Android Extension Pack",
    )


def _check_vulkan_details(
    devices: List[Dict[str, Any]], fname: str, version: Optional[Tuple[int, int, int]]
) -> Optional[Dict[str, str]]:
    """Check schema 2 capabilities together on each physical device."""
    unknown = failure = None
    for device in devices:
        features = device.get("features") or {}
        extensions = device.get("extensions")
        if fname == "android.hardware.vulkan.compute":
            extension = "VK_KHR_variable_pointers"
            limit = (device.get("limits") or {}).get("maxPerStageDescriptorStorageBuffers")
            queues = device.get("queueFamilies")
            # VK_QUEUE_COMPUTE_BIT is 0x2.
            compute = None
            if isinstance(queues, list) and all(isinstance(q.get("flags"), int) for q in queues):
                compute = any(q["flags"] & 0x2 and q.get("count", 1) > 0 for q in queues)
            checks = [
                ("features.variablePointers", features.get("variablePointers"), "variablePointers"),
                ("limits.maxPerStageDescriptorStorageBuffers", None if limit is None else limit >= 16,
                 "maxPerStageDescriptorStorageBuffers >= 16"),
                ("queueFamilies", compute, "a compute queue"),
            ]
        else:
            assert version is not None
            extension = "VK_ANDROID_external_memory_android_hardware_buffer"
            api = parse_vulkan_tuple(device.get("apiVersion"))
            checks = [
                ("apiVersion", None if api is None else api >= version, f"API {format_vulkan_version(version)}"),
                ("features.samplerYcbcrConversion", features.get("samplerYcbcrConversion"), "samplerYcbcrConversion"),
            ]
        checks.append(("extensions", None if extensions is None else extension in extensions, extension))
        missing = None
        for field, supported, requirement in checks:
            path = f"graphics.vulkan.devices[].{field}"
            if supported is False:
                failure = _finding(STATUS_MAY, f"required_features:{fname}", path,
                                   f"Vulkan device lacks {requirement} for {fname}")
                break
            if supported is None:
                missing = _finding(STATUS_UNKNOWN, f"required_features:{fname}", path,
                                   f"probe report is missing {path} for {fname}")
        else:
            if missing is None:
                return None
            unknown = missing
    return unknown or failure


def _check_vulkan_feature(
    fname: str,
    req_version: Optional[int],
    report: Dict[str, Any],
    errors: Dict[str, Dict[str, Any]],
) -> Optional[Dict[str, str]]:
    features = report.get("features") if isinstance(report.get("features"), dict) else None
    graphics = report.get("graphics") if isinstance(report.get("graphics"), dict) else {}
    vulkan = graphics.get("vulkan") if isinstance(graphics.get("vulkan"), dict) else None

    if features is not None:
        if fname not in features:
            return _finding(
                STATUS_MAY,
                f"required_features:{fname}",
                "features",
                f"missing feature {fname}",
            )
        have_ver = features.get(fname)
        if req_version is not None and isinstance(have_ver, int) and have_ver < req_version:
            if fname == "android.hardware.vulkan.version":
                have_disp = format_vulkan_version(unpack_vulkan_version(have_ver))
                req_disp = format_vulkan_version(unpack_vulkan_version(req_version))
                return _finding(
                    STATUS_MAY,
                    f"required_features:{fname}",
                    f"features.{fname}",
                    f"Vulkan feature version {have_disp} is below required {req_disp}",
                )
            return _finding(
                STATUS_MAY,
                f"required_features:{fname}",
                f"features.{fname}",
                f"feature {fname} version {have_ver} is below required {req_version}",
            )

    if vulkan is None or not isinstance(vulkan.get("devices"), list):
        err = _section_error(errors, "graphics.vulkan")
        detail = f" ({err})" if err else ""
        return _finding(
            STATUS_UNKNOWN,
            f"required_features:{fname}",
            "graphics.vulkan.devices",
            f"probe report is missing graphics.vulkan.devices{detail}",
        )

    devices = [d for d in vulkan["devices"] if isinstance(d, dict)]
    if not devices:
        err = _section_error(errors, "graphics.vulkan")
        if err:
            return _finding(
                STATUS_UNKNOWN,
                f"required_features:{fname}",
                "graphics.vulkan",
                f"probe error reading graphics.vulkan ({err})",
            )
        return _finding(
            STATUS_MAY,
            f"required_features:{fname}",
            "graphics.vulkan.devices",
            f"no Vulkan physical devices found for {fname}",
        )

    req_tuple = None
    if fname == "android.hardware.vulkan.version" and req_version is not None:
        req_tuple = unpack_vulkan_version(req_version)
        dev_versions = [parse_vulkan_tuple(d.get("apiVersion")) for d in devices]
        valid_versions = [v for v in dev_versions if v is not None]
        if len(valid_versions) == len(devices) and max(valid_versions) < req_tuple:
            best = max(valid_versions)
            return _finding(
                STATUS_MAY,
                f"required_features:{fname}",
                "graphics.vulkan.devices[].apiVersion",
                f"Vulkan device apiVersion {format_vulkan_version(best)} is below required {format_vulkan_version(req_tuple)}",
            )

    if fname == "android.hardware.vulkan.level":
        level = req_version if req_version is not None else 0
        needed = VULKAN_LEVEL_1_FEATURES if level >= 1 else VULKAN_LEVEL_0_FEATURES
        devices_with_feats = [d for d in devices if isinstance(d.get("features"), dict)]
        if devices_with_feats:
            if not any(all(d["features"].get(k) is True for k in needed) for d in devices_with_feats):
                missing = sorted(
                    k for k in needed if not any(d["features"].get(k) is True for d in devices_with_feats)
                )
                return _finding(
                    STATUS_MAY,
                    f"required_features:{fname}",
                    "graphics.vulkan.devices[].features",
                    f"Vulkan device lacks level {level} features ({', '.join(missing)})",
                )

    if report.get("schema") == 2 and (
        fname == "android.hardware.vulkan.compute"
        or (req_tuple is not None and req_tuple >= (1, 1, 0))
    ):
        finding = _check_vulkan_details(devices, fname, req_tuple)
        if finding:
            return finding
    elif fname == "android.hardware.vulkan.compute":
        devices_with_exts = [d for d in devices if isinstance(d.get("extensions"), list)]
        if devices_with_exts and not any(
            "VK_KHR_variable_pointers" in d["extensions"] for d in devices_with_exts
        ):
            return _finding(
                STATUS_MAY,
                f"required_features:{fname}",
                "graphics.vulkan.devices[].extensions",
                "Vulkan device lacks VK_KHR_variable_pointers for android.hardware.vulkan.compute",
            )

    if features is None:
        return _finding(
            STATUS_UNKNOWN,
            f"required_features:{fname}",
            "features",
            f"probe report is missing features map for {fname}",
        )
    return None


def _check_features(
    app: Dict[str, Any], report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]
) -> List[Dict[str, str]]:
    req_features = app.get("required_features") or []
    if not req_features:
        return []
    req_versions = app.get("required_feature_versions") or {}
    features = report.get("features") if isinstance(report.get("features"), dict) else None
    features_err = _section_error(errors, "features")
    out: List[Dict[str, str]] = []

    for fname in req_features:
        req_ver = req_versions.get(fname) if isinstance(req_versions, dict) else None

        if fname == "android.hardware.opengles.aep":
            finding = _check_aep(report, errors)
            if finding:
                out.append(finding)
            continue

        if fname in (
            "android.hardware.vulkan.version",
            "android.hardware.vulkan.level",
            "android.hardware.vulkan.compute",
        ):
            finding = _check_vulkan_feature(fname, req_ver, report, errors)
            if finding:
                out.append(finding)
            continue

        # Standard PackageManager feature check.
        if features is None or (not features and features_err):
            detail = f" ({features_err})" if features_err else ""
            out.append(
                _finding(
                    STATUS_UNKNOWN,
                    f"required_features:{fname}",
                    "features",
                    f"probe report is missing features map{detail}",
                )
            )
            continue

        if fname not in features:
            out.append(
                _finding(
                    STATUS_MAY,
                    f"required_features:{fname}",
                    "features",
                    f"missing feature {fname}",
                )
            )
            continue

        have_ver = features.get(fname)
        if req_ver is not None and isinstance(have_ver, int) and have_ver < req_ver:
            out.append(
                _finding(
                    STATUS_MAY,
                    f"required_features:{fname}",
                    f"features.{fname}",
                    f"feature {fname} version {have_ver} is below required {req_ver}",
                )
            )
            continue

        # Hardware cross-checks against dedicated probe sections when present.
        if fname in CAMERA_FEATURE_FACING:
            cameras = report.get("cameras")
            cam_err = _section_error(errors, "cameras")
            if isinstance(cameras, list) and not cam_err:
                want_facing = CAMERA_FEATURE_FACING[fname]
                if want_facing is None:
                    if not cameras:
                        out.append(
                            _finding(
                                STATUS_MAY,
                                f"required_features:{fname}",
                                "cameras",
                                f"no camera device present for {fname}",
                            )
                        )
                elif not any(isinstance(c, dict) and c.get("facing") == want_facing for c in cameras):
                    out.append(
                        _finding(
                            STATUS_MAY,
                            f"required_features:{fname}",
                            "cameras[].facing",
                            f"no camera with facing={want_facing} present for {fname}",
                        )
                    )
        elif fname == "android.hardware.microphone":
            audio = report.get("audio") if isinstance(report.get("audio"), dict) else None
            audio_err = _section_error(errors, "audio")
            devices = audio.get("devices") if audio else None
            if isinstance(devices, list) and not audio_err:
                if not any(isinstance(d, dict) and d.get("input") is True for d in devices):
                    out.append(
                        _finding(
                            STATUS_MAY,
                            f"required_features:{fname}",
                            "audio.devices[].input",
                            "no audio input device present for android.hardware.microphone",
                        )
                    )
        elif fname == "android.hardware.audio.output":
            audio = report.get("audio") if isinstance(report.get("audio"), dict) else None
            audio_err = _section_error(errors, "audio")
            devices = audio.get("devices") if audio else None
            if isinstance(devices, list) and not audio_err:
                if not any(isinstance(d, dict) and d.get("output") is True for d in devices):
                    out.append(
                        _finding(
                            STATUS_MAY,
                            f"required_features:{fname}",
                            "audio.devices[].output",
                            "no audio output device present for android.hardware.audio.output",
                        )
                    )
        elif fname == "android.hardware.audio.low_latency":
            audio = report.get("audio") if isinstance(report.get("audio"), dict) else None
            if audio is not None and audio.get("lowLatency") is False:
                out.append(
                    _finding(
                        STATUS_MAY,
                        f"required_features:{fname}",
                        "audio.lowLatency",
                        "audio.lowLatency is false",
                    )
                )
        elif fname == "android.hardware.audio.pro":
            audio = report.get("audio") if isinstance(report.get("audio"), dict) else None
            if audio is not None and audio.get("pro") is False:
                out.append(
                    _finding(
                        STATUS_MAY,
                        f"required_features:{fname}",
                        "audio.pro",
                        "audio.pro is false",
                    )
                )
        elif fname in SENSOR_FEATURE_MAP:
            sensors = report.get("sensors")
            sens_err = _section_error(errors, "sensors")
            if isinstance(sensors, list) and not sens_err:
                want_type, want_str = SENSOR_FEATURE_MAP[fname]
                if not any(
                    isinstance(s, dict)
                    and (s.get("stringType") == want_str or s.get("type") == want_type)
                    for s in sensors
                ):
                    out.append(
                        _finding(
                            STATUS_MAY,
                            f"required_features:{fname}",
                            "sensors",
                            f"no {want_str} sensor present for {fname}",
                        )
                    )
    return out


def _screen_is_restrictive(screen_reqs: Dict[str, Any]) -> bool:
    for key in ("small_screens", "normal_screens", "large_screens", "xlarge_screens"):
        if screen_reqs.get(key) is False:
            return True
    if screen_reqs.get("requires_smallest_width_dp"):
        return True
    if screen_reqs.get("largest_width_limit_dp"):
        return True
    if screen_reqs.get("compatible_screens"):
        return True
    return False


def _display_matches_screen(display: Dict[str, Any], screen_reqs: Dict[str, Any]) -> Optional[str]:
    """Return None if display satisfies screen_reqs, otherwise the reason it fails."""
    width, height, density = display["width"], display["height"], display["densityDpi"]

    bucket, small_dp, _large_dp = _display_size_bucket(width, height, density)
    flag_key = f"{bucket}_screens"
    if screen_reqs.get(flag_key) is False:
        return f"display size bucket '{bucket}' is disallowed ({flag_key} is false)"

    min_sw = screen_reqs.get("requires_smallest_width_dp")
    if isinstance(min_sw, int) and small_dp < min_sw:
        return f"display smallest width {int(small_dp)}dp is below requiresSmallestWidthDp {min_sw}dp"

    max_sw = screen_reqs.get("largest_width_limit_dp")
    if isinstance(max_sw, int) and small_dp > max_sw:
        return f"display smallest width {int(small_dp)}dp exceeds largestWidthLimitDp {max_sw}dp"

    compat = screen_reqs.get("compatible_screens")
    if isinstance(compat, list) and compat:
        disp_density = _density_bucket_dpi(density)
        matched = False
        for entry in compat:
            if not isinstance(entry, dict):
                continue
            e_size = entry.get("size")
            e_dens = entry.get("density")
            if isinstance(e_dens, str):
                e_dens_dpi = SCREEN_DENSITY_NAMES.get(e_dens)
            elif isinstance(e_dens, int):
                e_dens_dpi = e_dens
            else:
                e_dens_dpi = None
            if e_size == bucket and (e_dens_dpi is None or e_dens_dpi == disp_density):
                matched = True
                break
        if not matched:
            return f"display ({bucket}, {disp_density}dpi) is not in compatible-screens"
    return None


def _check_screens(
    app: Dict[str, Any], report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]
) -> List[Dict[str, str]]:
    screen_reqs = app.get("screen_requirements")
    if not isinstance(screen_reqs, dict) or not _screen_is_restrictive(screen_reqs):
        return []
    displays = report.get("displays")
    disp_err = _section_error(errors, "displays")
    if not isinstance(displays, list) or not displays:
        detail = f" ({disp_err})" if disp_err else ""
        return [
            _finding(
                STATUS_UNKNOWN,
                "screen_requirements",
                "displays",
                f"probe report has no displays to check screen_requirements{detail}",
            )
        ]

    reasons = []
    incomplete = False
    for disp in displays:
        if not isinstance(disp, dict) or not all(
            type(disp.get(key)) is int and disp[key] > 0 for key in ("width", "height", "densityDpi")
        ):
            incomplete = True
            continue
        reason = _display_matches_screen(disp, screen_reqs)
        if reason is None:
            return []
        reasons.append(reason)

    return [
        _finding(
            STATUS_UNKNOWN if incomplete else STATUS_MAY,
            "screen_requirements",
            "displays",
            "display width, height or densityDpi is missing or invalid" if incomplete else reasons[0],
        )
    ]


def _check_libraries(
    app: Dict[str, Any], report: Dict[str, Any], errors: Dict[str, Dict[str, Any]]
) -> List[Dict[str, str]]:
    out: List[Dict[str, str]] = []
    for requirement, field, kind in (
        ("required_libraries", "sharedLibraries", "shared"),
        ("required_native_libraries", "nativeLibraries", "native"),
    ):
        libraries = report.get(field) if report.get("schema") == 2 else None
        # A failed read of one vendor file leaves other sonames in the report.
        incomplete = any(path == field or path.startswith(field + ".") for path in errors)
        for lib in app.get(requirement) or []:
            if isinstance(libraries, list) and lib in libraries:
                continue
            if report.get("schema") == 1:
                reason = f"cannot check required {kind} library {lib} (probe schema 1 omits {field})"
            elif incomplete or not isinstance(libraries, list):
                reason = f"cannot check required {kind} library {lib} (missing or incomplete {field})"
            else:
                out.append(_finding(STATUS_FAIL, f"{requirement}:{lib}", field, f"missing {kind} library {lib}"))
                continue
            out.append(_finding(STATUS_UNKNOWN, f"{requirement}:{lib}", field, reason))
    return out


def predict_app(app: Dict[str, Any], report: Dict[str, Any]) -> Dict[str, Any]:
    """Predict whether one manifest entry can run on the probed Android guest."""
    errors = _probe_errors(report)
    findings: List[Dict[str, str]] = []
    findings.extend(_check_sdk(app, report, errors))
    findings.extend(_check_abis(app, report, errors))
    findings.extend(_check_gles(app, report, errors))
    findings.extend(_check_gl_textures(app, report, errors))
    findings.extend(_check_features(app, report, errors))
    findings.extend(_check_screens(app, report, errors))
    findings.extend(_check_libraries(app, report, errors))

    # Sideloading bypasses store filters. Keep the evidence for every unmet declaration.
    status = STATUS_RUN
    primary = None
    for verdict in (STATUS_FAIL, STATUS_MAY, STATUS_UNKNOWN):
        first = next((f for f in findings if f["status"] == verdict), None)
        if first:
            status = verdict
            primary = first["reason"]
            break

    result = {
        "id": app["id"],
        "name": app.get("name", app["id"]),
        "package_name": app.get("package_name", ""),
        "status": status,
        "reason": primary,
        "reasons": findings,
    }
    if status == STATUS_MAY:
        result["note"] = "Android allows sideloading despite these store filters."
    return result


def predict_all(apps: Sequence[Dict[str, Any]], report: Dict[str, Any]) -> Dict[str, Any]:
    """Evaluate all selected apps against a probe report and build the summary."""
    if not isinstance(report, dict) or type(report.get("schema")) is not int or report["schema"] not in (1, 2):
        raise ValueError("expected probe report with schema 1 or 2")

    results = [predict_app(app, report) for app in apps]
    counts = Counter(r["status"] for r in results)
    by_reason = {}
    for status in (STATUS_FAIL, STATUS_MAY, STATUS_UNKNOWN):
        reasons = Counter(r["reason"] for r in results if r["status"] == status)
        by_reason[status] = dict(reasons.most_common())

    return {
        "schema_version": 1,
        "report_schema": report["schema"],
        "summary": {
            "total": len(results),
            "expected_to_run": counts[STATUS_RUN],
            "expected_to_fail": counts[STATUS_FAIL],
            "may_not_work": counts[STATUS_MAY],
            "unknown": counts[STATUS_UNKNOWN],
            "by_reason": by_reason,
        },
        "apps": results,
    }


def format_text(prediction: Dict[str, Any]) -> str:
    """Format prediction output as one line per app plus a summary by reason."""
    lines: List[str] = []
    apps = prediction["apps"]
    id_width = max((len(r["id"]) for r in apps), default=1)
    status_width = max(len(STATUS_RUN), len(STATUS_FAIL), len(STATUS_UNKNOWN))

    for row in apps:
        label = "may not work" if row["status"] == STATUS_MAY else row["status"]
        prefix = f"{label:<{status_width}}  {row['id']:<{id_width}}"
        if row["status"] == STATUS_MAY:
            details = " | ".join(f["reason"] for f in row["reasons"])
            lines.append(f"{prefix}  {details}. {row['note']}")
        elif row["reason"]:
            extra = len(row["reasons"]) - 1
            suffix = f" (+{extra} more)" if extra > 0 else ""
            lines.append(f"{prefix}  {row['reason']}{suffix}")
        else:
            lines.append(prefix)

    summary = prediction["summary"]
    lines.append("")
    lines.append(
        f"Summary: {summary['expected_to_run']} expected to run, "
        f"{summary['expected_to_fail']} expected to fail, "
        f"{summary['may_not_work']} may not work, "
        f"{summary['unknown']} unknown ({summary['total']} total)"
    )

    for status, heading in (
        (STATUS_FAIL, "Expected to fail"),
        (STATUS_MAY, "May not work"),
        (STATUS_UNKNOWN, "Unknown"),
    ):
        grouped = summary["by_reason"][status]
        if grouped:
            lines.append(f"{heading} by reason:")
            for reason, count in grouped.items():
                lines.append(f"  {count:3d}  {reason}")

    return "\n".join(lines)


def _select_apps(
    manifest: Dict[str, Any], ids: Optional[Sequence[str]] = None, exercises: Optional[Sequence[str]] = None
) -> List[Dict[str, Any]]:
    apps = list(manifest.get("apps", []))
    if ids:
        by_id = {a["id"]: a for a in apps}
        missing = [i for i in ids if i not in by_id]
        if missing:
            raise ValueError(f"Unknown app id(s): {', '.join(missing)}")
        apps = [by_id[i] for i in ids]
    if exercises:
        want = set(exercises)
        apps = [a for a in apps if want.intersection(a.get("exercises", []))]
    return apps


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Predict compatibility-set outcomes from an Android capability probe report."
    )
    parser.add_argument("report", type=Path, help="Path to the JSON report from Tests/Probe.")
    parser.add_argument(
        "--manifest",
        type=Path,
        default=DEFAULT_MANIFEST,
        help="Path to apps.json (default: Tests/Compatibility/apps.json).",
    )
    parser.add_argument(
        "--apps",
        help="Comma-separated list of app IDs to evaluate (default: all).",
    )
    parser.add_argument(
        "--exercise",
        help="Comma-separated list of exercise tags to filter by.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="Emit machine-readable JSON instead of text.",
    )
    args = parser.parse_args(argv)

    report = json.loads(args.report.read_text(encoding="utf-8"))
    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    ids = [s.strip() for s in args.apps.split(",") if s.strip()] if args.apps else None
    exercises = [s.strip() for s in args.exercise.split(",") if s.strip()] if args.exercise else None
    selected = _select_apps(manifest, ids=ids, exercises=exercises)
    prediction = predict_all(selected, report)

    if args.as_json:
        print(json.dumps(prediction, indent=2))
    else:
        print(format_text(prediction))
    return 0


if __name__ == "__main__":
    sys.exit(main())
