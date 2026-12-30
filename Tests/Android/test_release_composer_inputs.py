"""Shortened compiler and ninja -t deps examples for the pinned Ranchu build."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import composer_inputs as composer


SERVICE = "android.hardware.graphics.composer3-service.ranchu"
HWC = "device/generic/goldfish/hals/hwc3"
DRM = f"out/obj/{SERVICE}/DrmClient.o"
DEBUG = "out/obj/mesa_util/u_debug.o"
CLANG = "prebuilts/clang/host/linux-x86/clang-r596125"
AIDL = ("out/gen/aidl/android.hardware.graphics.composer3-V6-ndk/include/"
        "aidl/android/hardware/graphics/composer3/IComposerClient.h")
DRM_DEPS = rf"""/work/aosp/{DRM}: \
  {HWC}/DrmClient.cpp {HWC}/DrmClient.h \
  /proc/self/cwd/system/libbase/include/android-base/unique_fd.h \
  {CLANG}/include/c++/v1/vector bionic/libc/include/stdint.h \
  external/minigbm/cros_gralloc/cros_gralloc_handle.h \
  external/libdrm/xf86drmMode.h external/libdrm/include/drm/drm_mode.h \
  /work/aosp/external/libdrm/include/./drm/drm.h \
  external/libdrm/include/drm/../drm/drm.h \
  external/libdrm/include/drm/drm_fourcc.h \
  {AIDL}
{HWC}/DrmClient.h:
external/libdrm/xf86drmMode.h:
"""
MESA_DEPS = r"""out/obj/mesa_util/u_debug.o: external/mesa3d/src/util/u_debug.c \
  external/mesa3d/src/util/u_debug.h external/mesa3d/src/util/u_atomic.h \
  ./external/mesa3d/src/util/macros.h bionic/libc/include/stdint.h
"""

INTERMEDIATES = "out/soong/.intermediates"
VARIANT = "android_vendor_arm64_armv8-a_static"
ROTATE = f"{INTERMEDIATES}/external/libyuv/libyuv/{VARIANT}/obj/external/libyuv/source/rotate_argb.o"
CLIENT = f"{INTERMEDIATES}/{HWC}/{SERVICE}/android_vendor_arm64_armv8-a_apex10000/obj/{HWC}/DrmClient.o"
NINJA = f"""{CLIENT}: #deps 4, deps mtime 1798103401938470231 (VALID)
    {HWC}/DrmClient.cpp
    external/libdrm/include/drm/drm.h
    {HWC}/DrmClient.h
    bionic/libc/include/stdint.h

/work/aosp/{ROTATE}: #deps 3, deps mtime 1798103401938470692 (VALID)
    external/libyuv/source/rotate_argb.cc
    /work/aosp/external/libyuv/include/libyuv/rotate_argb.h
    bionic/libc/include/stdint.h

