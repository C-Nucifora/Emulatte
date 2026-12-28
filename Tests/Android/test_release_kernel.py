"""Check kernel provenance with a tiny target-files archive and unpacked modules."""

import gzip
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import kernel

CONFIG = b"CONFIG_MODULES=y\n"
IMAGE = b"prefixIKCFG_ST" + gzip.compress(CONFIG) + b"IKCFG_EDsuffix"
VENDOR = "VENDOR_DLKM/lib/modules/vendor.ko"
SYSTEM = "SYSTEM_DLKM/lib/modules/early.ko"
BOOT = "VENDOR_BOOT/RAMDISK/lib/modules/early.ko"


def entry(name, data, mode=0o100644):
    fields = [0, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0]
    header = b"070701" + b"".join(b"%08X" % n for n in fields) + name.encode() + b"\0"
    return header + bytes(-len(header) % 4) + data + bytes(-len(data) % 4)


class KernelTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.archive = self.root / "target.zip"
        self.files = {"BOOT/kernel": IMAGE, "META/kernel_configs.txt": CONFIG,
                      VENDOR: b"vendor", SYSTEM: b"early", BOOT: b"early"}
        self.ramdisk = [("./lib/modules/early.ko", b"early")]
        for name in (SYSTEM, VENDOR):
            part, relative = name.split("/", 1)
            path = self.root / part.lower() / relative
            path.parent.mkdir(parents=True)
            path.write_bytes(self.files[name])
        self.write_archive()

    def write_archive(self):
        with ZipFile(self.archive, "w") as target:
            for name, data in self.files.items():
                target.writestr(name, data)

    def test_repeated_module_in_the_ramdisk_has_its_own_path(self):
        modules = kernel.installed(self.root, iter(self.ramdisk))
        result = kernel.check(self.archive, IMAGE, modules)
        self.assertEqual(result["copiesByPartition"], {"VENDOR_BOOT": 1, "SYSTEM_DLKM": 1, "VENDOR_DLKM": 1})
        self.assertEqual(result["distinctModuleHashes"], 2)
        self.assertEqual(result["modules"], {name: hashlib.sha256(self.files[name]).hexdigest()
                                             for name in (SYSTEM, VENDOR, BOOT)})
        self.assertEqual(result["configSha256"], hashlib.sha256(CONFIG).hexdigest())
        self.assertEqual(result, json.loads(json.dumps(result)))

    def test_reject_changed_missing_extra_and_relocated_modules(self):
        installed = kernel.installed(self.root, self.ramdisk)
        for case in ("changed", "missing", "added", "moved"):
            with self.subTest(case=case):
                modules = installed.copy()
                if case in ("missing", "moved"):
                    del modules[SYSTEM]
                if case in ("added", "moved"):
                    modules["VENDOR_DLKM/lib/modules/early.ko"] = installed[SYSTEM]
                if case == "changed":
                    modules[SYSTEM] = installed[VENDOR]
                with self.assertRaisesRegex(ValueError, "early.ko"):
                    kernel.check(self.archive, IMAGE, modules)

    def test_reject_duplicates_and_symlinks(self):
        with self.assertRaisesRegex(ValueError, "duplicate module path"):
            kernel.installed(self.root, self.ramdisk + [("lib/modules/early.ko", b"other")])
        with ZipFile(self.archive, "a") as target, self.assertWarns(UserWarning):
            target.writestr(SYSTEM, b"early")
        with self.assertRaisesRegex(ValueError, "duplicate module path"):
            kernel.original(self.archive)
        path = self.root / "system_dlkm/lib/modules/early.ko"
        path.unlink()
        path.symlink_to(self.root / "vendor_dlkm/lib/modules/vendor.ko")
        with self.assertRaisesRegex(ValueError, "symlink"):
            kernel.installed(self.root, self.ramdisk)

    def test_check_the_kernel_and_embedded_config_separately(self):
        modules = kernel.installed(self.root, self.ramdisk)
        with self.assertRaisesRegex(ValueError, "BOOT/kernel"):
            kernel.check(self.archive, IMAGE + b"other", modules)
        self.files["META/kernel_configs.txt"] = b"other"
        self.write_archive()
        with self.assertRaisesRegex(ValueError, "META/kernel_configs.txt"):
            kernel.check(self.archive, IMAGE, modules)
        for data in (b"", IMAGE + IMAGE, b"IKCFG_STbrokenIKCFG_ED",
                     b"IKCFG_ST" + gzip.compress(b"") + b"IKCFG_ED"):
            with self.assertRaisesRegex(ValueError, "configuration"):
                kernel.configuration(data)

    def test_no_empty_partition_or_missing_archive_entries(self):
        for name in self.files.copy():
            with self.subTest(name=name):
                data = self.files.pop(name)
                self.write_archive()
                with self.assertRaises(ValueError):
                    kernel.original(self.archive)
                self.files[name] = data

    def test_ramdisk_rejects_partial_entries_and_module_links(self):
        module = entry("./lib/modules/early.ko", b"early")
        archive = module + entry("TRAILER!!!", b"", 0) + bytes(512)
        self.assertEqual(list(kernel.compare.cpio(archive, strict=True)), self.ramdisk)
        crc = b"070702" + module[6:102] + b"%08X" % sum(b"early") + module[110:]
        self.assertEqual(list(kernel.compare.cpio(crc, strict=True)), self.ramdisk)
        for bad in (module[:-4], module[:-1], crc.replace(b"early\x00", b"later\x00"),
                    archive + b"partial", b"bad!" + archive,
                    module[:6] + b"invalid!" + module[14:], entry("link.ko", b"other", 0o120777),
                    entry("system/etc/security/otacerts.zip", b"other", 0o120777)):
            with self.assertRaisesRegex(ValueError, "ramdisk"):
                list(kernel.compare.cpio(bad, strict=True))

    def test_identity_requires_a_complete_release_with_regular_images(self):
        for name in kernel.IMAGES - {"userdata.img"}:
            (self.root / name).write_bytes(b"image")
        data = self.root / "userdata.img"
        with self.assertRaisesRegex(ValueError, "nine release images"):
            kernel.check_images(self.root)
        data.symlink_to(self.root / "boot.img")
        with self.assertRaisesRegex(ValueError, "userdata.img"):
            kernel.check_images(self.root)
        data.unlink()
        data.touch()
        with self.assertRaisesRegex(ValueError, "userdata.img"):
            kernel.check_images(self.root)
        data.write_bytes(b"image")
        kernel.check_images(self.root)
        (self.root / "other.img").write_bytes(b"extra")
        with self.assertRaisesRegex(ValueError, "nine release images"):
            kernel.check_images(self.root)

    def test_missing_or_changed_cached_inputs_never_start_a_download(self):
        cache = self.root / "empty"
        with patch("subprocess.run") as command:
            with self.assertRaises(FileNotFoundError):
                kernel.main([str(self.root), "--work", str(self.root)])
            with self.assertRaises(FileNotFoundError):
                kernel.compare.tools(cache, offline=True)
            self.assertFalse(cache.exists())
            cache.mkdir()
            (cache / "otatools.zip").write_bytes(b"wrong")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                kernel.compare.tools(cache, offline=True)
            command.assert_not_called()


if __name__ == "__main__":
    unittest.main()
