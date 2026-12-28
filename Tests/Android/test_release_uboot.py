"""Exercise the stock bootloader rebuild without compiling upstream code in CI."""

import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import rebuild_uboot as uboot


def digest(data):
    return hashlib.sha256(data).hexdigest()


class BootloaderTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.out = self.root / "out"
        (self.root / "manifest.xml").write_bytes(b"manifest")
        trees = {}
        for name in uboot.SOURCES:
            folder = self.root / name
            folder.mkdir(parents=True)
            (folder / "source").write_bytes(name.encode())
            trees[name] = uboot.inputs.tree_ids(folder)[1].hex()
        self.calls = []
        patches = [
            patch.multiple(uboot, MANIFEST=digest(b"manifest"), SOURCES=trees,
                           CONFIG=digest(b"expanded"), SYMBOLS=digest(b"symbols")),
            patch.dict(uboot.virt.BINARIES, {uboot.virt.LOADER: ("stock", digest(b"loader"))}),
            patch.object(uboot.subprocess, "run", side_effect=self.run_command),
            patch.object(uboot.subprocess, "check_output", return_value="6\n"),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.config = b"expanded"
        self.loader = b"loader"
        self.symbols = b"symbols"

    def run_command(self, command, *, cwd, env, check):
        self.assertTrue(check)
        self.assertEqual(cwd, self.root)
        self.calls.append(command)
        if command[0].endswith("merge_config.sh"):
            self.assertEqual(Path(env["KCONFIG_CONFIG"]), self.out / "configs" / uboot.DEFCONFIG)
            self.assertEqual(command[3:], ["u-boot/configs/qemu_arm64_defconfig",
                                          "u-boot/qemu-minimal.fragment", "u-boot/arm.fragment",
                                          "u-boot/cuttlefish.fragment", "u-boot/crosvm.fragment",
                                          "u-boot/crosvm-aarch64.fragment"])
            return
        self.assertEqual(command[0], "make")
        self.assertNotIn("KCONFIG_CONFIG", env)
        self.assertEqual(env["PATH"].split(os.pathsep)[0], str(self.root / "clang/bin"))
        if command[-1] == uboot.DEFCONFIG:
            (self.out / ".config").write_bytes(self.config)
        else:
            self.assertEqual(command[-1], "all")
            (self.out / "u-boot.bin").write_bytes(self.loader)
            (self.out / "System.map").write_bytes(self.symbols)

    def test_checks_inputs_before_running_the_build_and_preserves_previous_output(self):
        with patch.dict(os.environ, KCONFIG_CONFIG="ignored"):
            self.assertEqual(uboot.build(self.root), self.out)
        with self.assertRaises(FileExistsError):
            uboot.build(self.root)
        self.assertEqual(len(self.calls), 3)
        self.assertEqual((self.out / "u-boot.bin").read_bytes(), b"loader")

    def test_changed_manifest_stops_before_make(self):
        (self.root / "manifest.xml").write_bytes(b"new")
        with self.assertRaisesRegex(ValueError, "manifest.xml"):
            uboot.build(self.root)
        self.assertEqual(self.calls, [])
        self.assertFalse(self.out.exists())

    def test_each_source_and_compiler_must_match(self):
        for name in uboot.SOURCES:
            with self.subTest(name=name):
                path = self.root / name / "source"
                path.write_bytes(b"changed")
                with self.assertRaisesRegex(ValueError, "tree"):
                    uboot.build(self.root)
                path.write_bytes(name.encode())
        self.assertEqual(self.calls, [])
        self.assertFalse(self.out.exists())

    def test_wrong_configuration_stops_before_compilation(self):
        self.config = b"other defconfig"
        with self.assertRaisesRegex(ValueError, r"\.config"):
            uboot.build(self.root)
        self.assertEqual(len(self.calls), 2)

    def test_wrong_binary_fails_even_if_the_map_matches(self):
        self.loader = b"other binary"
        with self.assertRaisesRegex(ValueError, "u-boot.bin"):
            uboot.build(self.root)

    def test_wrong_map_fails_even_if_the_binary_matches(self):
        self.symbols = b"other symbols"
        with self.assertRaisesRegex(ValueError, "System.map"):
            uboot.build(self.root)


if __name__ == "__main__":
    unittest.main()
