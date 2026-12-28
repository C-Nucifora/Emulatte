"""Exercise signed and installed fs-verity pairs with a deterministic stand-in for Android's generator."""

import hashlib
from io import BytesIO
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch
import warnings
from zipfile import ZipFile, ZipInfo

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import fsverity

APK = "SYSTEM/framework/framework-res.apk"
META = APK + ".fsv_meta"


def metadata(data):
    return b"test tree " + hashlib.sha256(data).digest()


class Generator:
    def generate(self, source, output):
        Path(output).write_bytes(metadata(Path(source).read_bytes()))


class FrameworkMetadata(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.tree = self.root / "tree"
        self.installed = self.root / "fs"
        self.platform = self.root / "platform"
        self.original = b"framework"
        self.signed = self.original + b" signed"
        for path, data in ((APK, self.original), ("SYSTEM/framework/boot.vdex", b"boot"),
                           ("SYSTEM_EXT/etc/classpaths/systemserverclasspath.pb", b"classes")):
            source = self.tree / path
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_bytes(data)
            (self.tree / (path + ".fsv_meta")).write_bytes(metadata(data))
        (self.tree / "SYSTEM/framework/arm64").mkdir()
        for suffix in ("", ".fsv_meta"):
            (self.tree / ("SYSTEM/framework/arm64/boot.vdex" + suffix)).symlink_to("../boot.vdex" + suffix)
        self.link = Path("system/system/framework/arm64/boot.vdex.fsv_meta")
        self.apk = self.installed / "system/system/framework/framework-res.apk"
        self.companion = self.apk.with_suffix(".apk.fsv_meta")

    def prepare(self):
        def sign(apk, output, platform):
            self.assertEqual((apk, platform), (self.tree / APK, self.platform))
            self.assertFalse(output.is_relative_to(self.tree))
            output.write_bytes(self.signed)
            self.temporary_copy = output

        with patch.object(fsverity, "sign_copy", side_effect=sign), patch.object(fsverity, "generator", Generator):
            expected = fsverity.prepare(self.tree, self.platform)
        self.assertFalse(self.temporary_copy.exists())
        self.assertEqual((self.tree / APK).read_bytes(), self.original)
        self.assertEqual((self.tree / META).read_bytes(), metadata(self.signed))
        shutil.copytree(self.tree / "SYSTEM", self.installed / "system/system", symlinks=True)
        shutil.copytree(self.tree / "SYSTEM_EXT", self.installed / "system_ext", symlinks=True)
        self.apk.write_bytes(self.signed)
        return expected

    def verify(self, expected):
        with patch.object(fsverity, "generator", Generator):
            fsverity.verify_images(self.installed, expected)

    def archive(self, expected, entries):
        data = BytesIO()
        with ZipFile(data, "w") as z, warnings.catch_warnings():
            warnings.filterwarnings("ignore", "Duplicate name:", UserWarning)
            for path, content in entries:
                z.writestr(path, content)
        with ZipFile(data) as z:
            fsverity.verify_signed(z, expected)

    def test_original_apk_stays_in_the_signing_plan_and_every_installed_pair_matches(self):
        expected = self.prepare()
        self.archive(expected, [(APK, self.signed), (META, metadata(self.signed))])
        self.verify(expected)
        self.assertEqual((self.installed / self.link).readlink(), Path("../boot.vdex.fsv_meta"))
        self.assertEqual(len(expected.paths), 4)

    def test_bad_original_metadata_stops_before_signing(self):
        (self.tree / META).write_bytes(b"different")
        with patch.object(fsverity, "generator", Generator), patch.object(fsverity, "sign_copy") as sign:
            with self.assertRaisesRegex(ValueError, "original fs-verity"):
                fsverity.prepare(self.tree, self.platform)
            sign.assert_not_called()
        self.assertEqual((self.tree / META).read_bytes(), b"different")

    def test_missing_tool_has_an_actionable_error(self):
        with patch.object(shutil, "which", return_value=None), self.assertRaisesRegex(ValueError, "fsverity-utils"):
            fsverity.generator()

    def test_missing_framework_metadata_cannot_silently_drop_coverage(self):
        (self.tree / META).unlink()
        with self.assertRaisesRegex(ValueError, "framework-res"):
            fsverity.prepare(self.tree, self.platform)

    def test_do_not_write_through_a_link_in_place_of_a_partition(self):
        system = self.tree / "SYSTEM"
        folder = self.root / "elsewhere"
        system.rename(folder)
        system.symlink_to(folder, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "framework-res"):
            fsverity.prepare(self.tree, self.platform)
        self.assertEqual((folder / "framework/framework-res.apk.fsv_meta").read_bytes(), metadata(self.original))

    def test_signed_archive_must_have_one_matching_regular_apk_and_metadata_file(self):
        expected = self.prepare()
        apk, meta = (APK, self.signed), (META, metadata(self.signed))
        link = ZipInfo(META)
        link.external_attr = 0o120777 << 16
        for entries in ([meta], [apk], [apk, apk, meta], [apk, meta, meta],
                        [apk, (link, meta[1])], [(APK, self.original), meta],
                        [apk, (META, metadata(self.original))]):
            with self.subTest(paths=[str(i[0]) for i in entries]), self.assertRaisesRegex(ValueError, "framework-res"):
                self.archive(expected, entries)

    def test_installed_framework_cannot_change_even_with_matching_metadata(self):
        expected = self.prepare()
        self.apk.write_bytes(self.original)
        self.companion.write_bytes(metadata(self.original))
        with self.assertRaisesRegex(ValueError, "installed .*framework-res"):
            self.verify(expected)

    def test_detect_stale_metadata_for_framework_and_other_files(self):
        expected = self.prepare()
        self.companion.write_bytes(metadata(self.original))
        with self.assertRaisesRegex(ValueError, "stale .*framework-res"):
            self.verify(expected)
        self.companion.write_bytes(metadata(self.signed))
        (self.installed / "system_ext/etc/classpaths/systemserverclasspath.pb").write_bytes(b"new")
        with self.assertRaisesRegex(ValueError, "stale .*systemserverclasspath"):
            self.verify(expected)

    def test_pairs_cannot_disappear_or_move(self):
        expected = self.prepare()
        file = self.installed / "system_ext/etc/classpaths/systemserverclasspath.pb"
        meta = file.with_suffix(".pb.fsv_meta")
        file.unlink()
        with self.assertRaisesRegex(ValueError, "missing .*systemserverclasspath"):
            self.verify(expected)
        meta.unlink()
        with self.assertRaisesRegex(ValueError, "inventory changed"):
            self.verify(expected)
        file.with_name("other").write_bytes(b"other")
        file.with_name("other.fsv_meta").write_bytes(metadata(b"other"))
        with self.assertRaisesRegex(ValueError, "inventory changed"):
            self.verify(expected)

    def test_only_matching_relative_links_to_regular_pairs_are_valid(self):
        expected = self.prepare()
        link = self.installed / self.link
        source = link.with_suffix("")
        for dest, target in (("../absent", "../absent"), ("../boot.vdex", "../elsewhere"),
                             ("/boot", "/boot"), ("boot.vdex", "boot.vdex"),
                             ("../framework-res.apk", "../framework-res.apk")):
            with self.subTest(dest=dest, target=target):
                link.unlink()
                source.unlink()
                link.symlink_to(dest + ".fsv_meta")
                source.symlink_to(target)
                with self.assertRaisesRegex(ValueError, "fs-verity"):
                    self.verify(expected)
        source.unlink()
        source.write_bytes(b"regular")
        with self.assertRaisesRegex(ValueError, "matching fs-verity links"):
            self.verify(expected)


if __name__ == "__main__":
    unittest.main()
