"""Exercise the source-only aapt2 check on small target-files archives."""

import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / "Android/Image/release"), str(HERE)]
import source_target
import source_overlays
import overlay_values
import test_release_source_target as fixture


GENERATED = "PRODUCT/overlay/" + fixture.RRO
NAMED = "SYSTEM_EXT/overlay/" + fixture.OVERLAY
VENDOR = "VENDOR/overlay/phone.apk"
MIRROR = "bool/config_localDisplaysMirrorContent"
USERS = "integer/config_multiuserMaximumUsers"
ANDROID = "http://schemas.android.com/apk/res/android:"


def manifest(package, target, *, named=False, priority=1):
    lines = ["E: manifest", f'A: package="{package}"']
    if named:
        lines.extend(["  E: application", f"    A: {ANDROID}hasCode(0x0101000c)=false"])
    return "\n".join([*lines, "  E: overlay", f'    A: {ANDROID}targetPackage(0x01010021)="{target}"',
                      f'    A: {ANDROID}priority(0x0101001c)={priority} (Raw: "{priority}")',
                      f"    A: {ANDROID}isStatic(0x0101055a)=true"])


def resources(package, values):
    lines = [f"Package name={package} id=7f"]
    for i, (key, rows) in enumerate(values.items()):
        lines += [f"    resource 0x7f0100{i:02x} {key}", *rows]
    return "\n".join(lines)


def apk(dumps):
    content = io.BytesIO()
    with ZipFile(content, "w") as z:
        for member, data in dumps.items():
            z.writestr(member, data)
    return content.getvalue()


