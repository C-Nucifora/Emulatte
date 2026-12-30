"""Exercise the source export with small trees and the actual offline build scripts."""

from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import kernel_sources as kit


def tree_id(folder):
    return kit.avf.inputs.tree_ids(folder)[1].hex()


class SourceExportTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.phone, self.nested, self.loader, self.output = (self.root / n for n in ("phone", "avf", "boot", "result"))

        def file(path):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(str(path.relative_to(self.root)))
            return hashlib.sha256(path.read_bytes()).hexdigest()

        def tree(folder):
            file(folder / "Makefile")
            (folder / "Makefile").chmod(0o755)
            (folder / "link").symlink_to("missing")
            return tree_id(folder)

        self.change(kit.phone_tools, "MANIFEST", file(self.phone / "manifest.xml"))
        self.pins = [("tree", n, tree(self.phone / n), "") for n in sorted(kit.PHONE_TREES)]
        self.pins.extend(("file", n, file(self.phone / n), "") for n in sorted(kit.PHONE_ABI))
        self.pins.append(("file", "tools/phone-pahole", file(self.phone / "tools/phone-pahole"), ""))
        self.read_sources = kit.phone_tools.sources
        self.change(kit.phone_tools, "sources", lambda _, **kwargs: self.pins)
        self.change(kit.avf, "KERNELS", {
            name: replace(k, common=tree(self.nested / name / "common"),
                          manifest=file(self.nested / name / "manifest.xml"))
            for name, k in kit.avf.KERNELS.items()
        })
        self.change(kit.uboot, "MANIFEST", file(self.loader / "manifest.xml"))
        self.change(kit.uboot, "SOURCES", {n: tree(self.loader / n) for n in kit.uboot.SOURCES})
        file(self.phone / "out/certs/signing_key.pem")
        file(self.nested / "microdroid/out/Image")
        file(self.loader / "out/u-boot.bin")

    def change(self, obj, name, value):
        mocked = patch.object(obj, name, value)
        mocked.start()
        self.addCleanup(mocked.stop)

    def export(self):
        return kit.export(self.phone, self.nested, self.loader, self.output)

    def test_only_pinned_sources_and_build_files_are_exported(self):
        report = self.export()
        self.assertEqual(json.loads((self.output / "manifest.json").read_bytes()), report)
        self.assertEqual(len(report["sources"]), 20)
        self.assertEqual(sum(pin["kind"] == "tree" for pin in report["sources"].values()), 13)
        self.assertIn("uboot/clang", report["requiredToolsNotIncluded"])
        self.assertIn("phone-build/tools/phone-pahole", report["requiredToolsNotIncluded"])
        for name in report["requiredToolsNotIncluded"]:
            self.assertFalse(os.path.lexists(self.output / name), name)
        for name in ("signing_key.pem", "Image", "u-boot.bin"):
            self.assertFalse(any(p.is_file() for p in self.output.rglob(name)))
        self.assertEqual(os.readlink(self.output / "phone-build/tools/dwarves/link"), "missing")
        self.assertTrue(os.access(self.output / "uboot/u-boot/Makefile", os.X_OK))
        self.assertIn("ThirdParty/Android/Kernel/NOTICE", report["buildFilesAndNotices"])
        self.assertIn("ThirdParty/Android/U-Boot/NOTICE", report["buildFilesAndNotices"])
        self.assertIn("ThirdParty/Android/U-Boot/dtc/README.license", report["buildFilesAndNotices"])
        self.assertIn("ThirdParty/Android/U-Boot/dtc/BSD-2-Clause", report["buildFilesAndNotices"])
        self.assertIn("Android/Image/remix/inputs.ini", report["buildFilesAndNotices"])
        for name in ("phone-driver-order.txt", "pahole-order.patch"):
            self.assertIn(f"Android/Image/release/{name}", report["buildFilesAndNotices"])
        for name in ("rebuild_phone_kernel", "rebuild_avf_kernels", "rebuild_uboot", "compare_phone_build",
                     "replay_phone_drivers"):
            command = [sys.executable, "-EB", f"Android/Image/release/{name}.py", "--help"]
            subprocess.run(command, cwd=self.output, stdout=subprocess.DEVNULL, check=True)

    def test_the_real_pin_list_separates_prebuilt_tools(self):
        pins = kit.phone_tools.PINS.read_text().splitlines()
        self.pins[:] = [(*line.split()[:3], "") for line in pins]
        sources, external = kit.inventory(self.phone)
        self.assertEqual(len(sources), 20)
        self.assertEqual(len(external), 20)
        self.assertEqual({n for n in sources if "/tools/" in n},
                         {"phone-build/" + n for n in kit.PHONE_TREES if n.startswith("tools/")})
        self.assertIn("avf/microdroid/rust", external)
        self.assertIn("avf/crashdump/rust", external)

    def test_checkout_change_during_export_cannot_change_the_rebuild_pins(self):
        checkout = self.root / "checkout"
        pins = checkout / "Android/Image/release/phone-kernel.txt"
        pins.parent.mkdir(parents=True)
        (checkout / "Docs").mkdir()
        for name in ("LICENSE", "NOTICE", "Docs/Licences.md"):
            (checkout / name).write_text(name)
        pins.write_text("".join(f"{kind} {name} {digest} project -\n" for kind, name, digest, _ in self.pins))
        manifest = self.phone / "manifest.xml"
        manifest.write_text('<manifest><project name="project" revision="abc"/></manifest>')
        self.change(kit, "CHECKOUT", checkout)
        self.change(kit, "BUILD_FILES", ("release/phone-kernel.txt",))
        self.change(kit.notices, "SUPPLEMENTS", {})
        self.change(kit.phone_tools, "MANIFEST", kit.avf.inputs.sha256(manifest))
        self.change(kit.phone_tools, "PINS", pins)

        def read_then_change(root, **kwargs):
            yield from self.read_sources(root, **kwargs)
            pins.write_text(pins.read_text().replace("tools/phone-pahole", "tools/different-tool"))

        self.change(kit.phone_tools, "sources", read_then_change)
        report = self.export()
        exported = (self.output / pins.relative_to(checkout)).read_text()
        self.assertIn("phone-build/tools/phone-pahole", report["requiredToolsNotIncluded"])
        self.assertIn("tools/phone-pahole", exported)
        self.assertNotIn("different-tool", exported)

    def test_excluded_tools_cannot_overlap_source_trees(self):
        for name in ("tools/kleaf/Makefile", "tools"):
            for first in (False, True):
                pin = ("tree", name, "0" * 64, "")
                rows = [pin, *self.pins] if first else [*self.pins, pin]
                with self.subTest(name=name, first=first), patch.object(
                    kit.phone_tools, "sources", return_value=rows
                ):
                    with self.assertRaisesRegex(ValueError, "overlap"):
                        kit.inventory(self.phone)

    def test_changed_rebuild_script_cannot_replace_the_loaded_pins(self):
        copy = kit.copy_blob

        def change_script(source, target):
            copy(source, target)
            if source.name == "rebuild_uboot.py":
                target.write_text("SOURCES = {}\n")

        self.change(kit, "copy_blob", change_script)
        with self.assertRaisesRegex(ValueError, "SHA-256 mismatch.*rebuild_uboot.py"):
            self.export()
        self.assertFalse(self.output.exists())

    def test_changed_tree_aborts_without_publishing_any_files(self):
        (self.loader / "u-boot/Makefile").chmod(0o644)
        with self.assertRaisesRegex(ValueError, "SHA-256 tree"):
            self.export()
        self.assertFalse(self.output.exists())
        self.assertFalse(list(self.root.glob(".kernel-sources-*")))

    def test_omits_empty_directories_and_copies_only_git_permissions(self):
        tree = self.phone / "phone/common"
        (tree / "local/empty").mkdir(parents=True)
        (tree / "Makefile").chmod(0o777)
        self.export()
        result = self.output / "phone-build/phone/common"
        self.assertFalse((result / "local").exists())
        self.assertEqual((result / "Makefile").stat().st_mode & 0o7777, 0o755)

    def test_rejects_special_files_before_copying_a_tree(self):
        os.mkfifo(self.phone / "phone/common/local-pipe")
        with self.assertRaisesRegex(ValueError, "unexpected file type"):
            self.export()
        self.assertFalse(self.output.exists())

    def test_changed_manifest_and_missing_abi_input_are_rejected(self):
        (self.nested / "crashdump/manifest.xml").write_text("changed")
        with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            self.export()
        self.pins[:] = [row for row in self.pins if row[1] != "kmi/abi/symbols.deny"]
        with self.assertRaisesRegex(ValueError, "symbols.deny"):
            self.export()
        self.assertFalse(self.output.exists())

    def test_rejects_substituted_input_folders_and_files(self):
        tree = self.phone / "phone/common"
        tree.rename(self.root / "another")
        tree.symlink_to(self.root / "another")
        with self.assertRaisesRegex(ValueError, "source directory"):
            self.export()
        tree.unlink()
        (self.root / "another").rename(tree)
        manifest = self.loader / "manifest.xml"
        manifest.rename(self.root / "manifest")
        manifest.symlink_to(self.root / "manifest")
        with self.assertRaisesRegex(ValueError, "regular file"):
            self.export()
        self.assertFalse(self.output.exists())

    def test_existing_outputs_and_destinations_inside_sources_are_rejected(self):
        self.output.mkdir()
        with self.assertRaises(FileExistsError):
            self.export()
        self.assertEqual(list(self.output.iterdir()), [])
        self.output.rmdir()
        self.output.symlink_to("missing")
        with self.assertRaises(FileExistsError):
            self.export()
        for parent in (self.phone / "phone/common", self.nested, self.loader, kit.CHECKOUT):
            with self.assertRaisesRegex(ValueError, "outside"):
                kit.export(self.phone, self.nested, self.loader, parent / "nested-export")
