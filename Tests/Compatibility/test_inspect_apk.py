"""Unit tests for the standard-library APK/APKS inspector.

Run with: python3 -B -m unittest discover -s Tests/Compatibility
"""

from __future__ import annotations

import hashlib
import io
import json
import struct
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Any, List, Optional, Sequence, Tuple
from unittest.mock import patch

COMPAT_DIR = Path(__file__).resolve().parent
if str(COMPAT_DIR) not in sys.path:
    sys.path.insert(0, str(COMPAT_DIR))

import inspect_apk  # noqa: E402
import predict  # noqa: E402


ANDROID_NS = "http://schemas.android.com/apk/res/android"
ATTR_RESOURCE_IDS = {
    "name": 0x01010003,
    "hasCode": 0x0101000C,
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


def build_elf64(
    needed: Sequence[str] = (),
    extra_dyn: Sequence[Tuple[int, int]] = (),
    trailing_dyn: Sequence[Tuple[int, int]] = (),
    strtab_extra: bytes = b"",
    include_dt_null: bool = True,
) -> bytes:
    """Build a valid little-endian ELF64 shared object with optional .dynstr and .dynamic."""
    if not needed and not extra_dyn and not trailing_dyn and not strtab_extra:
        e_ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
        return e_ident + struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, 0, 0, 0, 64, 0, 0, 64, 0, 0)

    strtab = bytearray(b"\x00")
    offsets: List[int] = []
    for name in needed:
        offsets.append(len(strtab))
        strtab.extend(name.encode("utf-8") + b"\x00")
    strtab.extend(strtab_extra)

    dyn_entries: List[Tuple[int, int]] = list(extra_dyn)
    for off in offsets:
        dyn_entries.append((1, off))  # DT_NEEDED
    if include_dt_null:
        dyn_entries.append((0, 0))  # DT_NULL
    dyn_entries.extend(trailing_dyn)
    dyn_blob = b"".join(struct.pack("<qQ", tag, val) for tag, val in dyn_entries)

    strtab_off = 64
    dyn_off = strtab_off + len(strtab)
    if dyn_off % 8:
        strtab.extend(b"\x00" * (8 - (dyn_off % 8)))
        dyn_off = strtab_off + len(strtab)
    sh_off = dyn_off + len(dyn_blob)

    def shdr(sh_type: int, sh_offset: int, sh_size: int, sh_link: int = 0) -> bytes:
        return struct.pack(
            "<IIQQQQIIQQ",
            0,  # sh_name
            sh_type,
            0,  # sh_flags
            0,  # sh_addr
            sh_offset,
            sh_size,
            sh_link,
            0,  # sh_info
            8 if sh_type == 6 else 1,  # sh_addralign
            16 if sh_type == 6 else 0,  # sh_entsize
        )

    e_ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
    ehdr = e_ident + struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, 0, sh_off, 0, 64, 0, 0, 64, 3, 0)
    shdrs = (
        shdr(0, 0, 0, 0)  # SHT_NULL
        + shdr(3, strtab_off, len(strtab), 0)  # SHT_STRTAB (.dynstr)
        + shdr(6, dyn_off, len(dyn_blob), 1)  # SHT_DYNAMIC (.dynamic -> .dynstr)
    )
    return ehdr + bytes(strtab) + dyn_blob + shdrs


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
            zf.writestr("lib/arm64-v8a/libnative.so", build_elf64())
            zf.writestr("lib/armeabi-v7a/libnative.so", build_elf64())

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

    def test_effective_target_uses_only_the_last_sdk_declaration(self):
        for attrs, declared, minimum, effective in (
            (None, None, None, 0),
            ([], None, None, 1),
            ([(ANDROID_NS, "minSdkVersion", 23)], None, 23, 23),
            ([(ANDROID_NS, "minSdkVersion", 24)], None, 24, 24),
            ([(ANDROID_NS, "targetSdkVersion", 25)], 25, None, 25),
            ([(ANDROID_NS, "targetSdkVersion", "Preview")], None, None, None),
            ([(ANDROID_NS, "minSdkVersion", "Preview")], None, None, None),
        ):
            with self.subTest(attrs=attrs):
                tree = make_manifest_tree()
                if attrs is None:
                    del tree[2][0]
                else:
                    tree[2].append(("uses-sdk", attrs, []))
                result = inspect_apk._parse_manifest_metadata(inspect_apk.parse_axml(build_axml(tree)))
                self.assertEqual(result["target_sdk"], declared)
                self.assertEqual(result["min_sdk"], minimum)
                self.assertEqual(result["effective_target_sdk"], effective)

    def test_flags_non_arm64_and_reads_apks_split_bundle(self):
        axml = build_axml(make_manifest_tree(package="org.example.arm32", orientation=None))
        arm32_path = self.root / "arm32.apk"
        with zipfile.ZipFile(arm32_path, "w") as zf:
            zf.writestr("AndroidManifest.xml", axml)
            zf.writestr("lib/armeabi-v7a/libold.so", build_elf64())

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
            zf.writestr("lib/arm64-v8a/libsplit.so", build_elf64())

        apks_path = self.root / "bundle.apks"
        with zipfile.ZipFile(apks_path, "w") as zf:
            zf.writestr("base.apk", base_buf.getvalue())
            zf.writestr("config.arm64_v8a.apk", split_buf.getvalue())

        split_res = inspect_apk.inspect_apk(apks_path)
        self.assertEqual(split_res["package_name"], "org.example.split")
        self.assertEqual(split_res["abis"], ["arm64-v8a"])
        self.assertEqual(split_res["native_code"], "arm64-v8a")

    def test_native_tools_change_the_abi_prediction_across_apks(self):
        base = self.root / "base.apk"
        with zipfile.ZipFile(base, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree()))
            zf.writestr("lib/x86/ffmpeg", b"")  # Exactly 14 bytes in the path.

        split = io.BytesIO()
        with zipfile.ZipFile(split, "w") as zf:
            zf.writestr("lib/arm64-v8a/ffmpeg", b"")
        bundle = self.root / "bundle.apks"
        with zipfile.ZipFile(bundle, "w") as zf:
            zf.write(base, "base.apk")
            zf.writestr("config.en.apk", split.getvalue())
            zf.writestr("lib/x86_64/ffmpeg", b"")  # Outside the APKs.

        report = {"schema": 2, "build": {"sdk": 37, "abis": ["arm64-v8a"]}}
        for path, abis, native, status in (
            (base, ["x86"], "unsupported", predict.STATUS_FAIL),
            (bundle, ["arm64-v8a", "x86"], "arm64-v8a", predict.STATUS_RUN),
        ):
            with self.subTest(path=path.name):
                app = inspect_apk.inspect_apk(path)
                self.assertEqual(app["abis"], abis)
                self.assertEqual(app["native_code"], native)
                result = predict.predict_app({"id": "sample", **app}, report)
                self.assertEqual(result["status"], status)

    def test_selected_splits_keep_base_gles_and_config_abi(self):
        base = make_manifest_tree(min_sdk=32, target_sdk=35, orientation=None)
        base[2].insert(1, ("uses-feature", [(ANDROID_NS, "glEsVersion", 0x00030002)], []))
        base_apk = io.BytesIO()
        with zipfile.ZipFile(base_apk, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(base))

        report = {
            "schema": 2,
            "build": {"sdk": 37, "abis": ["arm64-v8a"]},
            "graphics": {"reported": "3.1", "es3": {"version": "OpenGL ES 3.1"}},
        }
        for master, config, abi, status in (
            ("splits/base-master_2.apk", "splits/base-arm64_v8a_2.apk", "arm64-v8a", predict.STATUS_MAY),
            ("base.apk", "config.x86_64.APK", "x86_64", predict.STATUS_FAIL),
            ("master.ApK", "base.apk", "x86_64", predict.STATUS_FAIL),
        ):
            with self.subTest(config=config):
                split = (
                    "manifest",
                    [*base[1], (None, "split", "config." + abi.replace("-", "_"))],
                    [
                        ("uses-sdk", [(ANDROID_NS, "minSdkVersion", 32)], []),
                        ("application", [(ANDROID_NS, "hasCode", False)], []),
                    ],
                )
                config_apk = io.BytesIO()
                with zipfile.ZipFile(config_apk, "w") as zf:
                    zf.writestr("AndroidManifest.xml", build_axml(split))
                    zf.writestr(f"lib/{abi}/ffmpeg", b"")
                bundle = self.root / "selected.apks"
                with zipfile.ZipFile(bundle, "w") as zf:
                    zf.writestr(config, config_apk.getvalue())
                    zf.writestr(master, base_apk.getvalue())

                app = inspect_apk.inspect_apk(bundle)
                self.assertEqual(app["abis"], [abi])
                self.assertEqual(app["required_gles_version"], "3.2")
                self.assertEqual(app["target_sdk"], 35)
                result = predict.predict_app({"id": "sample", **app}, report)
                self.assertEqual(result["status"], status)

    def test_an_apk_variant_cannot_borrow_native_support_from_an_alternative(self):
        def apk(abi, split=None, **fields):
            tree = make_manifest_tree(**fields)
            if split:
                tree[1].append((None, "split", split))
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w") as zf:
                zf.writestr("AndroidManifest.xml", build_axml(tree))
                zf.writestr(f"lib/{abi}/ffmpeg", b"")
            return data.getvalue()

        bundle = self.root / "variants.apks"
        base = apk("x86")
        other = apk("arm64-v8a")
        with zipfile.ZipFile(bundle, "w") as zf:
            zf.writestr("splits/base-master.apk", base)
            zf.writestr("standalones/standalone-arm64.apk", other)
            zf.writestr("universal.apk", other)
            zf.writestr("instant/base.apk", other)
        self.assertEqual(inspect_apk.inspect_apk(bundle)["abis"], ["x86"])

        split = apk("x86", "config.x86")
        for parts, error in (
            ([split], "no base APK"),
            ([base, other], "Multiple base APKs"),
            ([base, apk("arm64-v8a", "config.arm64", package="org.other")], "different Android packages"),
            ([apk("arm64-v8a", "config.arm64", version_code=2), base], "different versions"),
        ):
            with self.subTest(error=error):
                with zipfile.ZipFile(bundle, "w") as zf:
                    for index, data in enumerate(parts):
                        zf.writestr(f"splits/base-master_{index}.apk", data)
                with self.assertRaisesRegex(ValueError, error):
                    inspect_apk.inspect_apk(bundle)

        for files, error in ((["main.apk"], None), (["main.apk"] * 2, "twice"), (["gone.apk"], "missing APK")):
            with self.subTest(files=files):
                meta = {"split_apks": [{"file": name} for name in files]}
                with zipfile.ZipFile(bundle, "w") as zf:
                    zf.writestr("manifest.json", json.dumps(meta).encode("utf-8-sig"))
                    zf.writestr("main.apk", base)
                    zf.writestr("base.apk", other)
                if error:
                    with self.assertRaisesRegex(ValueError, error):
                        inspect_apk.inspect_apk(bundle)
                else:
                    self.assertEqual(inspect_apk.inspect_apk(bundle)["abis"], ["x86"])

    def test_android_native_entry_names_and_path_lengths(self):
        path = self.root / "paths.apk"
        with zipfile.ZipFile(path, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree()))
            for name in (
                "lib/x86/aa.so",  # 13 bytes.
                "lib/é/ffmpeg1",  # 14 bytes in UTF-8, 13 characters.
                "lib/armeabi-v7a/A0+,-.=_",
                "lib/x86_64/".ljust(4095, "x"),
                "lib/arm64-v8a/".ljust(4093, "x") + ".so",  # 4096 bytes.
                "lib/arm64-v8a/",
                "lib/arm64-v8a/subdir/libnested.so",
                "lib/arm64-v8a/libbad name.so",
                "lib/arm64-v8a/libcafé.so",
            ):
                zf.writestr(name, b"")
        result = inspect_apk.inspect_apk(path)
        self.assertEqual(result["abis"], ["armeabi-v7a", "x86_64", "é"])
        self.assertEqual(result["native_code"], "unsupported")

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
            zf.writestr("lib/arm64-v8a/libapp.so", build_elf64())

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
            zf.writestr("lib/arm64-v8a/libgodot.so", build_elf64())

        res = inspect_apk.inspect_apk(apk_path)
        self.assertEqual(res["required_features"], ["android.hardware.vulkan.version"])
        self.assertEqual(res["optional_features"], ["android.hardware.vulkan.level"])
        self.assertEqual(res["required_feature_versions"], {"android.hardware.vulkan.version": 0x400003})
        self.assertEqual(res["engine"], "godot")
        self.assertEqual(res["graphics_api"], "vulkan")

    def test_detect_engine_from_synthetic_file_lists(self):
        cases = [
            (["lib/arm64-v8a/libunity.so", "assets/bin/Data/globalgamemanagers"], "unity"),
            (["lib/arm64-v8a/libil2cpp.so", "lib/arm64-v8a/libmain.so"], "unity"),
            (["lib/arm64-v8a/libUE4.so", "assets/UE4CommandLine.txt"], "unreal"),
            (["lib/arm64-v8a/libUnreal.so"], "unreal"),
            (["lib/arm64-v8a/libgodot_android.so", "assets/.godot/uid_cache.bin"], "godot"),
            (["assets/.import/icon.png.stex"], "godot"),
            (["lib/arm64-v8a/libcocos2dcpp.so"], "cocos"),
            (["assets/axslc/default.frag"], "cocos"),
            (["lib/arm64-v8a/libgdx.so"], "libgdx"),
            (["lib/arm64-v8a/libgdx-box2d.so"], "android-sdk"),
            (["lib/arm64-v8a/libarc.so"], "arc"),
            (["lib/arm64-v8a/libSDL2.so"], "sdl"),
            (["lib/arm64-v8a/libSDL3.so"], "sdl"),
            (["lib/arm64-v8a/libsdl-1.2.so"], "sdl"),
            (["lib/arm64-v8a/libflutter.so", "assets/flutter_assets/kernel_blob.bin"], "flutter"),
            (["lib/arm64-v8a/libreactnative.so", "assets/index.android.bundle"], "react-native"),
            (["lib/arm64-v8a/libmonodroid.so", "assemblies/App.dll"], "dotnet"),
            (["lib/arm64-v8a/libSystem.Native.so", "lib/arm64-v8a/libSDL3.so"], "dotnet"),
            (["lib/arm64-v8a/libQt6Core_arm64-v8a.so", "assets/android_rcc_bundle.rcc"], "qt"),
            (["lib/arm64-v8a/libdmengine.so", "assets/game.dmanifest"], "defold"),
            (["lib/arm64-v8a/libyoyo.so", "assets/game.droid"], "gamemaker"),
            (["lib/arm64-v8a/librenpython.so", "assets/x-renpy/common.rpyc"], "renpy"),
            (["lib/arm64-v8a/liblove.so", "lib/arm64-v8a/libSDL3.so", "assets/game.love"], "love"),
            (["lib/arm64-v8a/liballegro.so"], "allegro"),
            (["lib/arm64-v8a/libebitenmobile.so"], "ebitengine"),
            (["lib/arm64-v8a/liblibretrodroid.so"], "libretro"),
            (["lib/arm64-v8a/libxul.so"], "gecko"),
            (["lib/arm64-v8a/libchrome.so"], "chromium"),
            (["AndroidManifest.xml", "classes.dex"], "android-sdk"),
        ]
        for file_list, expected_engine in cases:
            with self.subTest(expected_engine=expected_engine, file_list=file_list):
                info = inspect_apk.detect_engine(file_list)
                self.assertEqual(info["engine"], expected_engine)

    def test_detect_engine_from_manifest_components(self):
        cases = [
            ("com.unity3d.player.UnityPlayerActivity", "unity"),
            ("com.epicgames.unreal.GameActivity", "unreal"),
            ("org.godotengine.godot.GodotActivity", "godot"),
            ("org.cocos2dx.lib.Cocos2dxActivity", "cocos"),
            ("org.libsdl.app.SDLActivity", "sdl"),
            ("io.flutter.embedding.android.FlutterActivity", "flutter"),
            ("com.facebook.react.ReactActivity", "react-native"),
            ("org.qtproject.qt.android.bindings.QtActivity", "qt"),
            ("com.dynamo.android.DefoldActivity", "defold"),
            ("com.yoyogames.runner.RunnerActivity", "gamemaker"),
            ("org.renpy.android.PythonSDLActivity", "renpy"),
            ("org.love2d.android.GameActivity", "love"),
            ("android.app.NativeActivity", "android-ndk"),
        ]
        for activity, expected_engine in cases:
            with self.subTest(activity=activity):
                root = inspect_apk.parse_axml(
                    build_axml(make_manifest_tree(package="org.example.app", activity_name=activity))
                )
                info = inspect_apk.detect_engine(["AndroidManifest.xml"], manifest_root=root)
                self.assertEqual(info["engine"], expected_engine)

    def test_detect_engine_versions_and_graphics_api(self):
        unity = inspect_apk.detect_engine(
            ["lib/arm64-v8a/libunity.so", "assets/bin/Data/globalgamemanagers"],
            binary_blobs={
                "assets/bin/Data/globalgamemanagers": b"\x00\x002022.3.55f1\x00",
                "lib/arm64-v8a/libunity.so": b"libGLESv3.so\x00libvulkan.so\x00",
            },
        )
        self.assertEqual(unity, {"engine": "unity", "engine_version": "2022.3.55f1", "graphics_api": "both"})

        unreal = inspect_apk.detect_engine(
            ["lib/arm64-v8a/libUE4.so"],
            binary_blobs={"lib/arm64-v8a/libUE4.so": b"++UE4+Release-4.15\x00libGLESv2.so\x00"},
        )
        self.assertEqual(unreal, {"engine": "unreal", "engine_version": "4.15", "graphics_api": "opengl_es"})

        godot = inspect_apk.detect_engine(
            ["lib/arm64-v8a/libgodot_android.so", "assets/.godot/uid"],
            binary_blobs={"lib/arm64-v8a/libgodot_android.so": b"Godot Engine v4.6.3.stable\x00vkCreateInstance\x00"},
        )
        self.assertEqual(godot, {"engine": "godot", "engine_version": "4.6.3.stable", "graphics_api": "vulkan"})

        qt = inspect_apk.detect_engine(
            ["lib/arm64-v8a/libQt6Core_arm64-v8a.so"],
            binary_blobs={"lib/arm64-v8a/libQt6Core_arm64-v8a.so": b"Qt 6.10.1\x00"},
        )
        self.assertEqual(qt, {"engine": "qt", "engine_version": "6.10.1", "graphics_api": "none"})

        ebiten = inspect_apk.detect_engine(
            ["lib/arm64-v8a/libgojni.so"],
            binary_blobs={"lib/arm64-v8a/libgojni.so": b"dep\tgithub.com/hajimehoshi/ebiten/v2\tv2.10.5\nlibGLESv2.so\x00"},
        )
        self.assertEqual(ebiten, {"engine": "ebitengine", "engine_version": "2.10.5", "graphics_api": "opengl_es"})

        renpy = inspect_apk.detect_engine(
            ["lib/arm64-v8a/librenpython.so", "assets/x-game/x-script_version.txt"],
            binary_blobs={"assets/x-game/x-script_version.txt": b"(8, 5, 2)\n"},
        )
        self.assertEqual(renpy, {"engine": "renpy", "engine_version": "8.5.2", "graphics_api": "none"})

        sdl = inspect_apk.detect_engine(
            ["lib/arm64-v8a/libSDL3.so"],
            binary_blobs={"lib/arm64-v8a/libSDL3.so": b"release-3.4.2\x00libGLESv2.so\x00vkCreateInstance\x00"},
        )
        self.assertEqual(sdl, {"engine": "sdl", "engine_version": "3.4.2", "graphics_api": "both"})

        libgdx = inspect_apk.detect_engine(["lib/arm64-v8a/libgdx.so"])
        self.assertEqual(libgdx, {"engine": "libgdx", "engine_version": None, "graphics_api": "opengl_es"})

    def test_inspects_xapk_and_summarizes_engines(self):
        base_buf = io.BytesIO()
        with zipfile.ZipFile(base_buf, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.xapkgame")))
        split_buf = io.BytesIO()
        with zipfile.ZipFile(split_buf, "w") as zf:
            zf.writestr("lib/arm64-v8a/libunity.so", b"libGLESv3.so\x00")

        xapk_path = self.root / "game.xapk"
        with zipfile.ZipFile(xapk_path, "w") as zf:
            zf.writestr("manifest.json", '{"package_name":"org.example.xapkgame"}')
            zf.writestr("org.example.xapkgame.apk", base_buf.getvalue())
            zf.writestr("config.arm64_v8a.apk", split_buf.getvalue())
            zf.writestr("Android/obb/org.example.xapkgame/main.1.org.example.xapkgame.obb", b"obbdata")

        res = inspect_apk.inspect_apk(xapk_path)
        self.assertEqual(res["package_name"], "org.example.xapkgame")
        self.assertEqual(res["native_code"], "arm64-v8a")
        self.assertEqual(res["engine"], "unity")
        self.assertEqual(res["graphics_api"], "opengl_es")

        manifest = {
            "apps": [
                {"id": "a", "engine": "unity"},
                {"id": "b", "engine": "unity"},
                {"id": "c", "engine": "godot"},
            ]
        }
        summary = inspect_apk.summarize_engines(manifest)
        self.assertEqual(summary["total"], 3)
        self.assertEqual(summary["counts"], {"unity": 2, "godot": 1})
        self.assertIn("defold", summary["uncovered_engines"])
        self.assertNotIn("unity", summary["uncovered_engines"])
        self.assertEqual(summary["under_three_engines"], ["unity", "godot"])
        text = inspect_apk.format_engine_summary(summary)
        self.assertIn("Engine summary (3 apps):", text)
        self.assertIn("Uncovered target engines:", text)
        self.assertIn("defold", text)


class TestElf64Needed(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self.tmpdir.name)

    def tearDown(self):
        self.tmpdir.cleanup()

    def test_reads_dt_needed_ignores_other_tags_and_stops_at_dt_null(self):
        # Put an unreferenced string in .dynstr and a fake DT_NEEDED after DT_NULL.
        extra_str = b"libafter_null.so\x00libunreferenced.so\x00"
        elf = build_elf64(
            needed=["libGLESv3.so", "libvulkan.so", "liblog.so"],
            extra_dyn=[(14, 1), (4, 0x1000)],  # DT_SONAME, DT_HASH
            trailing_dyn=[(1, 1)],  # DT_NEEDED after DT_NULL must be ignored
            strtab_extra=extra_str,
        )
        self.assertEqual(
            inspect_apk._read_elf64_needed(elf),
            ["libGLESv3.so", "libvulkan.so", "liblog.so"],
        )

    def test_inspect_apk_and_detect_engine_rely_on_elf64_dt_needed(self):
        # Use GLES/Vulkan sonames that do NOT match the literal fallback strings
        # (libGLESv3.so, libGLESv2.so, libGLESv1_CM.so, libEGL.so, libvulkan.so, vkCreateInstance).
        needed_elf = build_elf64(needed=["libGLES_mali.so", "libvulkan_loader.so", "liblog.so"])
        self.assertEqual(
            inspect_apk._read_elf64_needed(needed_elf),
            ["libGLES_mali.so", "libvulkan_loader.so", "liblog.so"],
        )

        apk_path = self.root / "elf_deps.apk"
        with zipfile.ZipFile(apk_path, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.elfdeps")))
            zf.writestr("lib/arm64-v8a/libcustom.so", needed_elf)

        res = inspect_apk.inspect_apk(apk_path)
        self.assertEqual(res["graphics_api"], "both")

        # Same strings sitting unreferenced in .dynstr (no DT_NEEDED) must NOT trigger detection.
        unreferenced_elf = build_elf64(
            extra_dyn=[(4, 0x1000)],
            strtab_extra=b"libGLES_mali.so\x00libvulkan_loader.so\x00",
        )
        self.assertEqual(inspect_apk._read_elf64_needed(unreferenced_elf), [])
        unreferenced_apk = self.root / "elf_unref.apk"
        with zipfile.ZipFile(unreferenced_apk, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.elfunref")))
            zf.writestr("lib/arm64-v8a/libcustom.so", unreferenced_elf)
        self.assertEqual(inspect_apk.inspect_apk(unreferenced_apk)["graphics_api"], "none")


class TestHostileInputs(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self.tmpdir.name)

    def tearDown(self):
        self.tmpdir.cleanup()

    def _patch_zip_declared_size(self, zip_bytes: bytes, target_name: str, fake_size: int) -> bytes:
        """Patch the uncompressed file_size in both local and central directory headers."""
        data = bytearray(zip_bytes)
        name_bytes = target_name.encode("utf-8")
        # Patch central directory header (PK\x01\x02).
        cd_pos = data.find(b"PK\x01\x02")
        found = False
        while cd_pos != -1:
            fname_len, extra_len, comment_len = struct.unpack_from("<HHH", data, cd_pos + 28)
            entry_name = bytes(data[cd_pos + 46 : cd_pos + 46 + fname_len])
            if entry_name == name_bytes:
                struct.pack_into("<I", data, cd_pos + 24, fake_size)
                local_off = struct.unpack_from("<I", data, cd_pos + 42)[0]
                struct.pack_into("<I", data, local_off + 22, fake_size)
                found = True
                break
            cd_pos = data.find(b"PK\x01\x02", cd_pos + 46 + fname_len + extra_len + comment_len)
        self.assertTrue(found, f"Entry {target_name} not found in test ZIP")
        return bytes(data)

    def test_rejects_zip_bomb_in_native_lib_and_manifest(self):
        bomb_payload = b"\x00" * (2 * 1024 * 1024)  # 2 MiB of zeros (~1000:1 deflate ratio)
        apk_lib = self.root / "lib_bomb.apk"
        with zipfile.ZipFile(apk_lib, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.bomb")))
            zf.writestr("lib/arm64-v8a/libbomb.so", bomb_payload)
        with self.assertRaisesRegex(ValueError, "compression ratio"):
            inspect_apk.inspect_apk(apk_lib)

        apk_manifest = self.root / "manifest_bomb.apk"
        with zipfile.ZipFile(apk_manifest, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("AndroidManifest.xml", bomb_payload)
        with self.assertRaisesRegex(ValueError, "compression ratio"):
            inspect_apk.inspect_apk(apk_manifest)

    def test_rejects_huge_declared_entry_size(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.huge")))
            zf.writestr("assets/dummy.bin", b"small")

        # Declared manifest size above MAX_MANIFEST_BYTES fails before reading.
        huge_manifest = self.root / "huge_manifest.apk"
        huge_manifest.write_bytes(
            self._patch_zip_declared_size(
                buf.getvalue(), "AndroidManifest.xml", inspect_apk.MAX_MANIFEST_BYTES + 1
            )
        )
        with self.assertRaisesRegex(ValueError, "declares .* exceeding limit"):
            inspect_apk.inspect_apk(huge_manifest)

        # Declared size above MAX_DECLARED_ENTRY_BYTES fails during archive validation.
        huge_entry = self.root / "huge_entry.apk"
        huge_entry.write_bytes(
            self._patch_zip_declared_size(buf.getvalue(), "assets/dummy.bin", 0xFFFFFFFF)
        )
        with patch.object(inspect_apk, "MAX_DECLARED_ENTRY_BYTES", 1024 * 1024):
            with self.assertRaisesRegex(ValueError, "declares size"):
                inspect_apk.inspect_apk(huge_entry)

    def test_rejects_nested_archive_depth_count_and_total_budget(self):
        # Depth > 1: .apks containing a manifest-less base.apk wrapping inner.apk,
        # or .apks containing another .apks/.xapk bundle.
        inner_buf = io.BytesIO()
        with zipfile.ZipFile(inner_buf, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.inner")))
        wrapper_buf = io.BytesIO()
        with zipfile.ZipFile(wrapper_buf, "w") as zf:
            zf.writestr("nested.apk", inner_buf.getvalue())
        deep_apks = self.root / "deep.apks"
        with zipfile.ZipFile(deep_apks, "w") as zf:
            zf.writestr("base.apk", wrapper_buf.getvalue())
        with self.assertRaisesRegex(ValueError, "depth exceeds limit"):
            inspect_apk.inspect_apk(deep_apks)

        nested_bundle = self.root / "nested_bundle.apks"
        with zipfile.ZipFile(nested_bundle, "w") as zf:
            zf.writestr("base.apk", inner_buf.getvalue())
            zf.writestr("extra.apks", inner_buf.getvalue())
        with self.assertRaisesRegex(ValueError, "depth exceeds limit"):
            inspect_apk.inspect_apk(nested_bundle)

        # Legitimate split APKS where base.apk has AndroidManifest.xml and carries an .apk asset
        # (e.g. App Manager's frameworks/android/android-36.apk) must be accepted without recursing.
        asset_base = io.BytesIO()
        with zipfile.ZipFile(asset_base, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.withasset")))
            zf.writestr("frameworks/android/android-36.apk", b"not-even-opened")
        valid_apks = self.root / "with_apk_asset.apks"
        with zipfile.ZipFile(valid_apks, "w") as zf:
            zf.writestr("base.apk", asset_base.getvalue())
        res = inspect_apk.inspect_apk(valid_apks)
        self.assertEqual(res["package_name"], "org.example.withasset")

        # Too many nested APKs (> MAX_NESTED_APKS).
        clean_base = io.BytesIO()
        with zipfile.ZipFile(clean_base, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.many")))
        many_apks = self.root / "many.apks"
        with zipfile.ZipFile(many_apks, "w") as zf:
            zf.writestr("base.apk", clean_base.getvalue())
            for i in range(inspect_apk.MAX_NESTED_APKS):
                zf.writestr(f"config.s{i}.apk", b"PK\x05\x06" + b"\x00" * 18)
        with self.assertRaisesRegex(ValueError, "nested APKs, exceeding limit"):
            inspect_apk.inspect_apk(many_apks)

        # Shared total decompressed read budget across members.
        budget_apk = self.root / "budget.apk"
        with zipfile.ZipFile(budget_apk, "w", zipfile.ZIP_STORED) as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.budget")))
            zf.writestr("lib/arm64-v8a/liba.so", b"A" * 4096)
            zf.writestr("lib/arm64-v8a/libb.so", b"B" * 4096)
        with patch.object(inspect_apk, "MAX_TOTAL_READ_BYTES", 6000):
            with self.assertRaisesRegex(ValueError, "total read limit|Total decompressed bytes"):
                inspect_apk.inspect_apk(budget_apk)

    def test_rejects_truncated_and_lying_elf_headers(self):
        # Truncated ELF header (4 bytes and 32 bytes).
        for bad in (b"\x7fELF", b"\x7fELF\x02\x01\x01" + b"\x00" * 25):
            with self.assertRaisesRegex(ValueError, "Truncated ELF header"):
                inspect_apk._read_elf64_needed(bad)

        # Invalid class / endianness.
        bad_class = b"\x7fELF\x99\x01\x01" + b"\x00" * 57
        with self.assertRaisesRegex(ValueError, "Invalid ELF header"):
            inspect_apk._read_elf64_needed(bad_class)

        # Absurd section header count (> MAX_ELF_SECTIONS).
        too_many_sh = (
            b"\x7fELF\x02\x01\x01"
            + b"\x00" * 9
            + struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, 0, 64, 0, 64, 0, 0, 64, inspect_apk.MAX_ELF_SECTIONS + 1, 0)
        )
        with self.assertRaisesRegex(ValueError, "section header count"):
            inspect_apk._read_elf64_needed(too_many_sh)

        # Lying e_shoff past EOF.
        lying_shoff = (
            b"\x7fELF\x02\x01\x01"
            + b"\x00" * 9
            + struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, 0, 0xFFFF0000, 0, 64, 0, 0, 64, 2, 0)
        )
        with self.assertRaisesRegex(ValueError, "exceeds file size"):
            inspect_apk._read_elf64_needed(lying_shoff)

        # Lying e_shentsize < 64.
        bad_entsize = (
            b"\x7fELF\x02\x01\x01"
            + b"\x00" * 9
            + struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, 0, 64, 0, 64, 0, 0, 16, 1, 0)
            + b"\x00" * 64
        )
        with self.assertRaisesRegex(ValueError, "Invalid ELF section header table"):
            inspect_apk._read_elf64_needed(bad_entsize)

        # SHT_DYNAMIC claiming sh_size above MAX_ELF_DYNAMIC_BYTES.
        e_ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
        ehdr = e_ident + struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, 0, 64, 0, 64, 0, 0, 64, 2, 0)
        null_sh = struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        huge_dyn_sh = struct.pack(
            "<IIQQQQIIQQ", 0, 6, 0, 0, 0, inspect_apk.MAX_ELF_DYNAMIC_BYTES + 16, 1, 0, 8, 16
        )
        with self.assertRaisesRegex(ValueError, "SHT_DYNAMIC size"):
            inspect_apk._read_elf64_needed(ehdr + null_sh + huge_dyn_sh)

        # SHT_DYNAMIC pointing past EOF.
        oob_dyn_sh = struct.pack("<IIQQQQIIQQ", 0, 6, 0, 0, 99999, 32, 1, 0, 8, 16)
        with self.assertRaisesRegex(ValueError, "SHT_DYNAMIC range"):
            inspect_apk._read_elf64_needed(ehdr + null_sh + oob_dyn_sh)

        # SHT_DYNAMIC with invalid sh_link = 0.
        bad_link_sh = struct.pack("<IIQQQQIIQQ", 0, 6, 0, 0, 0, 16, 0, 0, 8, 16)
        with self.assertRaisesRegex(ValueError, "sh_link"):
            inspect_apk._read_elf64_needed(ehdr + null_sh + bad_link_sh)

        # DT_NEEDED offset outside .dynstr.
        bad_needed = build_elf64(extra_dyn=[(1, 99999)])
        with self.assertRaisesRegex(ValueError, "DT_NEEDED offset"):
            inspect_apk._read_elf64_needed(bad_needed)

        # DT_NEEDED pointing to unterminated string in .dynstr.
        unterminated = bytearray(build_elf64(needed=["libfoo.so"]))
        # Overwrite the NUL terminator right after "libfoo.so" (at offset 64 + 1 + len("libfoo.so"))
        # and any trailing alignment padding up to dyn_off with non-zero bytes.
        str_start = 64 + 1
        for i in range(str_start, str_start + 15):
            if unterminated[i] == 0:
                unterminated[i] = ord("x")
        with self.assertRaisesRegex(ValueError, "NUL-terminated"):
            inspect_apk._read_elf64_needed(bytes(unterminated))

        # Oversized soname (> MAX_ELF_SONAME_BYTES).
        long_soname = build_elf64(needed=["lib" + ("a" * (inspect_apk.MAX_ELF_SONAME_BYTES + 10)) + ".so"])
        with self.assertRaisesRegex(ValueError, "soname length"):
            inspect_apk._read_elf64_needed(long_soname)

        # End-to-end: hostile ELF inside an APK fails cleanly.
        corrupt_apk = self.root / "corrupt_elf.apk"
        with zipfile.ZipFile(corrupt_apk, "w") as zf:
            zf.writestr("AndroidManifest.xml", build_axml(make_manifest_tree(package="org.example.badelf")))
            zf.writestr("lib/arm64-v8a/libbad.so", lying_shoff)
        with self.assertRaisesRegex(ValueError, "exceeds file size"):
            inspect_apk.inspect_apk(corrupt_apk)

    def test_rejects_path_tricks_and_never_writes_files(self):
        bad_names = [
            "../escape.txt",
            "lib/arm64-v8a/../../escape.so",
            "/etc/passwd",
            "C:/Windows/evil.so",
            "assets\\evil.txt",
            "assets/bad\x01name.txt",
        ]
        axml = build_axml(make_manifest_tree(package="org.example.pathtrick"))
        for idx, bad_name in enumerate(bad_names):
            with self.subTest(bad_name=bad_name):
                apk_path = self.root / f"trick_{idx}.apk"
                with zipfile.ZipFile(apk_path, "w") as zf:
                    zf.writestr("AndroidManifest.xml", axml)
                    zf.writestr(bad_name, b"payload")
                before = sorted(p.relative_to(self.root) for p in self.root.rglob("*"))
                with self.assertRaises(ValueError):
                    inspect_apk.inspect_apk(apk_path)
                after = sorted(p.relative_to(self.root) for p in self.root.rglob("*"))
                self.assertEqual(before, after, "inspect_apk must never create or extract files")

        # Also reject path traversal hidden inside a nested split APK.
        bad_split = io.BytesIO()
        with zipfile.ZipFile(bad_split, "w") as zf:
            zf.writestr("AndroidManifest.xml", axml)
            zf.writestr("../../nested_escape.so", b"payload")
        apks_path = self.root / "nested_trick.apks"
        with zipfile.ZipFile(apks_path, "w") as zf:
            zf.writestr("base.apk", bad_split.getvalue())
        before = sorted(p.relative_to(self.root) for p in self.root.rglob("*"))
        with self.assertRaisesRegex(ValueError, "path traversal"):
            inspect_apk.inspect_apk(apks_path)
        after = sorted(p.relative_to(self.root) for p in self.root.rglob("*"))
        self.assertEqual(before, after)

    def test_rejects_hostile_axml(self):
        # Absurd string pool count (> MAX_AXML_STRINGS).
        sp_hdr = struct.pack("<HHI", 0x0001, 28, 28) + struct.pack(
            "<IIIII", inspect_apk.MAX_AXML_STRINGS + 1, 0, 0x100, 28, 0
        )
        doc = struct.pack("<HHI", 0x0003, 8, 8 + len(sp_hdr)) + sp_hdr
        with self.assertRaisesRegex(ValueError, "string pool count"):
            inspect_apk.parse_axml(doc)

        # Invalid zero-length chunk (would infinite-loop without validation).
        bad_chunk = struct.pack("<HHI", 0x0003, 8, 16) + struct.pack("<HHI", 0x0102, 8, 0)
        with self.assertRaisesRegex(ValueError, "Invalid AXML chunk size"):
            inspect_apk.parse_axml(bad_chunk)

        # Excessive nesting depth (> MAX_AXML_DEPTH).
        with patch.object(inspect_apk, "MAX_AXML_DEPTH", 3):
            deep_tree = ("manifest", [(None, "package", "org.example.deep")], [("a", [], [("b", [], [("c", [], [])])])])
            with self.assertRaisesRegex(ValueError, "nesting depth"):
                inspect_apk.parse_axml(build_axml(deep_tree))


class TestInspectorBounds(unittest.TestCase):
    """Each input once went past a bound, or met a guard that no test reached."""

    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self.tmpdir.name)
        self.manifest = build_axml(make_manifest_tree(package="org.example.bounds"))

    def tearDown(self):
        self.tmpdir.cleanup()

    def _apk(self, members, compression=zipfile.ZIP_STORED) -> Path:
        path = self.root / "bounds.apk"
        with zipfile.ZipFile(path, "w", compression) as archive:
            for name, data in members:
                archive.writestr(name, data)
        return path

    def _refuses(self, path: Path, message: str) -> None:
        with self.assertRaisesRegex(ValueError, message):
            inspect_apk.inspect_apk(path)

    def test_refuses_compression_that_zipfile_cannot_bound(self):
        for method in (zipfile.ZIP_BZIP2, zipfile.ZIP_LZMA):
            path = self._apk([("AndroidManifest.xml", self.manifest)], method)
            self._refuses(path, "unsupported compression")

    def test_refuses_repeated_and_nul_member_names(self):
        with self.assertWarns(UserWarning):
            path = self._apk([("AndroidManifest.xml", self.manifest)] * 2)
        self._refuses(path, "appears twice")
        path = self._apk([("AndroidManifest.xml_x", self.manifest)])
        path.write_bytes(path.read_bytes().replace(b"xml_x", b"xml\x00x"))
        self._refuses(path, "control characters")

    def test_bounds_the_central_directory_and_entry_count(self):
        path = self._apk([("AndroidManifest.xml", self.manifest), ("a", b"")])
        with patch.object(inspect_apk, "MAX_CENTRAL_DIRECTORY_BYTES", 64):
            self._refuses(path, "central directory exceeds")
        with patch.object(inspect_apk, "MAX_ARCHIVE_ENTRIES", 1):
            self._refuses(path, "2 entries")

    def test_string_pool_offsets_cannot_multiply_the_text(self):
        # Three strings of 20 bytes, so a budget of 40 is too small for them.
        data = build_axml(("manifest", [(None, "package", "org.example.abcdefgh")], []))
        with patch.object(inspect_apk, "MAX_AXML_STRING_BYTES", 8):
            with self.assertRaisesRegex(ValueError, "AXML strings"):
                inspect_apk.parse_axml(data)
        pool = bytearray(data[8:])
        count = struct.unpack_from("<I", pool, 8)[0]
        pool[28 : 28 + 4 * count] = bytes(4 * count)
        strings = inspect_apk._parse_string_pool(
            bytes(pool[: struct.unpack_from("<I", pool, 4)[0]]), inspect_apk._ReadBudget(1 << 10)
        )
        self.assertTrue(all(text is strings[0] for text in strings))

    def test_bounds_class_names_and_chunk_count(self):
        with self.assertRaisesRegex(ValueError, "Class name exceeds"):
            inspect_apk._resolve_class_name("p" * 4096, ".Main")
        with patch.object(inspect_apk, "MAX_AXML_CHUNKS", 1):
            with self.assertRaisesRegex(ValueError, "chunk count"):
                inspect_apk.parse_axml(self.manifest)

    def test_bounds_elf_dynamic_sections_entries_and_strings(self):
        elf = build_elf64(needed=["libGLESv2.so"])
        with patch.object(inspect_apk, "MAX_ELF_STRTAB_BYTES", 4):
            with self.assertRaisesRegex(ValueError, "string table size"):
                inspect_apk._read_elf64_needed(elf)
        with patch.object(inspect_apk, "MAX_ELF_DYNAMIC_ENTRIES", 1):
            with self.assertRaisesRegex(ValueError, "entries exceed"):
                inspect_apk._read_elf64_needed(elf)
        # A second copy of the dynamic section header, which is the last one.
        twice = bytearray(elf + elf[-64:])
        struct.pack_into("<H", twice, 60, struct.unpack_from("<H", twice, 60)[0] + 1)
        with self.assertRaisesRegex(ValueError, "2 dynamic sections"):
            inspect_apk._read_elf64_needed(bytes(twice))

    def test_damaged_packages_raise_value_error_and_exit_cleanly(self):
        deep = "[" * 100000 + "]" * 100000
        path = self._apk([("manifest.json", deep), ("other.apk", b"")])
        self._refuses(path, "Invalid package")
        path.write_bytes(b"not a zip")
        self._refuses(path, "Invalid package")
        self.assertEqual(inspect_apk.main([str(path)]), 1)

    def test_bounds_member_nested_apk_and_meta_json_sizes(self):
        # MAX_MEMBER_BYTES: declared size over limit.
        so_apk = self._apk([("AndroidManifest.xml", self.manifest), ("lib/arm64-v8a/liba.so", b"A" * 256)])
        with patch.object(inspect_apk, "MAX_MEMBER_BYTES", 128):
            self._refuses(so_apk, "exceeding limit 128")

        # MAX_NESTED_APK_BYTES: split APK inside an .apks over limit.
        base_buf = io.BytesIO()
        with zipfile.ZipFile(base_buf, "w", zipfile.ZIP_STORED) as zf:
            zf.writestr("AndroidManifest.xml", self.manifest)
        apks_path = self.root / "nested_limit.apks"
        with zipfile.ZipFile(apks_path, "w", zipfile.ZIP_STORED) as zf:
            zf.writestr("base.apk", base_buf.getvalue())
        with patch.object(inspect_apk, "MAX_NESTED_APK_BYTES", 64):
            self._refuses(apks_path, "exceeding limit 64")

        # MAX_META_JSON_BYTES: manifest.json inside an .xapk over limit.
        xapk_path = self.root / "meta_limit.xapk"
        with zipfile.ZipFile(xapk_path, "w", zipfile.ZIP_STORED) as zf:
            zf.writestr("manifest.json", '{"package_name":"org.example.bounds","pad":"' + ("x" * 128) + '"}')
            zf.writestr("org.example.bounds.apk", base_buf.getvalue())
        with patch.object(inspect_apk, "MAX_META_JSON_BYTES", 32):
            self._refuses(xapk_path, "exceeding limit 32")

    def test_bounds_total_entries_across_nested_apks(self):
        # Two split APKs each under MAX_ARCHIVE_ENTRIES whose combined entry count exceeds
        # MAX_TOTAL_ARCHIVE_ENTRIES must be rejected.
        split_a = io.BytesIO()
        with zipfile.ZipFile(split_a, "w", zipfile.ZIP_STORED) as zf:
            zf.writestr("AndroidManifest.xml", self.manifest)
            for i in range(4):
                zf.writestr(f"res/a{i}.txt", b"x")
        split_b = io.BytesIO()
        with zipfile.ZipFile(split_b, "w", zipfile.ZIP_STORED) as zf:
            zf.writestr("AndroidManifest.xml", self.manifest)
            for i in range(4):
                zf.writestr(f"res/b{i}.txt", b"y")
        apks_path = self.root / "total_entries.apks"
        with zipfile.ZipFile(apks_path, "w", zipfile.ZIP_STORED) as zf:
            zf.writestr("base.apk", split_a.getvalue())
            zf.writestr("config.en.apk", split_b.getvalue())
        # Outer has 2 entries, base.apk has 5, config.en.apk has 5 -> 12 total (> 10).
        with patch.object(inspect_apk, "MAX_ARCHIVE_ENTRIES", 10), patch.object(
            inspect_apk, "MAX_TOTAL_ARCHIVE_ENTRIES", 10
        ):
            self._refuses(apks_path, "Total archive entries across package exceed limit 10")

    def test_bounds_the_directory_that_zipfile_reads_not_a_decoy(self):
        name = b"AndroidManifest.xml"
        local = struct.pack("<4s5H3I2H", b"PK\x03\x04", 20, 0, 0, 0, 0, 0, 0, 0, len(name), 0) + name

        def record(comment=b""):
            return (
                struct.pack(
                    "<4s6H3I5H2I", b"PK\x01\x02", 20, 20, 0, 0, 0, 0, 0, 0, 0,
                    len(name), 0, len(comment), 0, 0, 0, 0,
                )
                + name
                + comment
            )

        def end(size, comment_length=0, count=1):
            return struct.pack(
                "<4s4H2IH", b"PK\x05\x06", 0, 0, count, count, size, len(local), comment_length
            )

        small = len(record())
        # An end record whose comment reaches the end of the file hides in the last
        # directory record. zipfile takes the later one, which stops a byte short.
        directory = record() * 3 + record(end(small, comment_length=23))
        decoy = local + directory + end(len(directory), count=4) + b"\0"
        # The ZIP64 locator points one byte early, so zipfile falls back to the record
        # in front of the locator. The ordinary record stays small.
        directory = record() * 4
        zip64 = struct.pack(
            "<4sQ2H2I4Q", b"PK\x06\x06", 44, 45, 45, 0, 0, 4, 4, len(directory), len(local) - 1
        )
        locator = struct.pack(
            "<4sIQI", b"PK\x06\x07", 0, len(local) + len(directory) - 1, 1
        )
        fallback = local + directory + zip64 + locator + end(small)
        for data in (decoy, fallback):
            path = self.root / "directory.apk"
            path.write_bytes(data)
            with zipfile.ZipFile(path) as archive:
                self.assertEqual(len(archive.infolist()), 4)
            with patch.object(inspect_apk, "MAX_CENTRAL_DIRECTORY_BYTES", 2 * small):
                self._refuses(path, "central directory exceeds")

if __name__ == "__main__":
    unittest.main()