class SourceOverlays(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "player.zip"
        self.tools = self.path.parent / "host tools"
        self.files = fixture.player()
        self.dumps = {}
        entries = json.loads((source_target.remix.HERE / "payload.json").read_text())["overlays"]
        targets = {}
        for entry in entries:
            target = entry.get("target", "android")
            named = entry["name"] == "EmulatteFrameworkOverlay"
            path = NAMED if named else GENERATED if target == "android" else "PRODUCT/overlay/" + target + ".apk"
            package = entry["package"] if named else target + ".auto_generated_rro_product__"
            values = overlay_values.expected(source_target.remix.ROOT / entry["resources"])
            targets.setdefault(target, {}).update(values)
            self.dumps[path] = dict(xmltree=manifest(package, target, named=named), resources=resources(package, values))
        for package, values in targets.items():
            path = source_overlays.target_path(overlay_values.TARGETS[package])
            self.dumps[path] = dict(overlayable="", resources=resources(package, values))
        self.dumps[VENDOR] = dict(xmltree=manifest("vendor.phone", "android", priority=2),
                                  resources=resources("vendor.phone", {USERS: ["() 4"]}))

    def report(self, *, tools=True):
        def read(command, *, text):
            self.assertTrue(text)
            self.assertEqual(command[:2], [self.tools / "aapt2", "dump"])
            with ZipFile(command[-1]) as source:
                return source.read(command[2]).decode()

        files = self.files.copy()
        for path, dumps in self.dumps.items():
            if path not in files:
                key = fixture.DEFAULT if "/overlay/" in path else fixture.PLATFORM
                partition = path.split("/")[0].lower()
                files["META/apkcerts.txt"] += (f'name="{Path(path).name}" certificate="{key}.x509.pem" '
                                              f'private_key="{key}.pk8" partition="{partition}"\n')
            files[path] = apk(dumps)
        with ZipFile(self.path, "w") as z:
            for path, data in files.items():
                z.writestr(path, data)
        before = self.path.read_bytes()
        with patch.object(source_target.check_virt, "inspect_apex", return_value={"files": {}}), \
                patch.object(overlay_values, "check_output", side_effect=read), \
                patch.object(source_overlays.subprocess, "check_output", side_effect=read):
            result = source_target.inspect(self.path, tools=self.tools if tools else None)
        self.assertEqual(before, self.path.read_bytes())
        return result

    def blocked(self, pattern):
        result = self.report()
        self.assertRegex("\n".join(result["blockers"]), "compiled overlays: .*" + pattern)
        self.assertNotIn("compiledOverlays", result)

    def test_generated_and_named_overlays(self):
        report = self.report()
        self.assertEqual(report["blockers"], [])
        checked = report["compiledOverlays"]
        providers = checked["providers"]
        self.assertEqual(len(providers), 4)
        self.assertEqual(sum(len(p["resources"]) for p in providers.values()), 8)
        self.assertEqual({p["replacementCertificate"] for p in providers.values()}, {"releasekey"})
        self.assertEqual(providers["android.auto_generated_rro_product__"]["path"], GENERATED)
        self.assertEqual(checked["lowerPriority"], [
            dict(path=VENDOR, target="android", priority=2, resource=USERS)])
        self.assertNotIn("compiledOverlays", self.report(tools=False))

    def test_semantics_not_filenames(self):
        self.dumps[GENERATED]["resources"] = self.dumps[GENERATED]["resources"].replace("() false", "() true")
        self.assertEqual(self.report(tools=False)["blockers"], [])
        self.blocked("mirroring")

    def test_missing_generated_apk(self):
        del self.files[GENERATED], self.dumps[GENERATED]
        self.blocked("missing player overlays")

    def test_repeated_package(self):
        self.dumps["PRODUCT/overlay/other.apk"] = self.dumps[GENERATED]
        self.blocked("duplicate overlay package")

    def test_registration_must_match_the_source_module(self):
        self.files["META/apkcerts.txt"] = self.files["META/apkcerts.txt"].replace(fixture.DEFAULT, fixture.PLATFORM)
        self.blocked("default certificate")

    def test_overlay_targets_keep_the_platform_certificate(self):
        path = "SYSTEM_EXT/priv-app/SystemUI/SystemUI.apk"
        self.files[path] = b"already registered"
        self.files["META/apkcerts.txt"] += (f'name="SystemUI.apk" certificate="{fixture.DEFAULT}.x509.pem" '
                                          f'private_key="{fixture.DEFAULT}.pk8" partition="system_ext"\n')
        self.assertIn(f"{path} lacks the platform certificate registration", self.report()["blockers"])

    def test_missing_tool_is_a_reported_blocker(self):
        self.report(tools=False)
        result = source_target.inspect(self.path, tools=self.tools)
        self.assertRegex("\n".join(result["blockers"]), "virtualisation: .*deapexer")
        self.assertRegex("\n".join(result["blockers"]), "compiled overlays: .*aapt2")
        self.assertNotIn("compiledOverlays", result)

    def test_generated_package_must_not_contain_code(self):
        self.dumps[GENERATED]["classes.dex"] = b"dex"
        self.blocked("unexpected code")

    def test_vendor_can_supply_a_more_specific_value(self):
        self.dumps[VENDOR]["resources"] = resources("vendor.phone", {USERS: ["(land) 4"]})
        self.blocked("review competing")

    def test_higher_priority_overlay(self):
        self.dumps["SYSTEM_EXT/overlay/phone.apk"] = self.dumps.pop(VENDOR)
        self.blocked("review competing")

    def test_target_name_and_explicit_mapping(self):
        for attr in ("targetName", "resourcesMap"):
            with self.subTest(attr=attr):
                with patch.dict(self.dumps[NAMED], xmltree=self.dumps[NAMED]["xmltree"] + f'\n A: {ANDROID}{attr}="x"'):
                    self.blocked("static overlay|explicit resource mapping")

    def test_partition_configuration_requires_review(self):
        for name in ("PRODUCT/overlay/partition_order.xml", "SYSTEM_EXT/overlay/config/config.xml"):
            with self.subTest(path=name), patch.dict(self.files, {name: "<config/>"}):
                self.blocked("overlay precedence")

    def test_inherited_values_coexist_but_the_lab_grant_is_absent(self):
        self.dumps[GENERATED]["resources"] += "\n  resource 0x7f020033 bool/other\n    () true"
        self.assertEqual(self.report()["blockers"], [])
        self.dumps[GENERATED]["resources"] += ('\n  resource 0x7f020034 array/config_companionDevicePackages'
                                               '\n    () (array) size=1\n    ["org.local.emulatte.guest"]')
        self.blocked("lab companion grant")


if __name__ == "__main__":
    unittest.main()
