"""Inventory small boot images without Android tools or a release build."""

import gzip
from pathlib import Path
from struct import pack, pack_into
from subprocess import CalledProcessError
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import boot_files


def padded(data, block=4096):
    return data + bytes(-len(data) % block)


def entry(name, data, mode=0o100644):
    fields = (0, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0)
    head = b"070701" + b"".join(b"%08X" % n for n in fields) + name.encode() + b"\0"
    return padded(head, 4) + padded(data, 4)


TRAILER = entry("TRAILER!!!", b"", 0)
INIT = entry("init", b"program") + TRAILER
MAGIC = b"#BOOTCONFIG\n"
LEGACY = b"\x02\x21\x4c\x18"


class RamdiskTests(unittest.TestCase):
    def test_raw_and_gzip_include_only_regular_files_in_all_archives(self):
        disk = (entry("etc", b"", 0o40755) + entry("link", b"init", 0o120777)
                + entry("./etc/empty", b"") + TRAILER + bytes(512) + INIT)
        for data in (disk, gzip.compress(disk)):
            self.assertEqual(list(boot_files.ramdisk(data)), [("etc/empty", b""), ("init", b"program")])

    def test_strip_microdroid_bootconfig_before_lz4(self):
        config = b"androidboot.test=1\n\0\0"
        trailer = config + pack("<II", len(config), sum(config)) + MAGIC
        for stream, suffix in ((LEGACY + b"blocks", trailer), (b"\x04\x22\x4d\x18frame", b"")):
            with patch("subprocess.run") as run:
                run.return_value.stdout = INIT
                self.assertEqual(list(boot_files.ramdisk(stream + suffix)), [("init", b"program")])
                run.assert_called_once_with(["lz4", "-dc"], input=stream, check=True, capture_output=True)

    def test_bad_bootconfig_never_reaches_lz4(self):
        disk = LEGACY + b"blocks" + b"key=value\n\0"
        with patch("subprocess.run") as run:
            for data in (MAGIC, disk + pack("<II", 0, 0) + MAGIC, disk + pack("<II", 100, 0) + MAGIC,
                         disk + pack("<II", 11, 1) + MAGIC, disk + b"x" + pack("<II", 2, ord("x")) + MAGIC):
                with self.assertRaisesRegex(ValueError, "bootconfig"):
                    list(boot_files.ramdisk(data))
            run.assert_not_called()

    def test_lz4_failure_discards_even_complete_looking_output(self):
        failure = CalledProcessError(1, "lz4", output=INIT)
        with patch("subprocess.run", side_effect=failure), self.assertRaises(CalledProcessError):
            list(boot_files.ramdisk(LEGACY + b"blocks and junk"))

    def test_reject_unknown_compression_and_partial_or_ambiguous_archives(self):
        for data in (b"", bytes(512), b"unknown" + INIT, gzip.compress(INIT)[:-1], gzip.compress(b""),
                     INIT[:-1], INIT[:-len(TRAILER)], INIT + b"junk", INIT[:12] + b"!" + INIT[13:],
                     entry("file", b"TRAILER!!!"), entry("../init", b"outside") + TRAILER,
                     entry("./init", b"duplicate") + INIT):
            with self.subTest(data=data[:16]), self.assertRaises(ValueError):
                list(boot_files.ramdisk(data))


def boot_image(kernel, disk):
    head = bytearray(4096)
    pack_into("<8sII4xI16xI", head, 0, b"ANDROID!", len(kernel), len(disk), 1584, 4)
    return head + padded(kernel) + padded(disk)


def vendor_image(first, second):
    # Store the recovery fragment first, but number it second in the v4 table.
    head = bytearray(4096)
    pack_into("<8sII8xI", head, 0, b"VNDRBOOT", 4, 4096, len(first + second))
    pack_into("<II8xIIII", head, 2096, 2128, 3, 216, 2, 108, 0)
    table = (pack("<III32s64x", len(first), len(second), 1, b"platform")
             + pack("<III32s64x", len(second), 0, 2, b"recovery"))
    return head + padded(second + first) + padded(b"dtb") + padded(table)


class BootFilesTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.folder = Path(scratch.name)
        first, second = entry("lib/tool", b"one") + TRAILER, entry("lib/tool", b"two") + TRAILER
        self.parts = {"boot": {"kernel": b"kernel", "ramdisk": b""},
                      "init_boot": {"kernel": b"", "ramdisk": gzip.compress(INIT)},
                      "vendor_boot": {"vendor_ramdisk00": first, "vendor_ramdisk01": second}}
        for name in ("boot", "init_boot"):
            (self.folder / f"{name}.img").write_bytes(boot_image(*self.parts[name].values()))
        (self.folder / "vendor_boot.img").write_bytes(vendor_image(first, second))

    def unpack(self, tool, flag, image, output, root):
        self.assertEqual((tool, flag, image.parent, output, root.name),
                         ("unpack_bootimg", "--boot_img", self.folder, "--out", image.stem))
        root.mkdir()
        for name, data in self.parts[image.stem].items():
            if isinstance(data, str):
                (root / name).symlink_to(data)
            else:
                (root / name).write_bytes(data)
        if image.stem == "vendor_boot":
            aliases = root / "vendor-ramdisk-by-name"
            aliases.mkdir()
            (aliases / "platform").symlink_to("../vendor_ramdisk00")

    def inventory(self):
        with tempfile.TemporaryDirectory(dir=self.folder) as work, patch.object(boot_files.compare, "out", self.unpack):
            return list(boot_files.files(self.folder, Path(work)))

    def test_kernel_and_each_ramdisk_have_distinct_stable_paths(self):
        expected = [("boot.img!/kernel", b"kernel"), ("init_boot.img!/ramdisk!/init", b"program"),
                    ("vendor_boot.img!/vendor_ramdisk00!/lib/tool", b"one"),
                    ("vendor_boot.img!/vendor_ramdisk01!/lib/tool", b"two")]
        self.assertEqual(self.inventory(), expected)
        self.parts["boot"]["ramdisk"] = INIT
        (self.folder / "boot.img").write_bytes(boot_image(b"kernel", INIT))
        expected.insert(1, ("boot.img!/ramdisk!/init", b"program"))
        self.assertEqual(self.inventory(), expected)

    def test_check_every_extracted_file_against_the_header(self):
        for image, parts in self.parts.items():
            for name, data in parts.copy().items():
                with self.subTest(image=image, name=name), self.assertRaises(ValueError):
                    del parts[name]
                    self.inventory()
                parts[name] = data + b"\0"
                with self.subTest(image=image, changed=name), self.assertRaises(ValueError):
                    self.inventory()
                parts[name] = data
        vendor = self.parts["vendor_boot"]
        vendor["vendor_ramdisk02"] = INIT
        with self.assertRaisesRegex(ValueError, "fragments"):
            self.inventory()
        del vendor["vendor_ramdisk02"]
        vendor["vendor_ramdisk00"] = "vendor_ramdisk01"
        with self.assertRaisesRegex(ValueError, "regular"):
            self.inventory()

    def test_reject_bad_headers_and_incomplete_or_overlapping_tables(self):
        table = 3 * 4096
        for name, fields in (("boot", [(0, 0), (8, 0), (20, 1580), (40, 5)]),
                             ("init_boot", [(8, 1), (12, 0)]),
                             ("vendor_boot", [(8, 3), (12, 0), (24, 999), (2096, 2112), (2112, 108),
                                              (2116, 0), (2120, 44), (table, 0), (table + 4, 0),
                                              (table + 4, 512), (table + 108, 1)])):
            path = self.folder / f"{name}.img"
            original = path.read_bytes()
            for offset, value in fields:
                changed = bytearray(original)
                pack_into("<I", changed, offset, value)
                path.write_bytes(changed)
                with self.subTest(name=name, offset=offset, value=value), self.assertRaises(ValueError):
                    self.inventory()
            for size in (20, len(original) - 1):
                path.write_bytes(original[:size])
                with self.subTest(name=name, size=size), self.assertRaises(ValueError):
                    self.inventory()
            path.write_bytes(original)


if __name__ == "__main__":
    unittest.main()
