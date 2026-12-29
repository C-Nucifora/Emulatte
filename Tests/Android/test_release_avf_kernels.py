"""Check both nested kernel recipes without compiling Linux during host tests."""

from dataclasses import replace
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import rebuild_avf_kernels as avf


def digest(data):
    return hashlib.sha256(data).hexdigest()


class KernelBuildTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.calls = []

        def export(folder):
            folder.mkdir(parents=True)
            (folder / "source").write_text(str(folder.relative_to(self.root)))
            return avf.inputs.tree_ids(folder)[1].hex()

        tools = {name: export(self.root / "tools" / name) for name in avf.TOOLS}
        kernels, images = {}, {}
        for name, kernel in avf.KERNELS.items():
            folder = self.root / name
            common, rust = export(folder / "common"), export(folder / "rust")
            (folder / "manifest.xml").write_bytes(name.encode())
            kernels[name] = replace(kernel, manifest=digest(name.encode()), common=common, rust=rust,
                                    config=digest(f"{name} config".encode()))
            images[kernel.image] = (avf.virt.BINARIES[kernel.image][0], digest(f"{name} image".encode()))

        self.wrong_config = self.wrong_image = self.change_during_build = False
        self.compressed = b"compressed config"
        for mocked in (patch.multiple(avf, TOOLS=tools, KERNELS=kernels,
                                      MICRODROID_CONFIG_GZ=digest(self.compressed)),
                       patch.dict(avf.virt.BINARIES, images),
                       patch.object(avf.subprocess, "run", side_effect=self.make),
                       patch.object(avf.subprocess, "check_output", side_effect=self.output)):
            mocked.start()
            self.addCleanup(mocked.stop)

    def output(self, args, *, env, **kwargs):
        if args == ["nproc"]:
            return "6\n"
        self.assertEqual(args, ["pigz", "-n", "-f", "-9"])
        self.assertNotIn("PIGZ", env)
        self.assertEqual(kwargs, {"cwd": self.root / "microdroid", "input": b"microdroid config"})
        return self.compressed

    def make(self, args, *, cwd, env, check):
        self.calls.append(args[-1])
        self.assertTrue(check)
        self.assertEqual(args[:3], ["make", "-C", "common"])
        name = cwd.name
        out = cwd / "out/android16-6.12/common"
        release = avf.virt.BINARIES[avf.KERNELS[name].image][0]
        for arg in ("ARCH=arm64", "LLVM=1", "KGZIP=pigz", "-j6", f"O={out}", f"KERNELRELEASE={release}"):
            self.assertIn(arg, args)
        self.assertEqual(env["KCPPFLAGS"], f"-ffile-prefix-map={cwd}=/proc/self/cwd")
        self.assertEqual(env["RUST_LIB_SRC"], f"{cwd}/rust/lib/rustlib/src/rust/library")
        self.assertNotIn("KCONFIG_CONFIG", env)
        self.assertNotIn("MAKEFLAGS", env)
        times = {"microdroid": "Fri May  8 05:27:00 UTC 2026", "crashdump": "Fri Feb 13 04:36:03 UTC 2026"}
        self.assertEqual(env["KBUILD_BUILD_TIMESTAMP"], times[name])
        if args[-1] == "syncconfig":
            out.mkdir(parents=True)
            (out / ".config").write_text("wrong" if self.wrong_config else f"{name} config")
        elif args[-1] == "Image":
            if self.change_during_build:
                (out / ".config").write_text("changed")
            boot = out / "arch/arm64/boot"
            boot.mkdir(parents=True)
            (boot / "Image").write_text("wrong" if self.wrong_image else f"{name} image")

    def test_separate_outputs_with_shared_tools(self):
        with patch.dict(os.environ, KCONFIG_CONFIG="other", MAKEFLAGS="-n"):
            for name in ("microdroid", "crashdump"):
                image = avf.build(self.root, name)
                self.assertEqual(image.read_text(), f"{name} image")
                self.assertEqual(self.calls[-3:], [f"{name}_defconfig", "syncconfig", "Image"])
                with self.assertRaises(FileExistsError):
                    avf.build(self.root, name)
                self.assertEqual(image.read_text(), f"{name} image")
        self.assertEqual(len(self.calls), 6)

    def test_each_input_is_checked_before_make(self):
        root = self.root / "microdroid"
        files = [root / "manifest.xml", root / "common/source", root / "rust/source"]
        files.extend(self.root / "tools" / name / "source" for name in avf.TOOLS)
        for path in files:
            with self.subTest(path=path):
                old = path.read_bytes()
                path.write_bytes(b"changed")
                with self.assertRaisesRegex(ValueError, "SHA-256"):
                    avf.build(self.root, "microdroid")
                path.write_bytes(old)
        self.assertFalse((root / "out").exists())
        self.assertEqual(self.calls, [])

    def test_invalid_make_paths_fail_before_creating_output(self):
        for leaf in ("work dir", "work:dir", "work\tdir"):
            with self.subTest(leaf=leaf), self.assertRaisesRegex(ValueError, "Kbuild"):
                avf.build(self.root / leaf, "microdroid")
        self.assertEqual(self.calls, [])

    def test_compiler_tree_cannot_be_redirected(self):
        compiler = self.root / "tools/clang-r536225"
        moved = compiler.rename(self.root / "elsewhere")
        compiler.symlink_to(moved, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "directory"):
            avf.build(self.root, "crashdump")
        self.assertEqual(self.calls, [])

    def test_wrong_config_stops_before_compiling(self):
        self.wrong_config = True
        with self.assertRaisesRegex(ValueError, r"\.config"):
            avf.build(self.root, "microdroid")
        self.assertEqual(self.calls, ["microdroid_defconfig", "syncconfig"])

    def test_different_compression_stops_only_microdroid(self):
        self.compressed = b"different stream"
        with patch.dict(os.environ, PIGZ="-1"), self.assertRaisesRegex(ValueError, "zlib"):
            avf.build(self.root, "microdroid")
        self.assertEqual(self.calls, ["microdroid_defconfig", "syncconfig"])
        self.assertTrue(avf.build(self.root, "crashdump").is_file())

    def test_changed_config_invalidates_an_otherwise_matching_image(self):
        self.change_during_build = True
        with self.assertRaisesRegex(ValueError, r"\.config"):
            avf.build(self.root, "crashdump")
        self.assertEqual(self.calls[-1], "Image")

    def test_image_must_match_the_selected_kernel(self):
        self.wrong_image = True
        with self.assertRaisesRegex(ValueError, "Image"):
            avf.build(self.root, "crashdump")


if __name__ == "__main__":
    unittest.main()
