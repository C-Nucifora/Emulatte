"""Exercise both AVF layouts without platform tools, Android images or a running VM."""

import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / "Android/Image/release"), str(HERE)]
import check_virt as avf
import source_target
import test_release_source_target as fixture

REGISTER = ('name="com.android.virt.apex" public_key="p" private_key="k" '
            'container_certificate="c" container_private_key="q" partition="system"')
PRODUCT = "ro.appsearch.feature.enable_isolated_storage=true\nro.enable.nonprotected_appsearch_vm=true\n"
TRACING = "traced.relay_producer_port=vsock://-1:2010\n"
COMPILE = "ro.config.isolated_compilation_enabled=true\n"


def target(full):
    files = {avf.MODULE: b"module", avf.SEARCH: b"search", "META/apexkeys.txt": REGISTER,
             "PRODUCT/etc/build.prop": PRODUCT, avf.EXT_PROPS: "# cp4a\n"}
    if full:
        files["META/apexkeys.txt"] += ' sign_tool="sign_virt_apex"'
        files["PRODUCT/etc/build.prop"] += TRACING
        files[avf.EXT_PROPS] += COMPILE
        files[avf.FEATURE_XML] = f'<permissions><feature name="{avf.FEATURE}"/></permissions>'
        files[avf.COMPOS] = b"compos"
    return files


