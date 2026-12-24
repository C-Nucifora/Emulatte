"""Unit tests for the standard-library APK/APKS inspector.

Run with: python3 -B -m unittest discover -s Tests/Compatibility
"""

from __future__ import annotations

import hashlib
import io
import struct
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Any, List, Optional, Tuple

COMPAT_DIR = Path(__file__).resolve().parent
if str(COMPAT_DIR) not in sys.path:
    sys.path.insert(0, str(COMPAT_DIR))

import inspect_apk  # noqa: E402


ANDROID_NS = "http://schemas.android.com/apk/res/android"
ATTR_RESOURCE_IDS = {
    "name": 0x01010003,
    "enabled": 0x0101000E,
    "screenOrientation": 0x0101001E,
    "targetActivity": 0x01010202,
    "minSdkVersion": 0x0101020C,
    "versionCode": 0x0101021B,
    "versionName": 0x0101021C,
    "anyDensity": 0x0101026C,
    "targetSdkVersion": 0x01010270,
    "maxSdkVersion": 0x01010271,
    "glEsVersion": 0x01010281,
    "smallScreens": 0x01010284,
    "normalScreens": 0x01010285,
    "largeScreens": 0x01010286,
    "resizeable": 0x0101028D,
    "required": 0x0101028E,
    "xlargeScreens": 0x010102BF,
    "screenSize": 0x010102CA,
    "screenDensity": 0x010102CB,
    "requiresSmallestWidthDp": 0x01010364,
    "version": 0x01010519,
}


def _encode_utf8_string(text: str) -> bytes:
    raw = text.encode("utf-8")
    utf16_len = len(text.encode("utf-16-le")) // 2
    return bytes([utf16_len, len(raw)]) + raw + b"\x00"


