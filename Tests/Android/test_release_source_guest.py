"""Compare a small cp4a product directory and target-files ZIP without Android tools."""

import hashlib
from io import BytesIO
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

TOOL = Path(__file__).resolve().parents[2] / "Android/Image/release/source_guest.py"
GUEST = "SYSTEM_EXT/priv-app/EmulatteGuestService/EmulatteGuestService.apk"
READER = "SYSTEM_EXT/priv-app/EmulatteLogReader/EmulatteLogReader.apk"
LIB = "SYSTEM_EXT/lib64/libplayerguest_jni.so"
LINK = "SYSTEM_EXT/priv-app/EmulatteGuestService/lib/arm64/libplayerguest_jni.so"


def apk(dex, signature=b"test"):
    output = BytesIO()
    with ZipFile(output, "w") as package:
        package.writestr(ZipInfo("classes.dex"), dex)
        package.writestr(ZipInfo("META-INF/CERT.SF"), signature)
    return output.getvalue()


def symlink(name):
    entry = ZipInfo(name)
    entry.external_attr = 0o120777 << 16
    return entry


class SourceGuest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.product = self.root / "custom out/target/product/player_arm64"
        self.archive = self.root / "aosp_player_cf_arm64-target_files-10001.zip"
        self.files = {GUEST: apk(b"guest"), READER: apk(b"reader"), LIB: b"library"}
        for name, data in self.files.items():
            path = self.path(name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        self.path(LINK).parent.mkdir(parents=True)
        self.path(LINK).symlink_to("/system_ext/lib64/libplayerguest_jni.so")
        self.files[symlink(LINK)] = b"/system_ext/lib64/libplayerguest_jni.so"
        self.files["SYSTEM/build.prop"] = b"ro.build.version.incremental=10001\n"
        (self.product / "system").mkdir()
        (self.product / "system/build.prop").write_bytes(self.files["SYSTEM/build.prop"])

    def path(self, name):
        return self.product / "system_ext" / name.removeprefix("SYSTEM_EXT/")

    def write(self):
        with ZipFile(self.archive, "w", ZIP_DEFLATED) as archive:
            for name, data in self.files.items():
                archive.writestr(name, data)

    def cli(self, code):
        result = subprocess.run([sys.executable, "-B", TOOL, self.archive, "--product-out", self.product],
                                cwd=self.root, text=True, capture_output=True)
        self.assertEqual(result.returncode, code, result.stderr + result.stdout)
        self.assertEqual(result.stderr, "")
        return json.loads(result.stdout)

    def test_exact_installed_bytes_before_signing(self):
        self.write()
        before = self.archive.read_bytes()
        report = self.cli(0)
        self.assertEqual(report["blockers"], [])
        self.assertEqual(set(report["files"]), {GUEST, READER, LIB})
        for name, pair in report["files"].items():
            digest = hashlib.sha256(self.files[name]).hexdigest()
            self.assertEqual(pair, dict(productSha256=digest, targetFilesSha256=digest))
            self.assertEqual(self.path(name).read_bytes(), self.files[name])
        self.assertEqual(self.archive.read_bytes(), before)
        self.assertEqual(set(self.root.iterdir()), {self.archive, self.root / "custom out"})

    def test_reused_build_number_and_unchanged_sizes_do_not_hide_stale_files(self):
        prefix = b"x" * (1024 * 1024)
        self.files[LIB] = prefix + b"library"
        self.write()
        self.path(GUEST).write_bytes(apk(b"newer"))
        self.path(READER).write_bytes(apk(b"reader", signature=b"diff"))
        self.path(LIB).write_bytes(prefix + b"changed")
        report = self.cli(1)
        self.assertEqual(len(report["blockers"]), 3)
        for name in (GUEST, READER, LIB):
            self.assertIn(name, "\n".join(report["blockers"]))
            pair = report["files"][name]
            self.assertNotEqual(pair["productSha256"], pair["targetFilesSha256"])

    def test_wrong_paths_and_app_local_jni_link_cannot_replace_installed_files(self):
        self.files[GUEST.replace("Service/", "Service@CP4A.261205.010/")] = self.files.pop(GUEST)
        self.files["SYSTEM_EXT/lib/libplayerguest_jni.so"] = self.files.pop(LIB)
        self.write()
        errors = "\n".join(self.cli(1)["blockers"])
        self.assertIn(GUEST, errors)
        self.assertIn(LIB, errors)

    def test_truncated_output(self):
        self.write()
        self.path(LIB).write_bytes(b"lib")
        self.assertIn("size differs", self.cli(1)["blockers"][0])

    def test_duplicate_empty_and_symlink_entries(self):
        self.files[ZipInfo(GUEST)] = self.files[GUEST]
        self.files[READER] = b""
        self.files[symlink(LIB)] = self.files.pop(LIB)
        with self.assertWarnsRegex(UserWarning, "Duplicate name"):
            self.write()
        report = self.cli(1)
        self.assertEqual(report["files"], {})
        self.assertIn("found 2", "\n".join(report["blockers"]))
        for name in (GUEST, READER, LIB):
            self.assertIn(name, "\n".join(report["blockers"]))

    def test_product_files_must_be_present_regular_and_nonempty(self):
        self.write()
        self.path(GUEST).unlink()
        self.path(READER).write_bytes(b"")
        library = self.path(LIB)
        library.rename(self.root / "other")
        library.symlink_to(self.root / "other")
        self.assertEqual(len(self.cli(1)["blockers"]), 3)

    def test_product_directory_link_cannot_supply_a_matching_file(self):
        self.write()
        directory = self.path(LIB).parent
        directory.rename(self.root / "other")
        directory.symlink_to(self.root / "other")
        self.assertIn(LIB, self.cli(1)["blockers"][0])

    def test_crc_checked_for_guest_binaries_without_reading_images(self):
        # ZipInfo keeps these entries uncompressed so we can corrupt their bytes in place.
        self.files[ZipInfo("IMAGES/system_ext.img")] = b"image bytes"
        self.files[ZipInfo(LIB)] = self.files.pop(LIB)
        self.write()
        data = self.archive.read_bytes().replace(b"image bytes", b"wrong bytes")
        self.archive.write_bytes(data)
        self.cli(0)
        self.archive.write_bytes(data.replace(b"library", b"corrupt"))
        self.assertIn(LIB, self.cli(1)["blockers"][0])

    def test_corrupt_archive_is_a_blocker(self):
        self.archive.write_bytes(b"truncated")
        self.assertTrue(self.cli(1)["blockers"])


if __name__ == "__main__":
    unittest.main()