"""


class ComposerInputs(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name)

    def write(self, name, text):
        path = self.work / name
        path.write_bytes(text.encode())
        return path

    def run_tool(self, *args):
        return subprocess.run([sys.executable, "-IB", composer.__file__, "--aosp-root", "/work/aosp", *args],
                              cwd=self.work, capture_output=True, text=True, env={"PATH": ""})

    def test_reads_all_file_groups_and_distinguishes_shared_project_revisions(self):
        paths = composer.credits(composer.NOTICE.read_text(encoding="utf-8"))
        self.assertEqual(len(paths - composer.TABLE_PATHS), 49)
        self.assertEqual(sum(name.startswith("external/mesa3d/src/") for name in paths), 38)
        self.assertIn("external/mesa3d/include/drm-uapi/virtgpu_drm.h", paths)
        self.assertIn("external/mesa3d/src/gfxstream/guest/platform/drm/DrmSync.h", paths)
        self.assertIn("external/libyuv/source/scale_common.cc", paths)
        trees = composer.pinned_trees()
        self.assertTrue(trees["external/rust/android-crates-io/crates/thiserror"])
        self.assertFalse(trees["external/rust/android-crates-io/crates/thiserror-impl"])
        self.assertFalse(trees["system/logging"])

    def test_depfiles_use_file_credits_even_inside_a_known_tree(self):
        drm = self.write("DrmClient.o.d", DRM_DEPS.replace("\n", "\r\n"))
        mesa = self.write("u_debug.o.d", MESA_DEPS)
        result = self.run_tool("--depfile", drm, mesa)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["noticeSha256"], hashlib.sha256(composer.NOTICE.read_bytes()).hexdigest())
        self.assertEqual(report["objects"], [DRM, DEBUG])
        self.assertEqual(report["listed"], sorted([
            "external/libdrm/xf86drmMode.h", "external/libdrm/include/drm/drm_mode.h",
            "external/libdrm/include/drm/drm.h", "external/libdrm/include/drm/drm_fourcc.h",
            "external/mesa3d/src/util/macros.h", "external/mesa3d/src/util/u_debug.h",
            "external/mesa3d/src/util/u_debug.c",
        ]))
        rows = {row["path"]: row for row in report["unlisted"]}
        self.assertEqual(list(rows), sorted([
            f"{HWC}/DrmClient.cpp", f"{HWC}/DrmClient.h", "system/libbase/include/android-base/unique_fd.h",
            f"{CLANG}/include/c++/v1/vector", "bionic/libc/include/stdint.h",
            "external/minigbm/cros_gralloc/cros_gralloc_handle.h", AIDL, "external/mesa3d/src/util/u_atomic.h",
        ]))
        self.assertEqual(rows["bionic/libc/include/stdint.h"]["objects"], [DRM, DEBUG])
        self.assertEqual(rows[f"{CLANG}/include/c++/v1/vector"]["pinnedTree"], CLANG)
        self.assertEqual(rows["external/mesa3d/src/util/u_atomic.h"]["pinnedTree"], "external/mesa3d")
        self.assertTrue(rows["external/mesa3d/src/util/u_atomic.h"]["treeInTable"])
        self.assertTrue(rows[f"{CLANG}/include/c++/v1/vector"]["treeInTable"])
        self.assertFalse(rows["external/minigbm/cros_gralloc/cros_gralloc_handle.h"]["treeInTable"])
        self.assertIsNone(rows[AIDL]["pinnedTree"])
        self.assertIsNone(rows[AIDL]["treeInTable"])
        self.assertTrue(rows[AIDL]["generated"])
        self.assertEqual(result.stdout, self.run_tool("--depfile", mesa, "--depfile", drm, mesa).stdout)
        self.assertEqual(set(self.work.iterdir()), {drm, mesa})

    def test_ninja_keeps_both_compilation_targets_and_deduplicates_normalized_inputs(self):
        deps = self.write("composer.deps", NINJA)
        rule = self.write("rotate.d", f"{ROTATE}: external/libyuv/source/rotate_argb.cc "
                          "external/libyuv/include/libyuv/rotate_argb.h ./bionic/libc/include/stdint.h\n")
        result = self.run_tool("--ninja-deps", deps, "--depfile", rule)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["objects"], [CLIENT, ROTATE])
        self.assertEqual(report["listed"], ["external/libdrm/include/drm/drm.h",
                                            "external/libyuv/source/rotate_argb.cc"])
        self.assertEqual(report["unlisted"][0], {
            "path": "bionic/libc/include/stdint.h", "pinnedTree": "bionic", "treeInTable": True,
            "generated": False, "objects": [CLIENT, ROTATE],
        })
        self.assertEqual(report["unlisted"][-1]["path"], "external/libyuv/include/libyuv/rotate_argb.h")

    def test_depfile_can_include_static_dependencies_and_startup_code(self):
        rules = self.write("objects.d", """\
