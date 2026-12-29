"""Check the offline phone build without a compiler, network or Android images."""

from contextlib import redirect_stdout
import hashlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import phone_tools as tools
import rebuild_phone_kernel as phone


def digest(data):
    return hashlib.sha256(data).hexdigest()


class PhoneBuildTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.dest = self.root / "out"
        self.host = self.dest / "host"
        self.common = self.root / "phone/common"
        self.common.mkdir(parents=True)
        self.manifest = self.root / "manifest.xml"
        pins = [line.split() for line in tools.PINS.read_text().splitlines()]
        projects = sorted({row[3] for row in pins})
        self.revisions = {project: f"{i:040x}" for i, project in enumerate(projects)}
        self.manifest.write_text("<manifest>" + "".join(
            f'<project name="{name}" revision="{rev}"/>' for name, rev in self.revisions.items()
        ) + "</manifest>")
        self.replace(tools, "MANIFEST", digest(self.manifest.read_bytes()))

    def replace(self, obj, name, value):
        mock = patch.object(obj, name, value)
        mock.start()
        self.addCleanup(mock.stop)

    def test_export_list_comes_from_the_checked_kernel_manifest(self):
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(phone.main([str(self.root), "--list"]), 0)
        rows = [line.split() for line in output.getvalue().splitlines()]
        self.assertEqual(len(rows), 25)
        names = {name: url for _, name, url in rows}
        self.assertEqual(len(names), len(rows))
        self.assertEqual(sum(kind == "tree" for kind, _, _ in rows), 13)
        self.assertEqual(names["phone/common"],
                         f"https://android.googlesource.com/kernel/common/+archive/{self.revisions['kernel/common']}.tar.gz")
        self.assertTrue(names["tools/virtio-media"].endswith(self.revisions["platform/external/virtio-media"] + ".tar.gz"))
        self.assertTrue(names["kmi/abi/symbols.deny"].endswith(
            self.revisions["kernel/build"] + "/abi/symbols.deny?format=TEXT"))
        self.assertTrue(names["tools/phone-libc++.so"].endswith("/linux_musl-x86/lib64/libc++.so?format=TEXT"))
        self.manifest.write_text("<manifest/>")
        with self.assertRaisesRegex(ValueError, "manifest.xml"):
            list(tools.sources(self.root))

    def fixture(self):
        source = self.common / "Makefile"
        source.write_bytes(b"make")
        tool = self.root / "bindgen"
        tool.write_bytes(b"binary")
        pins = self.root / "pins"
        tree = tools.inputs.tree_ids(self.common)[1].hex()
        pins.write_text(f"tree phone/common {tree} kernel/common -\n"
                        f"file bindgen {digest(tool.read_bytes())} kernel/build abi/bindgen\n")
        self.replace(tools, "PINS", pins)
        tools.verify(self.root)
        return source, tool

    def test_refuse_changed_or_redirected_sources_before_running_tools(self):
        source, tool = self.fixture()
        with patch.object(tools, "prepare") as prepare:
            for path in (self.manifest, source, tool):
                original = path.read_bytes()
                path.write_bytes(original + b"!")
                with self.assertRaises(ValueError):
                    phone.build(self.root, self.dest)
                path.write_bytes(original)
            source.chmod(0o700)
            with self.assertRaises(ValueError):
                phone.build(self.root, self.dest)
            source.chmod(0o600)
            for path in (self.common, tool, self.manifest):
                saved = path.with_suffix(".saved")
                path.rename(saved)
                path.symlink_to(saved)
                with self.assertRaises(ValueError):
                    phone.build(self.root, self.dest)
                path.unlink()
                saved.rename(path)
            prepare.assert_not_called()
        self.assertFalse(self.dest.exists())

    def test_keep_sources_and_previous_outputs_unchanged(self):
        self.fixture()
        self.dest.mkdir()
        marker = self.dest / ".config"
        marker.write_text("previous")
        link = self.root / "link"
        link.symlink_to(self.common)
        for dest in (self.dest, link / "build", self.common / "new", self.root / "has space"):
            with self.assertRaises((ValueError, FileExistsError)):
                phone.build(self.root, dest)
        self.assertEqual(marker.read_text(), "previous")
        tools.verify(self.root)

    def test_missing_tool_permissions_stop_before_the_build(self):
        _, tool = self.fixture()
        self.replace(tools, "EXECUTABLES", (tool.name,))
        tool.chmod(0o600)
        with self.assertRaisesRegex(ValueError, "execute permission"):
            phone.build(self.root, self.dest)
        self.assertFalse(self.dest.exists())
        tool.chmod(0o700)
        tools.verify(self.root)

    def test_check_external_driver_generator_before_creating_output(self):
        self.fixture()
        with patch.dict(os.environ, PYTHONPATH="/local/absl"), \
                patch.object(subprocess, "run", side_effect=subprocess.CalledProcessError(1, "ddk")) as run:
            with self.assertRaises(subprocess.CalledProcessError):
                phone.build(self.root, self.dest)
        command, = run.call_args.args
        self.assertEqual(command, [sys.executable, "-B", self.root / "tools/kleaf/impl/ddk/gen_makefiles.py",
                                   "--help"])
        self.assertEqual(run.call_args.kwargs["env"]["PYTHONPATH"], "/local/absl")
        self.assertFalse(self.dest.exists())

    def test_check_compressed_configuration_before_compilation(self):
        config = self.root / ".config"
        config.write_bytes(b"CONFIG_TEST=y\n")
        self.replace(phone.compare, "GKI", {".config": digest(config.read_bytes())})
        self.replace(phone, "CONFIG_GZ", digest(b"compressed"))
        with patch.object(subprocess, "check_output", return_value=b"compressed") as run:
            phone.check_config(self.root, {})
            run.assert_called_once_with(["pigz", "-n", "-f", "-9"], input=config.read_bytes(),
                                        cwd=self.root, env={})
            run.return_value = b"different"
            with self.assertRaisesRegex(ValueError, "compressed differently"):
                phone.check_config(self.root, {})
            config.write_bytes(b"CONFIG_TEST=n\n")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                phone.check_config(self.root, {})
            self.assertEqual(run.call_count, 2)

    def test_separate_environment_and_host_tools(self):
        with patch.dict(os.environ, KCONFIG_CONFIG="bad", MAKEFLAGS="-n", PIGZ="-1",
                        CLANG_AUTOFDO_PROFILE="wrong", KBUILD_MIXED_TREE="old", KBUILD_BUILD_USER="other"):
            env = phone.environment(self.root, self.host)
        paths = phone.build_paths(env, self.root, self.dest / "device")
        for name in ("KCONFIG_CONFIG", "MAKEFLAGS", "PIGZ", "CLANG_AUTOFDO_PROFILE", "KBUILD_MIXED_TREE"):
            self.assertNotIn(name, paths)
        self.assertEqual(paths["KBUILD_BUILD_USER"], "kleaf")
        self.assertEqual(paths["PATH"].split(":")[0], str(self.host))
        self.assertIn(f"{self.dest}/device=/proc/self/cwd/out", paths["KCPPFLAGS"])
        self.assertNotIn("KCPPFLAGS", env)
        with patch.object(phone.subprocess, "check_output", return_value="12\n"):
            args = phone.make_command(self.root, self.host, self.dest, paths, "pahole-127")
        self.assertIn("-j12", args)
        self.assertIn(f"PAHOLE={self.host}/pahole-127", args)
        self.assertIn(f"KERNELRELEASE={phone.RELEASE}", args)

    def test_protected_names_exclude_unprotected_modules_and_unrelated_lists(self):
        source = self.common / "modules_private.bzl"
        source.write_text("".join(f'{key} = ["{i}.ko"]\n' for i, key in enumerate(phone.PROTECTED))
                          + '_COMMON_UNPROTECTED_MODULES_LIST = ["1.ko"]\n'
                          + 'other = ["other.ko"]\nfail("must not execute")\n')
        self.assertEqual(phone.protected_modules(source), ["0", "2", "3", "4"])

    def test_only_vmlinux_exports_feed_the_virtual_device(self):
        symbols = b"0xabcd\tone\tvmlinux\tEXPORT_SYMBOL\t\n"
        (self.common / "Module.symvers").write_bytes(symbols + b"0xdef0\ttwo\tother\tEXPORT_SYMBOL\t\n")
        for name in ("System.map", "vmlinux"):
            (self.common / name).write_text(name)
        self.dest.mkdir()
        with patch.object(phone, "VMLINUX_SYMVERS", digest(symbols)):
            phone.mixed_tree(self.common, self.dest)
        self.assertEqual((self.dest / "vmlinux.symvers").read_bytes(), symbols)
        for name in ("System.map", "vmlinux"):
            self.assertTrue((self.dest / name).samefile(self.common / name))
        fresh = self.root / "other"
        fresh.mkdir()
        with self.assertRaisesRegex(ValueError, "vmlinux.symvers"):
            phone.mixed_tree(self.common, fresh)

    def test_fragments_use_checked_originals_without_inline_exceptions_in_kconfig(self):
        self.dest.mkdir()
        for name in phone.FRAGMENTS:
            (self.common / name).write_text("CONFIG_A=m # nocheck: only arm64\n# CONFIG_B is not set\n")

        def merge(command, *, cwd, env, check):
            self.assertTrue(check)
            self.assertEqual(command[-3:], list(phone.FRAGMENTS))
            self.assertEqual(env["KCONFIG_CONFIG"], ".config.tmp")
            for name in phone.FRAGMENTS:
                self.assertEqual((cwd / name).read_text(), "CONFIG_A=m\n# CONFIG_B is not set\n")
            (cwd / ".config.tmp").write_text("merged")

        with patch.object(phone.subprocess, "run", side_effect=merge):
            phone.merge_fragments(self.common, self.common, self.dest, {})
        self.assertEqual((self.dest / ".config").read_text(), "merged")
        for name in phone.FRAGMENTS:
            self.assertIn("# nocheck:", (self.common / name).read_text())

    def test_check_every_output_including_external_drivers(self):
        files = ["arch/arm64/boot/Image", "certs/signing_key.x509", "vmlinux", *phone.compare.EXTERNAL]
        for name in files:
            path = self.dest / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"built")
        modules = {name: ("external", self.dest / name) for name in phone.compare.EXTERNAL}
        with patch.object(phone.compare, "module_paths", return_value=modules):
            phone.check_outputs(self.dest, self.dest, self.dest)
            for name in files:
                path = self.dest / name
                path.write_bytes(b"")
                with self.assertRaisesRegex(ValueError, "empty kernel output"):
                    phone.check_outputs(self.dest, self.dest, self.dest)
                path.write_bytes(b"built")