class CheckVariant(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.tools = self.root / "host/bin"
        self.archive = self.root / "target_files.zip"
        self.module = self.root / "com.android.virt.apex"
        self.module.write_bytes(b"module")
        self.info = {"name": "com.android.virt", "version": 372899999}
        self.files = {"apex_manifest.pb", "lib64/MicrodroidExitNativeLib.so", "lib64/libavf.so",
                      "lib64/libvirtualizationservice_jni.so", "lib64/libvirtualmachine_jni.so",
                      "app/android.system.virtualmachine.res/android.system.virtualmachine.res.apk",
                      "etc/classpaths/bootclasspath.pb", "etc/classpaths/systemserverclasspath.pb",
                      "javalib/framework-virtualization.jar", "javalib/service-virtualization.jar"}
        self.extracts = []
        tools = patch.object(avf.compare, "out", self.extract)
        tools.start()
        self.addCleanup(tools.stop)

    def extract(self, command, *args):
        self.assertEqual(command, self.tools / "deapexer")
        if args[0] == "info":
            self.assertEqual(args[1].read_bytes(), b"module")
            return json.dumps(self.info)
        self.assertEqual(args[:-2], ("--debugfs_path", self.tools / "debugfs_static",
                                    "--fsckerofs_path", self.tools / "fsck.erofs", "extract"))
        root = args[-1]
        self.extracts.append(root)
        for name in self.files:
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"payload")

    def write(self, files):
        with ZipFile(self.archive, "w") as z:
            for name, data in files.items():
                z.writestr(name, data)

    def test_same_module_version_different_installed_files(self):
        for full in (False, True):
            expected = "full" if full else "reduced"
            self.write(target(full))
            if full:
                self.files.update(avf.FULL)
            report = avf.check(self.archive, self.tools, expected)
            self.assertEqual(report["targetFiles"]["compOS"], full)
            self.assertEqual(report["targetFiles"]["featureFile"], full)
            self.assertEqual(report["targetFiles"]["appSearchProperties"],
                             avf.compare.parse_props(PRODUCT))
            self.assertEqual(report["version"], 372899999)
            self.assertEqual(report["apexBytes"], 6)
            self.assertEqual(set(report["files"]), self.files)
            self.assertEqual(report, json.loads(json.dumps(report)))
            installed = avf.check(self.module, self.tools, expected)
            self.assertIsNone(installed["targetFiles"])
            self.assertEqual(installed["files"], report["files"])
            with self.assertRaises(ValueError):
                avf.check(self.module, self.tools, "reduced" if full else "full")
        self.assertFalse(any(p.exists() for p in self.extracts))

    def test_source_inspector_requires_payload_to_match_the_selected_build(self):
        for full in (True, False):
            expected = "full" if full else "reduced"
            self.write(fixture.player(full=full))
            for payload_full in (True, False):
                self.files = avf.COMMON | (avf.FULL if payload_full else avf.SUPPORT)
                with self.subTest(expected=expected, payload_full=payload_full), \
                        patch.object(source_target.source_overlays, "inspect", return_value={}):
                    report = source_target.inspect(self.archive, tools=self.tools, expect_avf=expected)
                    if payload_full == full:
                        self.assertEqual(report["blockers"], [])
                        self.assertEqual(set(report["virtualisation"]["files"]), self.files)
                    else:
                        self.assertNotIn("virtualisation", report)
                        self.assertIn("virtualisation", " ".join(report["blockers"]))
        self.assertFalse(any(p.exists() for p in self.extracts))

    def test_build_id_is_variable_but_two_resource_apks_are_ambiguous(self):
        name = "app/android.system.virtualmachine.res/android.system.virtualmachine.res.apk"
        self.files.remove(name)
        self.files.add(name.replace(".res/", ".res@CP4A.261205.010/"))
        self.assertIn(name, avf.check(self.module, self.tools, "reduced")["files"])
        self.files.add(name.replace(".res/", ".res@OTHER/"))
        with self.assertRaisesRegex(ValueError, "duplicate"):
            avf.check(self.module, self.tools, "reduced")

    def test_each_common_file_is_required_in_both_builds(self):
        for name in avf.COMMON:
            self.files.remove(name)
            for expected in ("full", "reduced"):
                with self.subTest(name=name, expected=expected), self.assertRaisesRegex(ValueError, name):
                    avf.check(self.module, self.tools, expected)
            self.files.add(name)

    def test_a_single_leftover_vm_file_blocks_a_reduced_result(self):
        for name in avf.FULL | {"etc/fs/other.img", "etc/microdroid_kernel_16k", "bin/vm", "etc/vmnic.rc",
                                "lib64/unexpected.so"}:
            self.files.add(name)
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "unexpected payloads"):
                avf.check(self.module, self.tools, "reduced")
            self.files.remove(name)

    def test_symlink_and_empty_framework_files_are_not_evidence(self):
        lib = self.root / "lib64/libavf.so"
        lib.parent.mkdir()
        lib.touch()
        with self.assertRaisesRegex(ValueError, "regular file"):
            avf.payload(self.root, False)
        lib.unlink()
        lib.symlink_to(self.module)
        with self.assertRaisesRegex(ValueError, "regular file"):
            avf.payload(self.root, False)

    def test_inconsistent_product_settings_fail_before_extraction(self):
        full, reduced = target(True), target(False)
        for name in (avf.COMPOS, avf.FEATURE_XML, "META/apexkeys.txt", "PRODUCT/etc/build.prop", avf.EXT_PROPS):
            for expected, wanted, other in (("full", full, reduced), ("reduced", reduced, full)):
                files = wanted.copy()
                if name in other:
                    files[name] = other[name]
                else:
                    del files[name]
                self.write(files)
                with self.subTest(name=name, expected=expected), self.assertRaises(ValueError):
                    avf.check(self.archive, self.tools, expected)
        self.assertFalse(self.extracts)

    def test_wrong_feature_and_module_identity_fail(self):
        self.write({**target(True), avf.FEATURE_XML: "<permissions/>"})
        with self.assertRaisesRegex(ValueError, avf.FEATURE):
            avf.check(self.archive, self.tools, "full")
        for change in ({"name": "com.android.other"}, {"version": 1}):
            with patch.dict(self.info, change), self.assertRaisesRegex(ValueError, "com.android.virt"):
                avf.check(self.module, self.tools, "reduced")
        self.assertFalse(self.extracts)

    def test_ambiguous_missing_and_linked_inputs_fail(self):
        for name in (avf.MODULE, avf.SEARCH):
            files = target(False)
            del files[name]
            self.write(files)
            with self.assertRaisesRegex(ValueError, name):
                avf.check(self.archive, self.tools, "reduced")
            link = ZipInfo(name)
            link.external_attr = 0o120777 << 16
            self.write({**files, link: "other"})
            with self.assertRaisesRegex(ValueError, "non-regular"):
                avf.check(self.archive, self.tools, "reduced")
        for extra in ("PRODUCT/apex/com.android.virt.apex", "SYSTEM/apex/com.android.virt.capex",
                      "PRODUCT/apex/com.android.compos.capex"):
            self.write({**target(False), extra: "other"})
            with self.assertRaisesRegex(ValueError, "expected"):
                avf.check(self.archive, self.tools, "reduced")
        self.write(target(False))
        with ZipFile(self.archive, "a") as z, self.assertWarns(UserWarning):
            z.writestr(avf.MODULE, "duplicate")
        with self.assertRaisesRegex(ValueError, "duplicate"):
            avf.check(self.archive, self.tools, "reduced")
        self.assertFalse(self.extracts)

    def test_a_failed_extractor_leaves_no_result_or_temporary_files(self):
        def fail(*args):
            if args[1] == "info":
                return json.dumps(self.info)
            self.extracts.append(args[-1])
            args[-1].mkdir()
            raise subprocess.CalledProcessError(1, args)

        output = io.StringIO()
        with patch.object(avf.compare, "out", fail), contextlib.redirect_stderr(io.StringIO()), \
                contextlib.redirect_stdout(output):
            self.assertEqual(avf.main([str(self.module), "--expect", "full", "--tools", str(self.tools)]), 1)
        self.assertFalse(output.getvalue())
        self.assertEqual(len(self.extracts), 1)
        self.assertFalse(self.extracts[0].exists())


if __name__ == "__main__":
    unittest.main()
