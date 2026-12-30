"""Exercise the VM inventory without a checkout of Android or release images."""

import gzip
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import BadZipFile, ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import virt_inventory as inv
from virt_inventory import check_virt, compare, virt


def archive(**entries):
    stream = BytesIO()
    with ZipFile(stream, "w") as output:
        for name, data in entries.items():
            output.writestr(name, data)
    return stream.getvalue()


def erofs(key):
    return bytes(1024) + inv.EROFS + key.encode()


PROGRAM = b"\x7fELF" + bytes(14) + b"\xb7\x00"
MEDIA = bytes(32768) + b"\x01CD001\x01" + PROGRAM


def terminal(data=MEDIA, build=b"16043602\n"):
    return archive(**{"assets/cidata.iso": data, "assets/cidata.build_id": build})


def apex(module):
    return archive(**{"apex_payload.img": b"payload", "apex_manifest.pb": module.encode()})


def populate(root, files):
    root.mkdir(parents=True)
    for name, data in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)


class InventoryTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.lp = self.root / "lp"
        self.lp.mkdir()
        self.partitions = {}
        for part in (*compare.PARTITIONS, "system_dlkm", "vendor_dlkm", "odm_dlkm"):
            self.partitions[part] = {}
            (self.lp / f"{part}_a.img").write_bytes(erofs(part))
            (self.lp / f"{part}_b.img").touch()
        self.partitions["system"]["system/apex/core.apex"] = apex(compare.VIRTUALIZATION)
        self.payload = {key: archive(contents=b"text") if key.endswith((".jar", ".apk")) else b"data"
                        for key in check_virt.COMMON | check_virt.SUPPORT}
        self.boot = [("boot.img!/kernel", bytes(56) + b"ARM\x64"),
                     ("init_boot.img!/ramdisk!/init", b"file"),
                     ("vendor_boot.img!/vendor_ramdisk00!/file", b"file")]
        self.data = self.root / "userdata.img"
        self.data.write_bytes(b"data")
        for item in (patch.object(inv, "EMPTY_DATA", inv.sha256(b"data")),
                     patch.object(compare, "out", side_effect=self.extract),
                     patch.object(inv.boot_files, "files", return_value=self.boot)):
            item.start()
            self.addCleanup(item.stop)

    def extract(self, command, *args):
        if command == "fsck.erofs":
            directory = Path(args[0].removeprefix("--extract="))
            image = Path(args[1]).read_bytes()
            self.assertEqual(image[1024:1028], inv.EROFS)
            populate(directory, self.partitions[image[1028:].decode()])
            return ""
        self.assertEqual(command, "deapexer")
        source = args[1] if args[0] == "info" else args[-2]
        with ZipFile(source) as content:
            module = content.read("apex_manifest.pb").decode()
        if args[0] == "info":
            return json.dumps(dict(name=module, version=virt.MODULE_VERSION))
        self.assertEqual(args[-3], "extract")
        files = self.partitions.get(module, {"apex_manifest.pb": b"data"})
        populate(args[-1], self.payload if module == compare.VIRTUALIZATION else files)
        return ""

    def scan(self, full=False):
        return inv.Inventory(full).scan(self.root, self.root)

    def test_reduced_module_includes_framework_and_exit_library(self):
        result = self.scan()
        self.assertEqual(result["avf"]["entries"], 19)
        self.assertNotIn("microdroid", result["avf"])
        self.assertFalse(result["indicators"])
        self.assertEqual(result["inspected"]["erofs"], 8)
        self.assertEqual(len(result["logicalPartitions"]), 16)
        self.assertEqual(result["logicalPartitions"]["system_b.img"], 0)
        self.assertEqual(sum(result["bootFiles"].values()), 3)

    def test_renamed_compos_detected_by_manifest(self):
        self.partitions["system_ext"]["apex/different.bin"] = apex("com.android.compos")
        with self.assertRaisesRegex(ValueError, "system_ext_a.img!/apex/different.bin"):
            self.scan()

    def test_nested_apk_and_erofs_keep_member_paths(self):
        other = self.lp / "system_b.img"
        other.write_bytes(erofs("other"))
        self.partitions["other"] = {"app/test.apk": archive(**{"assets/volume": erofs("nested")})}
        self.partitions["nested"] = {"renamed": b"loader"}
        with patch.dict(inv.PINNED, {inv.sha256(b"loader"): virt.LOADER}):
            with self.assertRaisesRegex(ValueError, "system_b.img!/app/test.apk!/assets/volume!/renamed"):
                self.scan()

    def test_extra_nonempty_slot_and_dlkm_are_scanned(self):
        (self.lp / "vendor_dlkm_b.img").write_bytes(erofs("other"))
        self.partitions["other"] = {"etc/u-boot.bin": b"new build"}
        self.partitions["odm_dlkm"]["etc/microdroid.json"] = b"{}"
        with self.assertRaises(ValueError) as error:
            self.scan()
        self.assertIn("vendor_dlkm_b.img!/etc/u-boot.bin", str(error.exception))
        self.assertIn("odm_dlkm_a.img!/etc/microdroid.json", str(error.exception))

    def test_signed_kernel_uses_verified_payload(self):
        payload = b"kernel"
        footer = b"AVBf" + bytes(8) + len(payload).to_bytes(8, "big") + bytes(44)
        data = payload + b"metadata" + footer
        with patch.dict(virt.BINARIES, {virt.KERNEL: ("test", inv.sha256(payload))}):
            with patch.object(virt, "microdroid_image", return_value=payload) as verify:
                self.assertEqual(inv.match(data), virt.KERNEL)
                verify.assert_called_once_with(data, None)
            with self.assertRaises(ValueError):
                inv.match(data)

    def test_full_build_requires_all_three_pinned_files_and_compos(self):
        media = patch.object(inv, "CIDATA_SHA256", inv.sha256(MEDIA))
        programs = patch.object(inv, "CIDATA_ELF", {"test": (len(MEDIA) - len(PROGRAM), len(PROGRAM))})
        for change in (media, programs):
            change.start()
            self.addCleanup(change.stop)
        self.payload.update({p: b"program" for p in check_virt.FULL})
        self.payload.update({virt.KERNEL: b"kernel", virt.LOADER: b"loader", virt.SYSTEM: erofs("micro"),
                             "etc/fs/microdroid_vbmeta.img": b"AVB0",
                             "etc/microdroid_initrd_normal.img": b"070701",
                             "etc/microdroid_initrd_debuggable.img": b"070701"})
        for name in check_virt.FULL:
            if name.endswith(".apk"):
                self.payload[name] = archive(asset=b"file")
        del self.payload[check_virt.TERMINAL]
        app = "priv-app/VmTerminalApp@CP4A.261205.010/VmTerminalApp.apk"
        self.payload[app] = terminal()
        self.payload["bin/crosvm"] = PROGRAM
        runtime = "system/apex/com.android.runtime.apex"
        self.partitions["micro"] = {virt.CRASH: b"crash", "system/bin/init": PROGRAM,
                                    runtime: apex("com.android.runtime")}
        self.partitions["com.android.runtime"] = {"lib64/bionic/libc.so": PROGRAM}
        pinned = {inv.sha256(binary): key for binary, key in [
            (b"kernel", virt.KERNEL), (b"loader", virt.LOADER), (b"crash", virt.CRASH)]}
        with patch.dict(inv.PINNED, pinned), patch.object(inv.boot_files, "ramdisk", return_value=[("init", PROGRAM)]):
            with self.assertRaisesRegex(ValueError, "incomplete full"):
                self.scan(full=True)
            self.partitions["system_ext"]["com.android.compos.apex"] = apex("com.android.compos")
            report = self.scan(full=True)
            self.assertEqual(set(report["binaries"].values()), set(virt.BINARIES))
            disk = report["avf"]["terminal"]
            self.assertTrue(disk["path"].endswith(f"!/apex_payload.img!/{app}!/assets/cidata.iso"))
            self.assertIn(disk["path"], report["indicators"])
            self.assertEqual(disk["programs"], {"test": dict(size=len(PROGRAM), sha256=inv.sha256(PROGRAM))})
            self.assertEqual(disk["buildId"], "16043602")
            self.assertEqual(report["inspected"]["ramdisks"], 2)
            paths = {virt.SYSTEM + "!/system/bin/init",
                     virt.SYSTEM + "!/" + runtime + "!/apex_payload.img!/lib64/bionic/libc.so",
                     "etc/microdroid_initrd_normal.img!/init", "etc/microdroid_initrd_debuggable.img!/init"}
            self.assertEqual(report["avf"]["microdroid"]["elfSha256"], dict.fromkeys(paths, inv.sha256(PROGRAM)))
            self.partitions["product"]["wrong-location"] = b"crash"
            self.partitions["micro"][virt.CRASH] = b"changed"
            with self.assertRaisesRegex(ValueError, "incomplete full"):
                self.scan(full=True)

    def test_microdroid_origins_require_exact_files_and_both_inputs(self):
        init = "etc/microdroid_initrd_normal.img!/init"
        tool = virt.SYSTEM + "!/system/bin/resize2fs"
        files = {init: inv.sha256(PROGRAM), tool: inv.sha256(PROGRAM + b"tool")}
        modules = self.root / "module-info.json"
        manifest = self.root / "manifest_17174557.xml"
        modules.write_text(json.dumps({"init_first_stage.microdroid": {"path": ["system/core/init"]},
                                       "resize2fs.microdroid": {"path": ["external/e2fsprogs/resize"]}}))
        manifest.write_text('<manifest><project path="system/core" name="core" revision="1"/>'
                            '<project path="external" name="other" revision="2"/>'
                            '<project path="external/e2fsprogs" name="e2fsprogs" revision="3"/></manifest>')
        with patch.multiple(inv, ELF_INVENTORY=inv.inventory_hash(files), MODULE_INFO=inv.sha256(modules.read_bytes()),
                            MANIFEST=inv.sha256(manifest.read_bytes())):
            origins = inv.microdroid_origins(files, self.root)
            self.assertEqual(origins[init]["module"], "init_first_stage.microdroid")
            self.assertEqual(origins[tool], dict(module="resize2fs.microdroid", directory="external/e2fsprogs/resize",
                                                 project="e2fsprogs", revision="3"))
            result = {"avf": {"microdroid": {"elfSha256": files}}}
            args = [str(self.root), "--work", str(self.root), "--microdroid-inputs", str(self.root)]
            with patch.object(inv, "inspect", return_value=result) as scan, patch("sys.stdout", new=StringIO()) as out:
                inv.main([*args, "--expect", "full"])
                scan.assert_called_once_with(self.root.resolve(), self.root.resolve(), True)
                self.assertEqual(json.loads(out.getvalue())["avf"]["microdroid"]["origins"], origins)
            for changed in ({init: files[init]}, {**files, tool: files[init]}, {**files, "extra": files[init]}):
                with self.assertRaisesRegex(ValueError, "ELF inventory"):
                    inv.microdroid_origins(changed, self.root)
            for path in (manifest, modules):
                original = path.read_bytes()
                path.write_bytes(b"changed")
                with self.assertRaisesRegex(ValueError, path.name):
                    inv.microdroid_origins(files, self.root)
                path.write_bytes(original)

    def test_microdroid_seeder_uses_the_guest_rule(self):
        # Build 17174557 stages only prng_seeder.rc. Use a synthetic path for the binary.
        seeder = virt.SYSTEM + "!/system/bin/prng_seeder"
        files = {seeder: inv.sha256(PROGRAM)}
        modules = self.root / "module-info.json"
        manifest = self.root / "manifest_17174557.xml"
        manifest.write_text('<manifest><project path="system/security" name="platform/system/security" '
                            'revision="1"/></manifest>')
        expected = dict(module="prng_seeder_microdroid", directory="system/security/prng_seeder",
                        project="platform/system/security", revision="1")
        for name in ("prng_seeder", "prng_seeder_microdroid"):
            modules.write_text(json.dumps({name: {"path": ["system/security/prng_seeder"]}}))
            with self.subTest(name=name), patch.multiple(inv, ELF_INVENTORY=inv.inventory_hash(files),
                                                         MODULE_INFO=inv.sha256(modules.read_bytes()),
                                                         MANIFEST=inv.sha256(manifest.read_bytes())):
                self.assertEqual(inv.microdroid_origins(files, self.root)[seeder], expected)

    def test_reduced_images_cannot_claim_microdroid_sources(self):
        with patch.object(inv, "inspect") as scan, patch("sys.stderr", new=StringIO()) as err:
            with self.assertRaises(SystemExit) as exit_code:
                inv.main([str(self.root), "--expect", "reduced", "--microdroid-inputs", str(self.root)])
            self.assertEqual(exit_code.exception.code, 2)
            self.assertIn("--microdroid-inputs requires --expect full", err.getvalue())
            scan.assert_not_called()

    def test_reject_unknown_userdata_and_missing_required_partitions(self):
        self.data.write_bytes(b"unreviewed")
        with self.assertRaisesRegex(ValueError, "userdata"):
            self.scan()
        self.data.write_bytes(b"data")
        for name in ("system_dlkm_a.img", "vendor_b.img"):
            path = self.lp / name
            data = path.read_bytes()
            path.unlink()
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                self.scan()
            path.write_bytes(data)
        (self.lp / "system_ext_a.img").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "system_ext_a.img"):
            self.scan()

    def test_terminal_requires_both_the_pinned_media_and_build(self):
        apk = self.root / check_virt.TERMINAL
        apk.parent.mkdir(parents=True)
        with patch.object(inv, "CIDATA_SHA256", inv.sha256(MEDIA)):
            for data, error in ((terminal(MEDIA + b"x"), "unreviewed"), (terminal(build=b"1\n"), "unreviewed"),
                                (archive(**{"assets/cidata.iso": MEDIA}), "cidata.build_id"),
                                (archive(**{"assets/cidata.build_id": b"16043602\n"}), "cidata.iso"),
                                (terminal(), "arm64 ELF")):
                apk.write_bytes(data)
                with self.subTest(error=error), self.assertRaisesRegex(ValueError, error):
                    inv.terminal_media(self.root, "module")
            apk.unlink()
            apk.symlink_to(self.data)
            with self.assertRaisesRegex(ValueError, "expected one"):
                inv.terminal_media(self.root, "module")

    def test_media_in_another_apk_still_counts_in_a_reduced_build(self):
        self.partitions["product"]["other.apk"] = archive(**{"assets/renamed": MEDIA})
        with patch.object(inv, "CIDATA_SHA256", inv.sha256(MEDIA)):
            with self.assertRaisesRegex(ValueError, "nested VM indicators.*other.apk!/assets/renamed"):
                self.scan()
        with self.assertRaisesRegex(ValueError, "unreviewed ISO image.*assets/renamed"):
            self.scan()

    def test_reject_unknown_archive_or_nested_image(self):
        for path, data, error in (("bad.apk", b"not zip", BadZipFile),
                                  ("bad.iso", b"not ISO", ValueError),
                                  ("bad.img", b"not erofs", ValueError),
                                  ("bad.capex", archive(unrelated=b"wrong"), ValueError),
                                  ("bad.apex", archive(other=b"wrong"), ValueError),
                                  ("bad.gz", b"not gzip", gzip.BadGzipFile)):
            with self.subTest(name=path), self.assertRaises(error):
                inv.Inventory(False).file(path, data)

    def test_check_gzip_in_compressed_apex_and_boot(self):
        self.partitions["vendor"]["module.capex"] = archive(original_apex=apex("com.android.other"))
        report = self.scan()
        self.assertEqual(report["apexes"]["vendor_a.img!/module.capex!/original_apex"], "com.android.other")
        self.boot.append(("vendor_boot.img!/vendor_ramdisk00!/tool.gz",
                          gzip.compress(archive(**{"assets/new": bytes(56) + b"ARM\x64"}))))
        with self.assertRaisesRegex(ValueError, "tool.gz!/tool!/assets/new"):
            self.scan()

    def test_unreadable_nested_and_missing_extraction_abort(self):
        with patch.object(compare, "entries", side_effect=PermissionError("cannot read")):
            with self.assertRaises(PermissionError):
                self.scan()
        with patch.object(compare, "out", return_value=""):
            with self.assertRaisesRegex(ValueError, "missing extracted"):
                self.scan()

    def test_reject_missing_or_duplicate_avf_and_changed_payload(self):
        module = self.partitions["system"].pop("system/apex/core.apex")
        with self.assertRaisesRegex(ValueError, "found 0"):
            self.scan()
        self.partitions["product"]["a.apex"] = module
        self.partitions["vendor"]["b.apex"] = module
        with self.assertRaisesRegex(ValueError, "found 2"):
            self.scan()
        del self.partitions["vendor"]["b.apex"]
        self.payload["etc/unknown"] = b"unexpected"
        with self.assertRaisesRegex(ValueError, "unexpected payloads"):
            self.scan()

    def test_no_result_if_verified_boot_fails_or_inputs_change(self):
        previous = Path.cwd()
        with patch.object(compare, "check_images") as files, patch.object(compare, "tools") as tools, \
                patch.object(compare, "identity", return_value="old") as identity, \
                patch.object(compare, "verified_boot", side_effect=ValueError("unsigned")) as verify, \
                patch.object(inv.Inventory, "scan", return_value={}) as scan:
            with self.assertRaisesRegex(ValueError, "unsigned"):
                inv.inspect(self.root, self.root, False)
            scan.assert_not_called()
            verify.side_effect = None
            verify.return_value = {"key": "test"}
            identity.side_effect = ["old", "new"]
            with self.assertRaisesRegex(ValueError, "images changed"):
                inv.inspect(self.root, self.root, False)
            self.assertEqual(files.call_count, 3)
            self.assertEqual(tools.call_count, 2)
            self.assertEqual(Path.cwd(), previous)
            self.assertEqual(list(self.root.glob("avf-*")), [])

    def test_offline_tools_and_environment_restored_on_missing_cache(self):
        before = os.environ.copy()
        previous = Path.cwd()

        def missing(cache, *, offline):
            self.assertTrue(offline)
            self.assertEqual(cache.parent, self.root / "cache")
            self.assertEqual(Path.cwd().parent, self.root)
            self.assertEqual(Path(os.environ["TMPDIR"]), Path.cwd())
            os.environ.update(PATH="changed", JAVA_HOME="changed")
            raise FileNotFoundError("missing cache")

        with patch.object(compare, "check_images"), patch.object(compare, "tools", side_effect=missing), \
                patch.object(compare, "verified_boot") as verify:
            with self.assertRaisesRegex(FileNotFoundError, "missing cache"):
                inv.inspect(self.root, self.root, False)
            verify.assert_not_called()
        self.assertEqual(dict(os.environ), before)
        self.assertEqual(Path.cwd(), previous)
        self.assertEqual(list(self.root.glob("avf-*")), [])


if __name__ == "__main__":
    unittest.main()