def _encode_utf16_string(text: str) -> bytes:
    raw = text.encode("utf-16-le")
    return struct.pack("<H", len(raw) // 2) + raw + b"\x00\x00"


def build_axml(tree: Tuple[str, List[Tuple[Optional[str], str, Any]], List[Any]], utf8: bool = True) -> bytes:
    """Build a minimal valid Android binary XML (AXML) buffer from a nested element tuple.

    Each node is (tag, [(ns, attr_name, value), ...], children).
    String pool indices 0..k-1 are ordered so resource-ID attributes appear first for the res map.
    """
    res_attr_names: List[str] = []
    other_strings: List[str] = []

    def register_string(text: Optional[str]) -> None:
        if text is None:
            return
        if text in ATTR_RESOURCE_IDS:
            if text not in res_attr_names:
                res_attr_names.append(text)
        elif text not in other_strings:
            other_strings.append(text)

    def collect(node: Any) -> None:
        tag, attrs, children = node
        register_string(tag)
        for ns, name, value in attrs:
            register_string(ns)
            register_string(name)
            if isinstance(value, str):
                register_string(value)
        for child in children:
            collect(child)

    collect(tree)
    strings = res_attr_names + other_strings
    index_of = {text: idx for idx, text in enumerate(strings)}

    # Build string pool chunk.
    encoded = [_encode_utf8_string(s) if utf8 else _encode_utf16_string(s) for s in strings]
    offsets: List[int] = []
    blob = bytearray()
    for item in encoded:
        offsets.append(len(blob))
        blob.extend(item)
    while len(blob) % 4 != 0:
        blob.append(0)
    sp_header_size = 28
    strings_start = sp_header_size + len(strings) * 4
    sp_total_size = strings_start + len(blob)
    sp_flags = 0x100 if utf8 else 0
    string_pool = bytearray()
    string_pool.extend(struct.pack("<HHI", 0x0001, sp_header_size, sp_total_size))
    string_pool.extend(struct.pack("<IIIII", len(strings), 0, sp_flags, strings_start, 0))
    for off in offsets:
        string_pool.extend(struct.pack("<I", off))
    string_pool.extend(blob)

    # Build resource ID map chunk for the leading resource-backed attribute names.
    res_ids = [ATTR_RESOURCE_IDS[name] for name in res_attr_names]
    res_map_size = 8 + len(res_ids) * 4
    res_map = bytearray(struct.pack("<HHI", 0x0180, 8, res_map_size))
    for rid in res_ids:
        res_map.extend(struct.pack("<I", rid))

    # Build element chunks.
    body = bytearray()

    def emit(node: Any) -> None:
        tag, attrs, children = node
        attr_bytes = bytearray()
        for ns, name, value in attrs:
            ns_idx = index_of[ns] if ns is not None else 0xFFFFFFFF
            name_idx = index_of[name]
            if isinstance(value, bool):
                raw_idx = 0xFFFFFFFF
                v_type, v_data = 0x12, 0xFFFFFFFF if value else 0
            elif isinstance(value, int):
                raw_idx = 0xFFFFFFFF
                v_type = 0x10
                v_data = value & 0xFFFFFFFF
            elif isinstance(value, str):
                raw_idx = index_of[value]
                v_type, v_data = 0x03, raw_idx
            else:
                raise TypeError(f"Unsupported test attr value: {value!r}")
            attr_bytes.extend(struct.pack("<IIIHBBI", ns_idx, name_idx, raw_idx, 8, 0, v_type, v_data))

        elem_header_size = 16
        elem_fixed_body = 20
        elem_size = elem_header_size + elem_fixed_body + len(attr_bytes)
        body.extend(struct.pack("<HHIII", 0x0102, elem_header_size, elem_size, 1, 0xFFFFFFFF))
        body.extend(struct.pack("<IIHHHHHH", 0xFFFFFFFF, index_of[tag], 20, 20, len(attrs), 0, 0, 0))
        body.extend(attr_bytes)
        for child in children:
            emit(child)
        body.extend(struct.pack("<HHIIIII", 0x0103, 16, 24, 1, 0xFFFFFFFF, 0xFFFFFFFF, index_of[tag]))

    emit(tree)
    total_size = 8 + len(string_pool) + len(res_map) + len(body)
    return bytes(struct.pack("<HHI", 0x0003, 8, total_size) + string_pool + res_map + body)


def make_manifest_tree(
    *,
    package: str = "org.example.sample",
    version_name: str = "2.4.1",
    version_code: int = 20401,
    min_sdk: int = 24,
    target_sdk: int = 36,
    orientation: Optional[int] = 0,
    activity_name: str = ".MainActivity",
    use_alias: bool = False,
    features: Sequence[Tuple[str, Optional[bool]]] = (),
) -> Tuple[str, List[Tuple[Optional[str], str, Any]], List[Any]]:
    intent_filter = (
        "intent-filter",
        [],
        [
            ("action", [(ANDROID_NS, "name", "android.intent.action.MAIN")], []),
            ("category", [(ANDROID_NS, "name", "android.intent.category.LAUNCHER")], []),
        ],
    )
    act_attrs: List[Tuple[Optional[str], str, Any]] = [(ANDROID_NS, "name", activity_name)]
    if orientation is not None:
        act_attrs.append((ANDROID_NS, "screenOrientation", orientation))

    app_children: List[Any] = []
    if use_alias:
        app_children.append(("activity", act_attrs, []))
        app_children.append(
            (
                "activity-alias",
                [
                    (ANDROID_NS, "name", ".LaunchAlias"),
                    (ANDROID_NS, "targetActivity", activity_name),
                ],
                [intent_filter],
            )
        )
    else:
        app_children.append(("activity", act_attrs, [intent_filter]))

    manifest_children: List[Any] = [
        (
            "uses-sdk",
            [
                (ANDROID_NS, "minSdkVersion", min_sdk),
                (ANDROID_NS, "targetSdkVersion", target_sdk),
            ],
            [],
        ),
    ]
    for fname, req in features:
        fattrs: List[Tuple[Optional[str], str, Any]] = [(ANDROID_NS, "name", fname)]
        if req is not None:
            fattrs.append((ANDROID_NS, "required", req))
        manifest_children.append(("uses-feature", fattrs, []))
    manifest_children.append(("application", [], app_children))

    return (
        "manifest",
        [
            (None, "package", package),
            (ANDROID_NS, "versionCode", version_code),
            (ANDROID_NS, "versionName", version_name),
        ],
        manifest_children,
    )


class TestInspectApk(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self.tmpdir.name)

    def tearDown(self):
        self.tmpdir.cleanup()

    def test_inspects_apk_utf8_manifest_abis_and_features(self):
        axml = build_axml(
            make_manifest_tree(
                package="org.example.vulkanapp",
                version_name="1.2.3",
                version_code=10203,
                min_sdk=26,
                target_sdk=36,
                orientation=6,  # sensorLandscape
                features=[
                    ("android.hardware.vulkan.version", True),
                    ("android.hardware.touchscreen", None),  # omitted defaults to required
                    ("android.hardware.gamepad", False),  # optional
                ],
            ),
            utf8=True,
        )
        apk_path = self.root / "sample.apk"
        with zipfile.ZipFile(apk_path, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("AndroidManifest.xml", axml)
            zf.writestr("lib/arm64-v8a/libnative.so", b"\x7fELF")
            zf.writestr("lib/armeabi-v7a/libnative.so", b"\x7fELF")

        result = inspect_apk.inspect_apk(apk_path)
        raw = apk_path.read_bytes()
        self.assertEqual(result["size"], len(raw))
        self.assertEqual(result["sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual(result["package_name"], "org.example.vulkanapp")
        self.assertEqual(result["version_name"], "1.2.3")
        self.assertEqual(result["version_code"], 10203)
        self.assertEqual(result["min_sdk"], 26)
        self.assertEqual(result["target_sdk"], 36)
        self.assertEqual(result["launcher_activity"], "org.example.vulkanapp.MainActivity")
        self.assertEqual(result["orientation"], "sensorLandscape")
        self.assertEqual(result["abis"], ["arm64-v8a", "armeabi-v7a"])
        self.assertEqual(result["native_code"], "arm64-v8a")
        self.assertEqual(
            result["required_features"],
            ["android.hardware.touchscreen", "android.hardware.vulkan.version"],
        )
        self.assertEqual(result["optional_features"], ["android.hardware.gamepad"])

    def test_inspects_utf16_manifest_pure_java_and_alias_orientation(self):
        axml = build_axml(
            make_manifest_tree(
                package="org.example.aliasapp",
                orientation=1,  # portrait on target activity
                use_alias=True,
            ),
            utf8=False,
        )
        apk_path = self.root / "pure.apk"
        with zipfile.ZipFile(apk_path, "w") as zf:
            zf.writestr("AndroidManifest.xml", axml)

        result = inspect_apk.inspect_apk(apk_path)
        self.assertEqual(result["launcher_activity"], "org.example.aliasapp.LaunchAlias")
        self.assertEqual(result["orientation"], "portrait")
        self.assertEqual(result["abis"], [])
        self.assertEqual(result["native_code"], "none")

    def test_flags_non_arm64_and_reads_apks_split_bundle(self):
        axml = build_axml(make_manifest_tree(package="org.example.arm32", orientation=None))
        arm32_path = self.root / "arm32.apk"
        with zipfile.ZipFile(arm32_path, "w") as zf:
            zf.writestr("AndroidManifest.xml", axml)
            zf.writestr("lib/armeabi-v7a/libold.so", b"\x7fELF")

        arm32 = inspect_apk.inspect_apk(arm32_path)
        self.assertEqual(arm32["orientation"], "unspecified")
        self.assertEqual(arm32["abis"], ["armeabi-v7a"])
        self.assertEqual(arm32["native_code"], "unsupported")

        # Build a split APKS archive where native libraries live in config.arm64_v8a.apk.
        base_buf = io.BytesIO()
        with zipfile.ZipFile(base_buf, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.split")))
        split_buf = io.BytesIO()
        with zipfile.ZipFile(split_buf, "w") as zf:
            zf.writestr("lib/arm64-v8a/libsplit.so", b"\x7fELF")

        apks_path = self.root / "bundle.apks"
        with zipfile.ZipFile(apks_path, "w") as zf:
            zf.writestr("base.apk", base_buf.getvalue())
            zf.writestr("config.arm64_v8a.apk", split_buf.getvalue())

        split_res = inspect_apk.inspect_apk(apks_path)
        self.assertEqual(split_res["package_name"], "org.example.split")
        self.assertEqual(split_res["abis"], ["arm64-v8a"])
        self.assertEqual(split_res["native_code"], "arm64-v8a")

    def test_inspects_gles_feature_versions_textures_screens_and_libraries(self):
        tree = (
            "manifest",
            [
                (None, "package", "org.example.fullreqs"),
                (ANDROID_NS, "versionCode", 7),
                (ANDROID_NS, "versionName", "1.0"),
            ],
            [
                (
                    "uses-sdk",
                    [
                        (ANDROID_NS, "minSdkVersion", 29),
                        (ANDROID_NS, "targetSdkVersion", 37),
                        (ANDROID_NS, "maxSdkVersion", 38),
                    ],
                    [],
                ),
                (
                    "uses-feature",
                    [(ANDROID_NS, "glEsVersion", 0x00030001)],
                    [],
                ),
                (
                    "uses-feature",
                    [(ANDROID_NS, "glEsVersion", 0x00030002), (ANDROID_NS, "required", False)],
                    [],
                ),
                (
                    "uses-feature",
                    [
                        (ANDROID_NS, "name", "android.hardware.vulkan.version"),
                        (ANDROID_NS, "version", 0x00401000),
                        (ANDROID_NS, "required", True),
                    ],
                    [],
                ),
                (
                    "uses-feature",
                    [
                        (ANDROID_NS, "name", "android.hardware.vulkan.level"),
                        (ANDROID_NS, "version", 1),
                    ],
                    [],
                ),
                (
                    "uses-feature",
                    [(ANDROID_NS, "name", "android.hardware.opengles.aep")],
                    [],
                ),
                (
                    "supports-gl-texture",
                    [(ANDROID_NS, "name", "GL_KHR_texture_compression_astc_ldr")],
                    [],
                ),
                (
                    "supports-screens",
                    [
                        (ANDROID_NS, "smallScreens", False),
                        (ANDROID_NS, "largeScreens", True),
                        (ANDROID_NS, "requiresSmallestWidthDp", 600),
                    ],
                    [],
                ),
                (
                    "compatible-screens",
                    [],
                    [
                        (
                            "screen",
                            [(ANDROID_NS, "screenSize", 400), (ANDROID_NS, "screenDensity", 320)],
                            [],
                        ),
                    ],
                ),
                (
                    "application",
                    [],
                    [
                        ("uses-library", [(ANDROID_NS, "name", "org.apache.http.legacy")], []),
                        (
                            "uses-library",
                            [(ANDROID_NS, "name", "androidx.window.extensions"), (ANDROID_NS, "required", False)],
                            [],
                        ),
                        ("uses-native-library", [(ANDROID_NS, "name", "libOpenCL.so")], []),
                        (
                            "activity",
                            [(ANDROID_NS, "name", ".MainActivity")],
                            [
                                (
                                    "intent-filter",
                                    [],
                                    [
                                        ("action", [(ANDROID_NS, "name", "android.intent.action.MAIN")], []),
                                        ("category", [(ANDROID_NS, "name", "android.intent.category.LAUNCHER")], []),
                                    ],
                                )
                            ],
                        ),
                    ],
                ),
            ],
        )
        apk_path = self.root / "fullreqs.apk"
        with zipfile.ZipFile(apk_path, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(tree))
            zf.writestr("lib/arm64-v8a/libapp.so", b"\x7fELF")

        res = inspect_apk.inspect_apk(apk_path)
        self.assertEqual(res["max_sdk"], 38)
        self.assertEqual(res["gles_version"], "0x00030001")
        self.assertEqual(res["required_gles_version"], "3.1")
        self.assertEqual(
            res["required_features"],
            [
                "android.hardware.opengles.aep",
                "android.hardware.vulkan.level",
                "android.hardware.vulkan.version",
            ],
        )
        self.assertEqual(
            res["required_feature_versions"],
            {
                "android.hardware.vulkan.level": 1,
                "android.hardware.vulkan.version": 0x00401000,
            },
        )
        self.assertEqual(res["required_gl_textures"], ["GL_KHR_texture_compression_astc_ldr"])
        self.assertEqual(
            res["screen_requirements"],
            {
                "small_screens": False,
                "large_screens": True,
                "requires_smallest_width_dp": 600,
                "compatible_screens": [{"size": "large", "density": 320}],
            },
        )
        self.assertEqual(res["required_libraries"], ["org.apache.http.legacy"])
        self.assertEqual(res["required_native_libraries"], ["libOpenCL.so"])

    def test_parses_string_encoded_required_and_version_attributes(self):
        # Some packagers (such as Godot 4) encode uses-feature required/version as strings.
        tree = (
            "manifest",
            [
                (None, "package", "org.example.godot"),
                (ANDROID_NS, "versionCode", 3),
                (ANDROID_NS, "versionName", "1.0"),
            ],
            [
                ("uses-sdk", [(ANDROID_NS, "minSdkVersion", 24), (ANDROID_NS, "targetSdkVersion", 36)], []),
                (
                    "uses-feature",
                    [
                        (ANDROID_NS, "name", "android.hardware.vulkan.level"),
                        (ANDROID_NS, "required", "false"),
                        (ANDROID_NS, "version", "1"),
                    ],
                    [],
                ),
                (
                    "uses-feature",
                    [
                        (ANDROID_NS, "name", "android.hardware.vulkan.version"),
                        (ANDROID_NS, "required", "true"),
                        (ANDROID_NS, "version", "0x400003"),
                    ],
                    [],
                ),
                (
                    "application",
                    [],
                    [
                        (
                            "activity",
                            [(ANDROID_NS, "name", ".MainActivity")],
                            [
                                (
                                    "intent-filter",
                                    [],
                                    [
                                        ("action", [(ANDROID_NS, "name", "android.intent.action.MAIN")], []),
                                        ("category", [(ANDROID_NS, "name", "android.intent.category.LAUNCHER")], []),
                                    ],
                                )
                            ],
                        ),
                    ],
                ),
            ],
        )
        apk_path = self.root / "godot.apk"
        with zipfile.ZipFile(apk_path, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(tree))
            zf.writestr("lib/arm64-v8a/libgodot.so", b"\x7fELF")

        res = inspect_apk.inspect_apk(apk_path)
        self.assertEqual(res["required_features"], ["android.hardware.vulkan.version"])
        self.assertEqual(res["optional_features"], ["android.hardware.vulkan.level"])
        self.assertEqual(res["required_feature_versions"], {"android.hardware.vulkan.version": 0x400003})


if __name__ == "__main__":
    unittest.main()
