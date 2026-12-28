"""Check the resource values aapt2 reads back from the player's overlay APKs."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
REMIX = ROOT / "Android/Image/remix"
sys.path.insert(0, str(REMIX))
import overlay_values


def entries():
    by_name = {}
    for entry in json.loads((REMIX / "payload.json").read_text())["overlays"]:
        entry["resources"] = ROOT / entry["resources"]
        by_name[entry["name"]] = entry
    return by_name


# The sections and typed values below follow the pinned Android 17 aapt2 output.
MANIFEST = """N: android=http://schemas.android.com/apk/res/android (line=1)
  E: manifest (line=1)
    A: package="org.local.emulatte.overlay.framework" (Raw: "org.local.emulatte.overlay.framework")
      E: application (line=2)
        A: http://schemas.android.com/apk/res/android:hasCode(0x0101000c)=false
      E: overlay (line=3)
        A: http://schemas.android.com/apk/res/android:priority(0x0101001c)=1
        A: http://schemas.android.com/apk/res/android:targetPackage(0x01010021)="android" (Raw: "android")
        A: http://schemas.android.com/apk/res/android:isStatic(0x0101055a)=true
"""
TABLE = """Binary APK
Package name=org.local.emulatte.overlay.framework id=7f
  type array id=01 entryCount=1
    resource 0x7f010000 array/config_defaultFirstUserRestrictions
      () (array) size=1
        ["no_bluetooth"]
  type bool id=02 entryCount=2
    resource 0x7f020000 bool/config_disableLockscreenByDefault
      () true
    resource 0x7f020001 bool/config_enableMultiUserUI
      () false
  type integer id=03 entryCount=1
    resource 0x7f030000 integer/config_multiuserMaximumUsers
      () 1
