"""Check the public certificates in both Android images, without signing or booting."""

import io
from pathlib import Path
import sys
import tempfile
import unittest
import warnings
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

RELEASE = Path(__file__).resolve().parents[2] / "Android/Image/release"
sys.path.insert(0, str(RELEASE))
import ota_certs

SYSTEM = "SYSTEM/etc/security/otacerts.zip"
RECOVERY = "VENDOR_BOOT/RAMDISK/system/etc/security/otacerts.zip"
RAMDISK = "system/etc/security/otacerts.zip"
CERT = "emulatte-keys/releasekey.x509.pem"
EXTRA = "emulatte-keys/shared.x509.pem"


def packed(entries):
    data = io.BytesIO()
    with ZipFile(data, "w", ZIP_DEFLATED) as archive, warnings.catch_warnings():
        warnings.filterwarnings("ignore", "Duplicate name:", UserWarning)
        for name, contents in entries:
            archive.writestr(name, contents)
    return data.getvalue()


class UpdateCertificates(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.folder = self.root / "private folder"
        self.folder.mkdir()
        self.members = [(CERT, b"public"), (EXTRA, b"recovery only")]
        for name, contents in self.members:
            (self.folder / Path(name).name).write_bytes(contents)
        self.expected = {SYSTEM: ["releasekey.x509.pem"], RECOVERY: ["releasekey.x509.pem", "shared.x509.pem"]}
        self.copies = {SYSTEM: packed(self.members[:1]), RECOVERY: packed(self.members)}

    def verify(self, entries):
        with ZipFile(io.BytesIO(packed(entries))) as archive:
            return ota_certs.verify_signed(archive, self.expected, self.folder)

    def test_each_store_uses_its_own_public_certificates(self):
        # There are no private keys here. Unrelated files are not certificate stores.
        entries = [("META/misc_info.txt", "rewritten"), *self.copies.items()]
        self.assertEqual(self.verify(entries), self.copies)

    def test_missing_repeated_or_additional_store(self):
        system, recovery = self.copies.items()
        for entries in ([system], [recovery], [system, recovery, recovery],
                        [system, recovery, ("other/otacerts.zip", system[1])]):
            with self.subTest(paths=[name for name, _ in entries]), self.assertRaisesRegex(ValueError, "otacerts"):
                self.verify(entries)

    def test_reject_wrong_public_bytes_paths_and_members_without_printing_them(self):
        link = ZipInfo(CERT)
        link.external_attr = 0o120777 << 16
        for bad in ([], [(CERT, b"foreign")], [("private/place/releasekey.x509.pem", b"public")],
                    [("releasekey.x509.pem", b"public")], [(link, b"public")],
                    [self.members[0]] * 2, self.members, [self.members[0], ("extra", b"")]):
            with self.subTest(members=[name for name, _ in bad]):
                with self.assertRaisesRegex(ValueError, SYSTEM) as error:
                    self.verify([(SYSTEM, packed(bad)), (RECOVERY, self.copies[RECOVERY])])
                self.assertNotIn("private", str(error.exception))
                self.assertNotIn("foreign", str(error.exception))
        with self.assertRaisesRegex(ValueError, RECOVERY):
            self.verify([(SYSTEM, self.copies[SYSTEM]), (RECOVERY, b"invalid ZIP")])

    def test_readback_requires_the_verified_bytes_in_each_image(self):
        fs = self.root / "fs"
        system = fs / "system" / RAMDISK
        system.parent.mkdir(parents=True)
        system.write_bytes(self.copies[SYSTEM])
        entry = RAMDISK, self.copies[RECOVERY]
        ota_certs.verify_images(self.copies, fs, iter([("init", b"ok"), entry]))
        for contents in ([], [entry, entry], [(RAMDISK, self.copies[SYSTEM])],
                         [("etc/security/otacerts.zip", entry[1])],
                         [entry, ("other/otacerts.zip", entry[1])]):
            with self.subTest(paths=[name for name, _ in contents]), self.assertRaisesRegex(ValueError, "ramdisk"):
                ota_certs.verify_images(self.copies, fs, iter(contents))

    def test_system_store_is_unique_regular_and_unchanged(self):
        for change in ("extra", "changed", "absent", "link"):
            fs = self.root / change
            system = fs / "system" / RAMDISK
            system.parent.mkdir(parents=True)
            if change == "extra":
                system.write_bytes(self.copies[SYSTEM])
                (fs / "otacerts.zip").write_bytes(self.copies[SYSTEM])
            elif change == "changed":
                system.write_bytes(self.copies[RECOVERY])
            elif change == "link":
                real = fs / "real"
                real.write_bytes(self.copies[SYSTEM])
                system.symlink_to(real)
            entry = RAMDISK, self.copies[RECOVERY]
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "system"):
                ota_certs.verify_images(self.copies, fs, iter([entry]))


if __name__ == "__main__":
    unittest.main()
