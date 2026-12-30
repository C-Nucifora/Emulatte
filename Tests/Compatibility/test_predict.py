"""Unit tests for Tests/Compatibility/predict.py.

Run with: python3 -B -m unittest discover -s Tests/Compatibility
"""

from __future__ import annotations

import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, Dict

COMPAT_DIR = Path(__file__).resolve().parent
MANIFEST_PATH = COMPAT_DIR / "apps.json"

if str(COMPAT_DIR) not in sys.path:
    sys.path.insert(0, str(COMPAT_DIR))

import predict  # noqa: E402


def make_full_report(schema: int = 1) -> Dict[str, Any]:
    """Synthetic report offering every capability the schema can measure."""
    vk_features = {name: True for name in predict.VULKAN_LEVEL_1_FEATURES}
    report = {
        "schema": schema,
        "errors": [],
        "build": {
            "fingerprint": "emulatte/aosp_player_cf_arm64:17/TEST:user/release-keys",
            "sdk": 37,
            "securityPatch": "2026-12-05",
            "abis": ["arm64-v8a"],
            "pageSize": 16384,
            "ro.emulatte.revision": "0000000000000000000000000000000000000000",
            "ro.emulatte.features": "balloon",
        },
        "graphics": {
            "reported": "3.2",
            "extensionPack": True,
            "es2": {
                "vendor": "Emulatte",
                "renderer": "gfxstream",
                "version": "OpenGL ES 2.0",
                "maxTextureSize": 16384,
                "extensions": [
                    "GL_OES_compressed_ETC1_RGB8_texture",
                    "GL_KHR_texture_compression_astc_ldr",
                ],
                "compressedTextureFormats": [0x8D64, 0x93B0],
            },
            "es3": {
                "vendor": "Emulatte",
                "renderer": "gfxstream",
                "version": "OpenGL ES 3.2",
                "maxTextureSize": 16384,
                "extensions": [
                    "GL_ANDROID_extension_pack_es31a",
                    "GL_KHR_texture_compression_astc_ldr",
                    "GL_OES_compressed_ETC1_RGB8_texture",
                ],
                "compressedTextureFormats": [0x8D64, 0x9274, 0x93B0],
            },
            "vulkan": {
                "instanceVersion": "1.3.250",
                "devices": [
                    {
                        "name": "MoltenVK GPU",
                        "type": 1,
                        "apiVersion": "1.3.250",
                        "extensions": [
                            "VK_KHR_swapchain",
                            "VK_KHR_variable_pointers",
                            "VK_ANDROID_external_memory_android_hardware_buffer",
                        ],
                        "features": vk_features,
                    }
                ],
            },
        },
        "displays": [
            {
                "id": 0,
                "width": 960,
                "height": 1280,
                "densityDpi": 320,
                "refreshRate": 60.0,
                "modes": [{"width": 960, "height": 1280, "refreshRate": 60.0, "hdrTypes": []}],
                "cutout": None,
                "hdr": {"types": [], "min": 0.0, "max": 0.0, "maxAverage": 0.0},
            }
        ],
        "codecs": [],
        "audio": {
            "lowLatency": True,
            "pro": True,
            "android.media.property.OUTPUT_FRAMES_PER_BUFFER": "192",
            "android.media.property.OUTPUT_SAMPLE_RATE": "48000",
            "devices": [
                {
                    "id": 1,
                    "type": 2,
                    "input": False,
                    "output": True,
                    "sampleRates": [48000],
                    "channelMasks": [12],
                    "channelIndexMasks": [],
                    "encodings": [2],
                },
                {
                    "id": 2,
                    "type": 15,
                    "input": True,
                    "output": False,
                    "sampleRates": [48000],
                    "channelMasks": [16],
                    "channelIndexMasks": [],
                    "encodings": [2],
                },
            ],
        },
        "sensors": [
            {
                "name": "Accelerometer",
                "type": 1,
                "stringType": "android.sensor.accelerometer",
                "vendor": "AOSP",
                "range": 39.2,
                "resolution": 0.01,
                "minDelayUs": 10000,
            },
            {
                "name": "Gyroscope",
                "type": 4,
                "stringType": "android.sensor.gyroscope",
                "vendor": "AOSP",
                "range": 34.9,
                "resolution": 0.01,
                "minDelayUs": 10000,
            },
            {
                "name": "Magnetometer",
                "type": 2,
                "stringType": "android.sensor.magnetic_field",
                "vendor": "AOSP",
                "range": 2000.0,
                "resolution": 0.1,
                "minDelayUs": 10000,
            },
        ],
        "cameras": [
            {"id": "0", "facing": 1, "level": 0, "opened": True, "jpeg": [], "yuv": []},
            {"id": "1", "facing": 0, "level": 0, "opened": True, "jpeg": [], "yuv": []},
        ],
        "inputs": [],
        "features": {
            "reqGlEsVersion": "3.2",
            "android.hardware.audio.low_latency": 0,
            "android.hardware.audio.output": 0,
            "android.hardware.audio.pro": 0,
            "android.hardware.camera": 0,
            "android.hardware.camera.any": 0,
            "android.hardware.camera.front": 0,
            "android.hardware.faketouch": 0,
            "android.hardware.microphone": 0,
            "android.hardware.opengles.aep": 0,
            "android.hardware.screen.landscape": 0,
            "android.hardware.screen.portrait": 0,
            "android.hardware.sensor.accelerometer": 0,
            "android.hardware.sensor.compass": 0,
            "android.hardware.sensor.gyroscope": 0,
            "android.hardware.touchscreen": 0,
            "android.hardware.vulkan.compute": 0,
            "android.hardware.vulkan.level": 1,
            "android.hardware.vulkan.version": 0x00403000,
        },
        "memory": {"classMiB": 256, "largeClassMiB": 512, "lowRam": False},
        "storage": {
            "data": {"totalBytes": 16 << 30, "freeBytes": 8 << 30, "availableBytes": 8 << 30},
            "shared": {"totalBytes": 16 << 30, "freeBytes": 8 << 30, "availableBytes": 8 << 30},
        },
    }

    if schema == 2:
        report["sharedLibraries"] = ["android.test.runner"]
        report["nativeLibraries"] = ["libvulkan.so"]
        gpu = report["graphics"]["vulkan"]["devices"][0]
        gpu["limits"] = {"maxPerStageDescriptorStorageBuffers": 16}
        gpu["queueFamilies"] = [{"index": 0, "count": 1, "flags": 7}]
        gpu["features"].update(variablePointers=True, samplerYcbcrConversion=True)
    return report