"""


class OverlayValues(unittest.TestCase):
    def verify(self, xml=MANIFEST, table=TABLE):
        entry = entries()["EmulatteFrameworkOverlay"]
        with patch.object(overlay_values, "check_output", side_effect=[xml, table]) as read:
            values = overlay_values.verify(Path("framework.apk"), entry)
        self.assertEqual([item.args[0][2] for item in read.call_args_list], ["xmltree", "resources"])
        return values

    def test_restriction_and_defaults(self):
        values = self.verify()
        self.assertEqual(len(values), 4)
        self.assertEqual(values["array/config_defaultFirstUserRestrictions"], ['() (array) size=1', '["no_bluetooth"]'])

    def test_only_the_expected_static_overlay(self):
        for old, new in (("overlay.framework", "other"), ('"android"', '"wrong"'),
                         ("=false", "=true"), ("=true", "=false"), (")=1", ")=999"),
                         ("E: overlay", "E: other"), ("E: overlay", "E: overlay\n      E: overlay")):
            with self.subTest(new=new), self.assertRaises(ValueError):
                self.verify(xml=MANIFEST.replace(old, new))
        with self.assertRaises(ValueError):
            self.verify(xml=MANIFEST + '        A: http://schemas.android.com/apk/res/android:targetName="other"\n')

    def test_rejects_wrong_type_missing_extra_and_qualified_values(self):
        for old, new in (("no_bluetooth", "no_camera"), ("size=1", "size=0"),
                         ("() true", "(night) true"), ("() true", "() true\n      (land) false"),
                         ("() false", "() true"), ("() 1", "() 4"), ("integer/", "string/"),
                         ("() 1", ""), ("framework id=", "other id="),
                         ("() 1", "() 1\n    resource 0x7f030001 integer/extra\n      () 3"),
                         ("() 1", "() 1\n    resource 0x7f030001 integer/config_multiuserMaximumUsers\n      () 1")):
            with self.subTest(new=new), self.assertRaises(ValueError):
                self.verify(table=TABLE.replace(old, new))

    def test_resource_lists_include_the_tile_order_and_bluetooth_setting(self):
        values = {k: overlay_values.expected(e["resources"]) for k, e in entries().items()}
        self.assertEqual(sum(map(len, values.values())), 8)
        self.assertEqual(values["EmulatteSettingsDefaults"], {"bool/def_bluetooth_on": ["() false"]})
        self.assertEqual(values["EmulatteDisplays"], {"bool/config_localDisplaysMirrorContent": ["() false"]})
        quick = values["EmulatteQuickSettings"]
        for key, count in (("quick_settings_tiles_default_split", 12), ("quick_settings_tiles_stock", 36)):
            tiles = json.loads(quick["string/" + key][0].removeprefix("() ")).split(",")
            self.assertEqual(len(tiles), count)
            self.assertNotIn("bt", tiles)
            self.assertEqual(tiles[:2], ["wifi", "cell"] if count == 12 else ["internet", "wifi"])

    def test_ambiguous_source_values(self):
        with tempfile.TemporaryDirectory() as tmp:
            values = Path(tmp, "values")
            values.mkdir()
            with self.assertRaisesRegex(ValueError, "no default resources"):
                overlay_values.expected(Path(tmp))
            for name in ("first", "second"):
                (values / f"{name}.xml").write_text('<resources><bool name="test">false</bool></resources>')
            with self.assertRaisesRegex(ValueError, "duplicate bool/test"):
                overlay_values.expected(Path(tmp))

    def test_multiple_framework_tables_still_need_unique_values(self):
        table = TABLE.replace("org.local.emulatte.overlay.framework id=7f", "android id=01")
        key = "bool/config_enableMultiUserUI"
        extra = "Package name=android id=01\n  type string id=03 entryCount=0\n"
        self.assertEqual(overlay_values.resources(table + extra, "android", select={key}), {key: ["() false"]})
        for second in (table, extra.replace("id=01", "id=02"), extra.replace("android", "other")):
            with self.subTest(extra=second), self.assertRaises(ValueError):
                overlay_values.resources(table + second, "android", select={key})

    def test_target_lacks_resource_or_needs_a_named_overlay(self):
        table = TABLE.replace("org.local.emulatte.overlay.framework id=7f", "android id=01")
        key = "bool/config_enableMultiUserUI"
        path = Path("framework-res.apk")
        with patch.object(overlay_values, "check_output", side_effect=["", table]):
            self.assertEqual(overlay_values.check_target(path, "android", {key}), {key: ["() false"]})
        with patch.object(overlay_values, "check_output", side_effect=["", table]):
            with self.assertRaisesRegex(ValueError, "integer/missing"):
                overlay_values.check_target(path, "android", {key, "integer/missing"})
        with patch.object(overlay_values, "check_output", return_value="overlayable group"):
            with self.assertRaisesRegex(ValueError, "overlayable groups"):
                overlay_values.check_target(path, "android", {key})

    def test_image_checks_all_four_apks_and_all_three_targets(self):
        def read(apk, entry):
            self.assertEqual(apk, Path("fs/system_ext/overlay", entry["name"] + ".apk"))
            return overlay_values.expected(entry["resources"])

        with patch.object(overlay_values, "verify", side_effect=read) as verify, \
                patch.object(overlay_values, "check_target") as check:
            overlay_values.verify_image(Path("fs"), entries().values())
        self.assertEqual(verify.call_count, 4)
        self.assertEqual({c.args[1]: len(c.args[2]) for c in check.call_args_list},
                         {"android": 5, "com.android.providers.settings": 1, "com.android.systemui": 2})

    def test_reordered_tiles_fail_even_when_every_tile_is_present(self):
        entry = entries()["EmulatteQuickSettings"]
        xml = MANIFEST.replace("org.local.emulatte.overlay.framework", entry["package"])
        xml = xml.replace('"android"', '"com.android.systemui"').replace(")=1", ")=999")
        table = f"Package name={entry['package']} id=7f\n"
        for index, (key, lines) in enumerate(overlay_values.expected(entry["resources"]).items()):
            table += f"    resource 0x7f01000{index} {key}\n      {lines[0]}\n"
        with patch.object(overlay_values, "check_output", side_effect=[xml, table]):
            overlay_values.verify(Path("tiles.apk"), entry)
        with patch.object(overlay_values, "check_output", side_effect=[xml, table.replace("wifi,cell", "cell,wifi")]):
            with self.assertRaisesRegex(ValueError, "tiles_default_split"):
                overlay_values.verify(Path("tiles.apk"), entry)


if __name__ == "__main__":
    unittest.main()
