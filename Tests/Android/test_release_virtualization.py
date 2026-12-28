"""Check the contents of a re-signed virtualisation APEX with tiny local fixtures."""

import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parents[1] / "Android/Image/release")]
import test_release_engine as avb
import virtualization as virt

IMAGE = b"Microdroid image"
CRASH = b"Crash dump image"
LOADER = b"U-Boot loader"


def digest(data):
    return hashlib.sha256(data).hexdigest()


class VirtualizationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        root = Path(directory.name)
        for name in ("original", "release"):
            (root / name).mkdir()
        cls.original = avb.Signer(root / "original")
        cls.release = avb.Signer(root / "release")

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.work = Path(folder.name)
        self.payloads = {virt.KERNEL: IMAGE, virt.CRASH: CRASH, virt.LOADER: LOADER}
        self.module = dict(name="com.android.virt", version=372899999)
        self.pins = {k: (v.decode(), digest(v)) for k, v in self.payloads.items()}

    def kernel(self, key, descriptors=None):
        if descriptors is None:
            descriptors = avb.hash_of("boot", IMAGE) + avb.hash_of("initrd_normal", b"ramdisk")
        return avb.footer(IMAGE, avb.struct(key, descriptors))

    def test_footer_tracks_the_signed_bytes_and_the_correct_key(self):
        original = self.kernel(self.original)
        installed = self.kernel(self.release)
        self.assertNotEqual(original, installed)
        self.assertEqual(virt.microdroid_image(original, None), IMAGE)
        self.assertEqual(virt.microdroid_image(installed, self.release.public), IMAGE)
        with self.assertRaisesRegex(ValueError, "another key"):
            virt.microdroid_image(original, self.release.public)

    def test_missing_ambiguous_or_inconsistent_boot_metadata(self):
        data = self.kernel(self.release)
        boot = avb.hash_of("boot", IMAGE)
        for invalid in (b"", IMAGE, data[:-1], b"!" + data[1:],
                        data[:-52] + avb.be(len(IMAGE) + 1, 8) + data[-44:],
                        data[:-52] + avb.be(len(data), 8) + data[-44:],
                        data[:-36] + avb.be(len(data), 8) + data[-28:],
                        self.kernel(self.release, avb.hash_of("initrd", IMAGE)),
                        self.kernel(self.release, boot + boot)):
            with self.subTest(length=len(invalid)), self.assertRaises(ValueError):
                virt.microdroid_image(invalid, self.release.public)

    def test_duplicate_or_link_in_target_files(self):
        name = "SYSTEM/apex/" + virt.APEX
        for mode in ("missing", "symlink", "duplicate", "empty"):
            archive = self.work / "target.zip"
            with ZipFile(archive, "w") as z:
                if mode == "symlink":
                    link = ZipInfo(name)
                    link.external_attr = 0o120777 << 16
                    z.writestr(link, b"other")
                if mode == "duplicate":
                    z.writestr(name, b"first")
                    with self.assertWarns(UserWarning):
                        z.writestr(name, b"second")
                if mode == "empty":
                    z.writestr(name, b"")
            with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, "com.android.virt"):
                virt.check(archive, self.work)

    def test_no_renamed_linked_or_additional_kernels(self):
        folder = self.work / "etc/fs"
        folder.mkdir(parents=True)
        path = self.work / virt.KERNEL
        path.write_bytes(IMAGE)
        virt.inventory(self.work, {virt.KERNEL})
        other = folder / "microdroid_kernel_alt"
        other.write_bytes(IMAGE)
        with self.assertRaisesRegex(ValueError, "unexpected"):
            virt.inventory(self.work, {virt.KERNEL})
        other.unlink()
        path.unlink()
        path.symlink_to(self.work / "elsewhere")
        with self.assertRaisesRegex(ValueError, "symlink"):
            virt.inventory(self.work, {virt.KERNEL})
        path.unlink()
        folder.rmdir()
        folder.symlink_to(self.work, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "missing"):
            virt.inventory(self.work, {virt.KERNEL})

    def apex(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        with ZipFile(path, "w") as archive:
            archive.writestr("apex_pubkey", self.release.public)

    def extract(self, *command):
        if command[0:2] == ("deapexer", "info"):
            return json.dumps(self.module)
        if command[0] == "deapexer":
            root = command[-1]
            (root / "etc/fs").mkdir(parents=True)
            key = self.original if command[-2].name == "original.apex" else self.release
            (root / virt.KERNEL).write_bytes(self.kernel(key))
            (root / virt.LOADER).write_bytes(self.payloads[virt.LOADER])
            (root / virt.SYSTEM).write_bytes(b"image")
            return
        self.assertEqual(command[0], "fsck.erofs")
        root = Path(command[1].removeprefix("--extract="))
        if root.name == "system":
            self.apex(root / "system/apex" / virt.APEX)
        else:
            (root / virt.CRASH).parent.mkdir(parents=True)
            (root / virt.CRASH).write_bytes(self.payloads[virt.CRASH])

    def test_original_and_release_identify_the_same_payloads_after_signing(self):
        original = self.work / "module.apex"
        self.apex(original)
        archive = self.work / "target.zip"
        with ZipFile(archive, "w") as zipped:
            zipped.write(original, "SYSTEM/apex/" + virt.APEX)
        with patch.object(virt.compare, "out", self.extract), patch.object(virt, "BINARIES", self.pins):
            facts = virt.check(archive, self.work)
        before = facts["original"]["binaries"]
        after = facts["installed"]["binaries"]
        self.assertEqual(set(after), {virt.KERNEL, virt.LOADER, virt.SYSTEM + "!/" + virt.CRASH})
        self.assertNotEqual(before[virt.KERNEL]["fileSha256"], after[virt.KERNEL]["fileSha256"])
        self.assertEqual({v["sha256"] for v in after.values()}, {digest(d) for d in self.payloads.values()})
        self.assertEqual(after[virt.KERNEL]["bytes"], len(IMAGE))
        self.assertEqual(facts, json.loads(json.dumps(facts)))

    def test_both_copies_must_match_upstream_even_if_they_agree(self):
        for name in self.pins:
            path = self.work / "binary"
            path.write_bytes(self.kernel(self.release) if name == virt.KERNEL else self.payloads[name])
            for pin in [(self.pins[name][0], digest(b"wrong")), ("wrong", self.pins[name][1])]:
                with self.subTest(name=name, pin=pin), patch.dict(virt.BINARIES, {name: pin}):
                    with self.assertRaisesRegex(ValueError, "Android CI"):
                        virt.binary(name, path, self.release.public)

    def test_rejects_another_module_or_version_before_extracting(self):
        apex = self.work / "module.apex"
        self.apex(apex)
        for replacement in ({"version": 1}, {"name": "other"}):
            with patch.dict(self.module, replacement), patch.object(virt.compare, "out", self.extract):
                with self.assertRaisesRegex(ValueError, "unexpected virtualisation module"):
                    virt.inspect(apex, self.work / "unexpected", stock=False)
                self.assertFalse((self.work / "unexpected").exists())


if __name__ == "__main__":
    unittest.main()