def make_no_aep_no_vulkan_report(schema: int = 1) -> Dict[str, Any]:
    """Synthetic report lacking the Android Extension Pack, Vulkan and optional libraries."""
    report = make_full_report(schema)
    if schema == 2:
        report["sharedLibraries"] = []
        report["nativeLibraries"] = []
    report["graphics"]["extensionPack"] = False
    report["graphics"]["es3"]["extensions"] = [
        e for e in report["graphics"]["es3"]["extensions"] if e != "GL_ANDROID_extension_pack_es31a"
    ]
    report["graphics"]["vulkan"] = {"instanceVersion": "1.0.0", "devices": []}
    for key in (
        "android.hardware.opengles.aep",
        "android.hardware.vulkan.compute",
        "android.hardware.vulkan.level",
        "android.hardware.vulkan.version",
    ):
        report["features"].pop(key, None)
    return report


class TestPredictCorpus(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
        cls.apps = cls.manifest["apps"]

    def test_full_report_runs_all_except_unprobed_shared_library(self):
        result = predict.predict_all(self.apps, make_full_report())
        by_id = {row["id"]: row for row in result["apps"]}

        self.assertEqual(result["summary"]["expected_to_fail"], 0)
        self.assertEqual(by_id["azahar"]["status"], predict.STATUS_RUN)
        self.assertEqual(by_id["vita3k"]["status"], predict.STATUS_RUN)
        self.assertEqual(by_id["jslide2"]["status"], predict.STATUS_RUN)
        self.assertEqual(by_id["collective-club-maze"]["status"], predict.STATUS_RUN)
        self.assertEqual(by_id["anuto-td"]["status"], predict.STATUS_RUN)
        self.assertEqual(by_id["krita"]["status"], predict.STATUS_RUN)
        self.assertEqual(by_id["aaaaxy"]["status"], predict.STATUS_RUN)

        # aat declares required <uses-library android:name="android.test.runner">,
        # which probe schema 1 does not collect.
        self.assertEqual(by_id["aat"]["status"], predict.STATUS_UNKNOWN)
        self.assertIn("android.test.runner", by_id["aat"]["reason"])
        self.assertEqual(result["summary"]["unknown"], 1)
        self.assertEqual(result["summary"]["expected_to_run"], len(self.apps) - 1)

    def test_no_aep_and_no_vulkan_report_flags_azahar_and_vulkan_apps(self):
        result = predict.predict_all(self.apps, make_no_aep_no_vulkan_report())
        by_id = {row["id"]: row for row in result["apps"]}

        self.assertEqual(by_id["azahar"]["status"], predict.STATUS_MAY)
        self.assertIn("Extension Pack", by_id["azahar"]["reason"])

        for vk_id in ("vita3k", "jslide2", "collective-club-maze"):
            self.assertEqual(by_id[vk_id]["status"], predict.STATUS_MAY)
            self.assertIn("android.hardware.vulkan.version", by_id[vk_id]["reason"])

        self.assertEqual(result["summary"]["expected_to_fail"], 0)
        self.assertEqual(result["summary"]["may_not_work"], 4)
        self.assertEqual(result["summary"]["unknown"], 1)
        self.assertEqual(result["summary"]["expected_to_run"], len(self.apps) - 5)

    def test_schema_two_resolves_runner_in_both_reports(self):
        for report, status, failures, warnings in (
            (make_full_report(2), predict.STATUS_RUN, 0, 0),
            (make_no_aep_no_vulkan_report(2), predict.STATUS_FAIL, 1, 4),
        ):
            with self.subTest(status=status):
                result = predict.predict_all(self.apps, report)
                self.assertEqual(result["report_schema"], 2)
                self.assertEqual(result["summary"]["expected_to_fail"], failures)
                self.assertEqual(result["summary"]["may_not_work"], warnings)
                self.assertEqual(result["summary"]["unknown"], 0)
                aat = next(row for row in result["apps"] if row["id"] == "aat")
                self.assertEqual(aat["status"], status)
                if failures:
                    self.assertIn("android.test.runner", aat["reason"])

    def test_schema_one_guest_with_gles_31(self):
        report = make_full_report()
        graphics = report["graphics"]
        graphics["reported"] = report["features"]["reqGlEsVersion"] = "3.1"
        graphics["es3"]["version"] = "OpenGL ES 3.1"
        graphics["extensionPack"] = False
        graphics["es3"]["extensions"].remove("GL_ANDROID_extension_pack_es31a")
        del report["features"]["android.hardware.opengles.aep"]
        graphics["vulkan"]["instanceVersion"] = "1.4.323"
        gpu = graphics["vulkan"]["devices"][0]
        gpu["apiVersion"] = "1.4.323"
        gpu["features"]["geometryShader"] = False
        report["features"]["android.hardware.vulkan.version"] = 0x00404000
        report["features"]["android.hardware.vulkan.level"] = 0
        result = predict.predict_all(self.apps, report)
        self.assertEqual(result["summary"]["expected_to_run"], len(self.apps) - 2)
        self.assertEqual({r["id"]: r["status"] for r in result["apps"] if r["status"] != predict.STATUS_RUN},
                         {"azahar": predict.STATUS_MAY, "aat": predict.STATUS_UNKNOWN})
        line = next(line for line in predict.format_text(result).splitlines() if "azahar" in line)
        for text in ("may not work", "OpenGL ES 3.2", "3.1", "android.hardware.opengles.aep", "store filter"):
            self.assertIn(text, line)
        self.assertNotIn("expected_to_fail", line)

    def test_failed_es2_query_needs_a_driver_version(self):
        app = next(app for app in self.apps if app["id"] == "shattered-pixel-dungeon")
        for schema in (1, 2):
            with self.subTest(schema=schema):
                report = make_full_report(schema)
                del report["graphics"]["es2"]
                report["errors"].append({"path": "graphics.es2", "class": "java.lang.IllegalStateException",
                                         "message": "createContext EGL error 0x3009"})
                self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_RUN)

                del report["graphics"]["es3"]
                report["errors"].append({"path": "graphics.es3", "class": "java.lang.IllegalStateException",
                                         "message": "chooseConfig EGL error 0x3000"})
                result = predict.predict_app(app, report)
                self.assertEqual(result["status"], predict.STATUS_UNKNOWN)
                self.assertEqual(result["reasons"][0]["probe_field"], "graphics.es2.version")
                self.assertIn("createContext", result["reason"])

    def test_normal_phone_display_warns_for_tablet_only_krita(self):
        report = make_full_report(2)
        report["displays"][0]["width"] = 720
        report["displays"][0]["height"] = 1280
        report["displays"][0]["densityDpi"] = 320
        result = predict.predict_all(self.apps, report)
        by_id = {row["id"]: row for row in result["apps"]}
        self.assertEqual(by_id["krita"]["status"], predict.STATUS_MAY)
        self.assertIn("normal_screens is false", by_id["krita"]["reason"])

    def test_a_display_removed_during_the_probe_can_leave_screen_support_unknown(self):
        report = make_full_report(2)
        tablet = report["displays"][0]
        phone = dict(tablet, id=1, width=720)
        removed = {"id": 2}
        report["errors"].append({"path": "displays.2", "class": "IllegalArgumentException", "message": "gone"})
        krita = next(app for app in self.apps if app["id"] == "krita")
        for displays, status in (
            ([removed], predict.STATUS_UNKNOWN),
            ([phone, removed], predict.STATUS_UNKNOWN),
            ([dict(tablet, width=True)], predict.STATUS_UNKNOWN),
            ([dict(tablet, densityDpi=0)], predict.STATUS_UNKNOWN),
            ([dict(tablet, height=-1)], predict.STATUS_UNKNOWN),
            ([None, phone], predict.STATUS_UNKNOWN),
            ([removed, tablet], predict.STATUS_RUN),
            ([tablet, removed], predict.STATUS_RUN),
        ):
            with self.subTest(displays=displays):
                report["displays"] = displays
                self.assertEqual(predict.predict_app(krita, report)["status"], status)

    def test_rejects_unsupported_report_schema(self):
        for schema in (None, True, 0, 3, "2"):
            with self.subTest(schema=schema), self.assertRaises(ValueError):
                predict.predict_all(self.apps, {"schema": schema})

    def test_cli_text_and_json_always_exit_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            report_path = Path(tmp) / "no_aep.json"
            report_path.write_text(json.dumps(make_no_aep_no_vulkan_report()), encoding="utf-8")

            text_proc = subprocess.run(
                [sys.executable, "-B", str(COMPAT_DIR / "predict.py"), str(report_path)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(text_proc.returncode, 0, text_proc.stderr)
            self.assertIn("may not work", text_proc.stdout)
            self.assertIn("azahar", text_proc.stdout)
            self.assertIn("May not work by reason:", text_proc.stdout)

            json_proc = subprocess.run(
                [sys.executable, "-B", str(COMPAT_DIR / "predict.py"), str(report_path), "--json"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(json_proc.returncode, 0, json_proc.stderr)
            payload = json.loads(json_proc.stdout)
            azahar = next(row for row in payload["apps"] if row["id"] == "azahar")
            self.assertEqual(azahar["status"], "may_not_work")
            self.assertIn("store filter", azahar["note"])
            self.assertEqual(payload["summary"]["expected_to_fail"], 0)
            self.assertEqual(payload["summary"]["may_not_work"], 4)
            self.assertEqual(sum(payload["summary"]["by_reason"]["may_not_work"].values()), 4)
            self.assertEqual(payload["summary"]["total"], len(self.apps))


class TestPredictRules(unittest.TestCase):
    def _base_app(self, **overrides: Any) -> Dict[str, Any]:
        app: Dict[str, Any] = {
            "id": "sample",
            "name": "Sample",
            "package_name": "org.example.sample",
            "min_sdk": 24,
            "target_sdk": 35,
            "abis": ["arm64-v8a"],
            "required_features": [],
            "required_feature_versions": {},
            "required_gles_version": None,
            "required_gl_textures": [],
            "screen_requirements": {},
            "required_libraries": [],
            "required_native_libraries": [],
        }
        app.update(overrides)
        return app

    def test_library_requirements_distinguish_absent_and_unreadable_lists(self):
        for requirement, field, name in (
            ("required_libraries", "sharedLibraries", "android.test.runner"),
            ("required_native_libraries", "nativeLibraries", "libvulkan.so"),
        ):
            with self.subTest(field=field):
                app = self._base_app(**{requirement: [name]})
                self.assertEqual(predict.predict_app(app, make_full_report())["status"], predict.STATUS_UNKNOWN)
                report = make_full_report(2)
                self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_RUN)
                report[field] = []
                result = predict.predict_app(app, report)
                self.assertEqual(result["status"], predict.STATUS_FAIL)
                self.assertEqual(result["reasons"][0]["probe_field"], field)
                del report[field]
                self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_UNKNOWN)

    def test_partial_native_library_list_only_confirms_present_names(self):
        report = make_full_report(2)
        report["errors"].append({"path": "nativeLibraries./vendor/etc/public.libraries.txt"})
        for library, status in (("libvulkan.so", predict.STATUS_RUN), ("libother.so", predict.STATUS_UNKNOWN)):
            app = self._base_app(required_native_libraries=[library])
            self.assertEqual(predict.predict_app(app, report)["status"], status)

    def test_aep_requires_both_feature_and_driver_extension(self):
        report = make_full_report()
        report["graphics"]["es3"]["extensions"] = ["GL_KHR_texture_compression_astc_ldr"]
        app = self._base_app(required_features=["android.hardware.opengles.aep"])
        res = predict.predict_app(app, report)
        self.assertEqual(res["status"], predict.STATUS_MAY)
        self.assertIn("GL_ANDROID_extension_pack_es31a", res["reason"])

    def test_sdk_and_abi_checks(self):
        report = make_full_report()
        report["build"]["sdk"] = 28
        res_sdk = predict.predict_app(self._base_app(min_sdk=29), report)
        self.assertEqual(res_sdk["status"], predict.STATUS_FAIL)
        self.assertIn("min_sdk 29", res_sdk["reason"])

        report["build"]["abis"] = ["x86_64"]
        res_abi = predict.predict_app(self._base_app(abis=["arm64-v8a"]), report)
        self.assertEqual(res_abi["status"], predict.STATUS_FAIL)
        self.assertIn("no matching ABI", res_abi["reason"])

        # Pure Java/Kotlin app runs on any ABI.
        res_pure = predict.predict_app(self._base_app(min_sdk=24, abis=[]), report)
        self.assertEqual(res_pure["status"], predict.STATUS_RUN)

    def test_android_17_checks_the_target_independently_of_the_minimum(self):
        report = make_full_report()
        for target in (23, 24, 25, 26):
            with self.subTest(target=target):
                result = predict.predict_app(self._base_app(min_sdk=21, target_sdk=target), report)
                self.assertEqual(result["status"], predict.STATUS_FAIL if target < 24 else predict.STATUS_RUN)
                if target < 24:
                    self.assertIn("target_sdk 23", result["reason"])
                    self.assertIn("24", result["reason"])
        report["build"]["sdk"] = 33
        self.assertEqual(predict.predict_app(self._base_app(target_sdk=23), report)["status"], predict.STATUS_RUN)

    def test_unrecorded_target_does_not_inherit_an_arbitrary_minimum(self):
        report = make_full_report()
        app = self._base_app(min_sdk=21)
        del app["target_sdk"]
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_UNKNOWN)
        for target in (None, False, -1, "23"):
            with self.subTest(target=target):
                app["target_sdk"] = target
                self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_UNKNOWN)
        for effective in (0, 1, 23, 24):
            with self.subTest(effective=effective):
                app = self._base_app(target_sdk=None, effective_target_sdk=effective)
                result = predict.predict_app(app, report)
                self.assertEqual(result["status"], predict.STATUS_FAIL if effective < 24 else predict.STATUS_RUN)

    def test_max_sdk_is_a_store_filter(self):
        result = predict.predict_app(self._base_app(max_sdk=36), make_full_report())
        self.assertEqual(result["status"], predict.STATUS_MAY)
        self.assertIn("max_sdk 36", result["reason"])

    def test_install_blocker_takes_priority_over_a_store_filter(self):
        report = make_full_report(2)
        app = self._base_app(required_libraries=["missing"], required_features=["android.hardware.fake"])
        result = predict.predict_app(app, report)
        self.assertEqual(result["status"], predict.STATUS_FAIL)
        self.assertIn("missing shared library", result["reason"])
        self.assertEqual({r["status"] for r in result["reasons"]}, {predict.STATUS_FAIL, predict.STATUS_MAY})

    def test_gles_version_and_textures(self):
        report = make_full_report()
        report["graphics"]["es3"]["version"] = "OpenGL ES 3.1"
        res = predict.predict_app(self._base_app(required_gles_version="3.2"), report)
        self.assertEqual(res["status"], predict.STATUS_MAY)
        self.assertIn("3.1", res["reason"])

        # Texture compression matched by enum or rejected when absent.
        res_ok = predict.predict_app(
            self._base_app(required_gl_textures=["GL_KHR_texture_compression_astc_ldr"]),
            report,
        )
        self.assertEqual(res_ok["status"], predict.STATUS_RUN)

        res_bad = predict.predict_app(
            self._base_app(required_gl_textures=["GL_IMG_texture_compression_pvrtc"]),
            report,
        )
        self.assertEqual(res_bad["status"], predict.STATUS_MAY)
        self.assertIn("pvrtc", res_bad["reason"])

    def test_vulkan_version_level_and_compute_checks(self):
        report = make_full_report()
        report["graphics"]["vulkan"]["devices"][0]["apiVersion"] = "1.0.2"
        app_v = self._base_app(
            required_features=["android.hardware.vulkan.version"],
            required_feature_versions={"android.hardware.vulkan.version": 0x00400003},
        )
        res_v = predict.predict_app(app_v, report)
        self.assertEqual(res_v["status"], predict.STATUS_MAY)
        self.assertIn("1.0.2", res_v["reason"])

        report2 = make_full_report()
        report2["graphics"]["vulkan"]["devices"][0]["features"]["geometryShader"] = False
        app_l = self._base_app(
            required_features=["android.hardware.vulkan.level"],
            required_feature_versions={"android.hardware.vulkan.level": 1},
        )
        res_l = predict.predict_app(app_l, report2)
        self.assertEqual(res_l["status"], predict.STATUS_MAY)
        self.assertIn("geometryShader", res_l["reason"])

        report3 = make_full_report()
        report3["graphics"]["vulkan"]["devices"][0]["extensions"] = ["VK_KHR_swapchain"]
        app_c = self._base_app(required_features=["android.hardware.vulkan.compute"])
        res_c = predict.predict_app(app_c, report3)
        self.assertEqual(res_c["status"], predict.STATUS_MAY)
        self.assertIn("VK_KHR_variable_pointers", res_c["reason"])

    def test_schema_two_vulkan_compute_needs_one_capable_device(self):
        app = self._base_app(required_features=["android.hardware.vulkan.compute"])
        report = make_full_report(2)
        devices = report["graphics"]["vulkan"]["devices"]
        gpu = devices[0]
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_RUN)
        for field, value, reason in (
            ("features", {"variablePointers": False}, "variablePointers"),
            ("limits", {"maxPerStageDescriptorStorageBuffers": 15}, "maxPerStageDescriptorStorageBuffers"),
            ("queueFamilies", [{"flags": 5, "count": 1}], "compute queue"),
            ("extensions", [], "VK_KHR_variable_pointers"),
        ):
            with self.subTest(field=field):
                devices[:] = [dict(gpu, **{field: value})]
                result = predict.predict_app(app, report)
                self.assertEqual(result["status"], predict.STATUS_MAY)
                self.assertIn(reason, result["reason"])

        devices[:] = [dict(gpu, queueFamilies=[]), dict(gpu, extensions=[])]
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_MAY)
        del devices[0]["queueFamilies"]
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_UNKNOWN)
        devices.append(gpu)
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_RUN)

    def test_schema_two_vulkan_11_needs_conversion_on_the_matching_device(self):
        feature = "android.hardware.vulkan.version"
        app = self._base_app(required_features=[feature], required_feature_versions={feature: 0x00401000})
        report = make_full_report(2)
        devices = report["graphics"]["vulkan"]["devices"]
        gpu = devices[0]
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_RUN)
        devices[:] = [dict(gpu, apiVersion="1.0.3"), dict(gpu, features={"samplerYcbcrConversion": False})]
        result = predict.predict_app(app, report)
        self.assertEqual(result["status"], predict.STATUS_MAY)
        self.assertIn("samplerYcbcrConversion", result["reason"])
        devices[1]["features"].clear()
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_UNKNOWN)
        devices[:] = [dict(gpu, extensions=[])]
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_MAY)
        app["required_feature_versions"][feature] = 0x00400003
        self.assertEqual(predict.predict_app(app, report)["status"], predict.STATUS_RUN)

    def test_camera_microphone_sensor_and_screen_checks(self):
        report = make_full_report()
        report["cameras"] = []
        res_cam = predict.predict_app(
            self._base_app(required_features=["android.hardware.camera.any"]), report
        )
        self.assertEqual(res_cam["status"], predict.STATUS_MAY)

        report["audio"]["devices"] = [d for d in report["audio"]["devices"] if not d["input"]]
        res_mic = predict.predict_app(
            self._base_app(required_features=["android.hardware.microphone"]), report
        )
        self.assertEqual(res_mic["status"], predict.STATUS_MAY)

        report["sensors"] = []
        res_sen = predict.predict_app(
            self._base_app(required_features=["android.hardware.sensor.gyroscope"]), report
        )
        self.assertEqual(res_sen["status"], predict.STATUS_MAY)

        # Tablet-only xlarge display fails an app that sets xlarge_screens=False.
        tablet_report = copy.deepcopy(make_full_report())
        tablet_report["displays"][0]["width"] = 1920
        tablet_report["displays"][0]["height"] = 1200
        tablet_report["displays"][0]["densityDpi"] = 160
        res_scr = predict.predict_app(
            self._base_app(screen_requirements={"xlarge_screens": False, "normal_screens": True}),
            tablet_report,
        )
        self.assertEqual(res_scr["status"], predict.STATUS_MAY)
        self.assertIn("xlarge", res_scr["reason"])

    def test_missing_probe_section_or_error_is_unknown_not_fail(self):
        report = make_full_report()
        del report["features"]
        report["errors"].append({"path": "features", "class": "RuntimeException", "message": "failed"})
        res = predict.predict_app(
            self._base_app(required_features=["android.hardware.touchscreen"]), report
        )
        self.assertEqual(res["status"], predict.STATUS_UNKNOWN)
        self.assertIn("missing features map", res["reason"])


if __name__ == "__main__":
    unittest.main()
