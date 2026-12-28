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

    def test_search_check_installs_as_an_ordinary_app_without_permissions(self):
        manifest = ElementTree.parse(LAB / "search/src/main/AndroidManifest.xml")
        self.assertFalse([p.tag for p in manifest.getroot() if p.tag.startswith("uses-permission")])
        app = manifest.find("application")
        self.assertEqual(app.get(ANDROID + "allowBackup"), "false")
        self.assertIsNone(app.get(ANDROID + "testOnly"))
        activity, = app.findall("activity")
        self.assertEqual(activity.get(ANDROID + "exported"), "true")
        self.assertEqual(activity.get(ANDROID + "name"), ".AppSearchActivity")
        launcher, = activity.findall("intent-filter")
        self.assertEqual(launcher.find("action").get(ANDROID + "name"), "android.intent.action.MAIN")
        self.assertEqual(launcher.find("category").get(ANDROID + "name"), "android.intent.category.LAUNCHER")

    def test_web_fixture_is_self_contained(self):
        page = (LAB / "src/main/assets/lab.html").read_text()
        self.assertIn("LabOnly729", page)
        self.assertIn("1000", page)
        self.assertNotIn("http:", page)
        self.assertNotIn("https:", page)

    def test_import_date_files(self):
        folder = LAB / "import-dates"
        for name in ("capture.jpg", "no-zone.jpg", "plain.png", "fresh.png"):
            with self.subTest(name=name):
                signature = b"\xff\xd8" if name.endswith(".jpg") else b"\x89PNG\r\n\x1a\n"
                self.assertTrue((folder / name).read_bytes().startswith(signature))
        self.assertEqual((folder / "text.jpg").read_bytes(), b"plain text\n")

    def test_import_date_metadata(self):
        try:
            from PIL import ExifTags, Image
        except ImportError:
            self.skipTest("Reading the import fixtures needs Pillow")
        if not hasattr(ExifTags, "IFD") or not hasattr(ExifTags, "Base"):
            self.skipTest("This Pillow version lacks EXIF tag names")

        taken = {ExifTags.Base.DateTimeOriginal: "2020:01:02 03:04:05"}
        for name, expected in [
            ("capture.jpg", {**taken, ExifTags.Base.OffsetTimeOriginal: "+00:00"}),
            ("no-zone.jpg", taken),
            ("plain.png", {}),
            ("fresh.png", {}),
        ]:
            with self.subTest(name=name), Image.open(LAB / "import-dates" / name) as image:
                image.load()
                self.assertEqual(image.size, (160, 120))
                self.assertEqual(image.format, "JPEG" if expected else "PNG")
                exif = image.getexif()
                self.assertNotIn(ExifTags.IFD.GPSInfo, exif)
                self.assertEqual(exif.get_ifd(ExifTags.IFD.Exif), expected)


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
            self.assertTrue((bundle / "EmulatteSearch.apk").is_file())
            self.assertIn("blob/abc/Tests/Lab/README.md#check-appsearch", (bundle / "README.md").read_text())
            self.assertEqual({p.name for p in bundle.glob("*.apk")},
                             {Path(p).name for p in collect.APKS})
            self.assertIn("abc", (bundle / "README.md").read_text())
            sums = (bundle / "SHA256SUMS").read_text().splitlines()
            self.assertEqual(len(sums), len(collect.APKS) + 2)
            for line in sums:
                digest, name = line.split()
                self.assertEqual(digest, hashlib.sha256((bundle / name).read_bytes()).hexdigest())