out/obj/blake3/blake3_neon.o: external/mesa3d/src/util/blake3/blake3_neon.c
out/obj/crtbrand/arch-common_bionic_crtbrand.o: bionic/libc/arch-common/bionic/crtbrand.S
out/obj/libyuv/source_rotate_argb.o: external/libyuv/source/rotate_argb.cc external/libyuv/include/libyuv/row.h
""")
        report = composer.scan("/work/aosp", [(rules, composer.depfile)])
        self.assertEqual(report["listed"], ["external/libyuv/source/rotate_argb.cc"])
        self.assertEqual([row["pinnedTree"] for row in report["unlisted"]],
                         ["bionic", "external/libyuv", "external/mesa3d"])

    def test_generated_table_credit_is_specific_to_the_implementation_rule(self):
        table = "src/vulkan/util/vk_dispatch_table.c"
        header = "src/vulkan/util/vk_dispatch_table.h"
        base = "external/mesa3d/src/vulkan/util"
        generated = f"{base}/vk_dispatch_table_impl/gen/{table}"
        obj = f"{INTERMEDIATES}/{base}/vulkan_util/{VARIANT}/obj/.intermediates"
        for target, source, include in (
            ("out/obj/vulkan_util/gen_vk_dispatch_table.o", f"out/gen/genrule/vk_dispatch_table_impl/{table}",
             f"out/gen/genrule/vk_dispatch_table_headers/{header}"),
            (f"{obj}/{Path(generated).with_suffix('.o')}",
             f"{INTERMEDIATES}/{generated}", f"{INTERMEDIATES}/{base}/vk_dispatch_table_headers/gen/{header}"),
        ):
            with self.subTest(target=target):
                unknown = [include, source.replace("_impl/", "_headers/"), "other/vk_dispatch_table.c",
                           "other/src/util/macros.h", "other/xf86drmMode.h",
                           "external/mesa3d-copy/src/util/macros.h"]
                rule = self.write("dispatch.o.d", f"{target}: {source} " + " ".join(unknown))
                report = composer.scan("/work/aosp", [(rule, composer.depfile)])
                self.assertEqual(report["listed"], [source])
                self.assertEqual([row["path"] for row in report["unlisted"]], sorted(unknown))
                self.assertTrue(all(row["pinnedTree"] is None for row in report["unlisted"]))

    def test_depfile_escapes_are_distinct_from_literal_ninja_paths(self):
        rule = self.write("escaped.d", f"{DRM}: " + r"external/libdrm/a\ b\#c$$d\:e.h" + " # comment\n")
        ninja = self.write("literal.deps", f"{DRM}: #deps 1, deps mtime 123 (VALID)\n"
                           "    external/libdrm/a b#c$d:e.h")
        report = composer.scan("/work/aosp", [(rule, composer.depfile), (ninja, composer.ninja_deps)])
        self.assertEqual(report["unlisted"][0]["path"], "external/libdrm/a b#c$d:e.h")

    def test_no_unlisted_inputs_still_reports_the_scope_of_the_records(self):
        source = self.write("u_debug.d", f"{DEBUG}: external/mesa3d/src/util/u_debug.c "
                            "external/mesa3d/src/util/macros.h")
        result = self.run_tool("--depfile", source)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["objects"], [DEBUG])
        self.assertEqual(report["unlisted"], [])
        self.assertIn("cannot establish what survived linking", report["scope"])

    def test_requires_a_compilation_root_and_readable_records(self):
        for args in ([], ["--ninja-deps", "missing"], ["--depfile", self.work]):
            with self.subTest(args=args):
                result = self.run_tool(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertNotIn("Traceback", result.stderr)
        for root in ("relative/aosp", "/work/../aosp"):
            with self.subTest(root=root), self.assertRaisesRegex(ValueError, "absolute AOSP build root"):
                composer.scan(root, [(self.write("input.d", MESA_DEPS), composer.depfile)])

    def test_rejects_ambiguous_or_incomplete_data_without_returning_partial_results(self):
        good = self.write("u_debug.o.d", MESA_DEPS)
        for bad in ("", "# only a comment\n", f"{DRM} x.h", f"{DRM} {DEBUG}: x.h", f"{DRM}:",
                    f"{DRM}: x.h \\\n", f"{DRM}: $(HEADERS)", f"{DRM}: x.h\0",
                    f"{DEBUG}: conflict.h", "out/obj/other/DrmClient.o: x.h", f"{DRM}: ../external/mesa3d/x.h",
                    f"{DRM}: /work/aosp-extra/x.h", f"{DRM}: /work/aosp/../x.h", f"{DRM}: /proc/self/cwd/../x.h",
                    f"{DRM}: external/libdrm/xf86drmMode.h/.", f"/other/{DRM}: x.h"):
            with self.subTest(bad=bad):
                path = self.write("bad.d", bad)
                with self.assertRaisesRegex(ValueError, "bad.d"):
                    composer.scan("/work/aosp", [(good, composer.depfile), (path, composer.depfile)])
        result = self.run_tool("--depfile", good, path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("outside AOSP root", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_rejects_stale_missing_truncated_and_unrelated_ninja_records(self):
        for bad in ("", f"{CLIENT}: deps not found\n", NINJA.replace("VALID", "STALE"),
                    NINJA.replace("#deps 3", "#deps 4"), NINJA.replace("#deps 4", "#deps 3"),
                    NINJA.replace("/libyuv/libyuv/", "/libyuv/libyuv_unittest/"),
                    NINJA.replace("android_vendor_arm64_armv8-a", "linux_glibc_x86_64"),
                    NINJA.replace("    bionic/", "bionic/"), NINJA + "unrecognised trailing data"):
            with self.subTest(bad=bad):
                path = self.write("bad.deps", bad)
                with self.assertRaisesRegex(ValueError, "bad.deps"):
                    composer.scan("/work/aosp", [(path, composer.ninja_deps)])


if __name__ == "__main__":
    unittest.main()
