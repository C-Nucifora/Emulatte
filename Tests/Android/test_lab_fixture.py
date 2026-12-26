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
