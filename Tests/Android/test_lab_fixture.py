"""Check the lab APK boundary and its reproducible fixture inputs without an Android SDK."""

from pathlib import Path
import unittest
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[2]
LAB = ROOT / "Tests/Lab"
ANDROID = "{http://schemas.android.com/apk/res/android}"
TOOLS = "{http://schemas.android.com/tools}"


class LabFixture(unittest.TestCase):
    def test_only_ordinary_notification_permission(self):
        manifest = ElementTree.parse(LAB / "src/main/AndroidManifest.xml")
        self.assertEqual([p.get(ANDROID + "name") for p in manifest.findall("uses-permission")
                          if p.get(TOOLS + "node") != "remove"],
                         ["android.permission.POST_NOTIFICATIONS"])
        self.assertEqual(manifest.find("application").get(ANDROID + "testOnly"), "true")
        self.assertNotIn("Tests/Lab", (ROOT / "Android/Image/remix/payload.json").read_text())

    def test_web_fixture_is_self_contained(self):
        page = (LAB / "src/main/assets/lab.html").read_text()
        self.assertIn("LabOnly729", page)
        self.assertIn("1000", page)
        self.assertNotIn("http:", page)
        self.assertNotIn("https:", page)


class LabBundle(unittest.TestCase):
    def test_collects_only_apks_from_this_revision(self):
        import hashlib
        import importlib.util
        import tempfile

        spec = importlib.util.spec_from_file_location("lab_collect", LAB / "collect.py")
        collect = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(collect)
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            (folder / "gate").mkdir()
            (folder / "gate/source-commit.txt").write_text("abc\n")
            (folder / "ignored.apk").write_bytes(b"other")
            for apk in collect.APKS:
                (folder / apk).write_bytes(apk.encode())
            with self.assertRaisesRegex(ValueError, "another revision"):
                collect.collect(folder, "def")
            bundle = collect.collect(folder, "abc")
            self.assertEqual({p.name for p in bundle.glob("*.apk")},
                             {Path(p).name for p in collect.APKS})
            self.assertIn("abc", (bundle / "README.md").read_text())
            sums = (bundle / "SHA256SUMS").read_text().splitlines()
            self.assertEqual(len(sums), len(collect.APKS) + 2)
            for line in sums:
                digest, name = line.split()
                self.assertEqual(digest, hashlib.sha256((bundle / name).read_bytes()).hexdigest())
