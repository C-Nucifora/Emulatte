"""Run with python3 -B Tests/Android/test_remix.py. No Android downloads needed."""

import contextlib
import hashlib
import io
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from xml.etree import ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
IMAGE = ROOT / "Android/Image"
TOOL = IMAGE / "remix"
sys.path[:0] = [str(TOOL), str(IMAGE / "composer")]
import build as composer_build
import composer
import images
import payload
import policy
import product
import remix
import raw_super


class Scratch(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        # macOS keeps temporary folders behind the /var symlink, which the input cache rejects.
        self.work = Path(directory.name).resolve()


class RawSuper(Scratch):
    def setUp(self):
        super().setUp()
        self.image = self.work / "super.img"
        # liblp geometry, one nonzero fill, a hole, a second partition and a trailing hole.
        first = bytes(4096) + b"gDla".ljust(4096, b"x")
        second = b"partition".ljust(4096, b"y")
        # APFS can allocate a shorter trailing gap in full.
        tail_bytes = 16 << 20
        self.expanded = first + b"abcd" * 1024 + bytes(2 << 20) + second + bytes(tail_bytes)
        self.sparse = struct.pack("<I4H4I", 0xed26ff3a, 1, 0, 28, 12, 4096, len(self.expanded) // 4096, 5, 0)
        for kind, blocks, data in ((0xcac1, 2, first), (0xcac2, 1, b"abcd"), (0xcac3, 512, b""),
                                   (0xcac1, 1, second), (0xcac3, tail_bytes // 4096, b"")):
            self.sparse += struct.pack("<2H2I", kind, 0, blocks, 12 + len(data)) + data
        self.image.write_bytes(self.sparse)

    def test_conversion_preserves_partition_bytes_and_holes(self):
        with patch.object(raw_super.subprocess, "run"):
            digest = raw_super.convert(self.work)
        self.assertEqual(self.image.read_bytes(), self.expanded)
        self.assertEqual(digest, hashlib.sha256(self.expanded).hexdigest())
        self.assertEqual(self.image.stat().st_size, len(self.expanded))
        self.assertLess(self.image.stat().st_blocks * 512, len(self.expanded))
        with patch.object(raw_super.subprocess, "run"), self.assertRaisesRegex(ValueError, "no conversion"):
            raw_super.convert(self.work)
        self.assertEqual(self.image.read_bytes(), self.expanded)

    def test_retry_only_removes_private_conversion_files(self):
        stale = Path(tempfile.mkdtemp(dir=self.work, prefix=".raw-super-"))
        (stale / "super.img").write_bytes(b"partial")
        unrelated = self.work / ".raw-super-backup"
        unrelated.mkdir(mode=0o700)
        (unrelated / "super.img").write_bytes(b"keep")
        extra = self.work / ".raw-super-abcdefgh"
        extra.mkdir(mode=0o700)
        (extra / "note").touch()
        (extra / "super.img").touch()
        (self.work / ".raw-super-12345678").symlink_to(unrelated, target_is_directory=True)
        linked = self.work / ".raw-super-87654321"
        linked.mkdir(mode=0o700)
        (linked / "super.img").symlink_to(unrelated / "super.img")
        log = io.StringIO()
        with patch.object(raw_super.subprocess, "run"), contextlib.redirect_stderr(log):
            raw_super.convert(self.work)
        self.assertFalse(stale.exists())
        self.assertIn(stale.name, log.getvalue())
        self.assertNotIn("Warning", log.getvalue())
        self.assertEqual((unrelated / "super.img").read_bytes(), b"keep")
        self.assertTrue((extra / "super.img").exists())
        self.assertTrue((linked / "super.img").is_symlink())

    def test_full_allocation_warns_with_allocated_and_logical_bytes(self):
        log = io.StringIO()
        with contextlib.redirect_stderr(log):
            raw_super.warn_if_dense(SimpleNamespace(st_size=8192, st_blocks=16))
            raw_super.warn_if_dense(SimpleNamespace(st_size=8192, st_blocks=24))
        self.assertIn("8,192 bytes allocated for 8,192 logical bytes", log.getvalue())
        self.assertIn("12,288 bytes allocated for 8,192 logical bytes", log.getvalue())

    def test_failed_conversion_leaves_the_original_alone(self):
        for invalid in (self.sparse[:-1], self.sparse + b"x", self.sparse.replace(b"gDla", b"oops")):
            self.image.write_bytes(invalid)
            with patch.object(raw_super.subprocess, "run"), self.assertRaises(ValueError):
                raw_super.convert(self.work)
            self.assertEqual(self.image.read_bytes(), invalid)
            self.assertEqual(list(self.work.iterdir()), [self.image])

    def test_conversion_refuses_a_signed_store(self):
        (self.work / "installed.json").write_text("{}")
        with self.assertRaisesRegex(ValueError, "development folder"):
            raw_super.convert(self.work)
        self.assertEqual(self.image.read_bytes(), self.sparse)

    def test_repacker_keeps_the_audited_file_and_checks_the_result(self):
        raw = self.work / "super.raw"
        with raw.open("wb") as output:
            output.write(self.expanded[:12288])
            output.seek(2 << 20, os.SEEK_CUR)
            output.write(self.expanded[12288 + (2 << 20):16384 + (2 << 20)])
            output.truncate(len(self.expanded))
        before = raw.stat()
        with patch.object(images, "call") as verify:
            images.finish_super(self.work, raw)
        verify.assert_called_once_with(images.VERIFY, self.work)
        self.assertTrue(os.path.samestat(before, self.image.stat()))
        self.assertEqual(self.image.read_bytes(), self.expanded)
        self.assertLess(self.image.stat().st_blocks * 512, len(self.expanded))

    def test_repacker_stops_on_wrong_contents_size_or_final_check(self):
        raw = self.work / "super.raw"
        for data in (self.expanded.replace(b"partition", b"corrupted"), self.expanded[:-1], self.expanded + b"x"):
            raw.write_bytes(data)
            with self.assertRaises(ValueError):
                images.finish_super(self.work, raw)
            self.assertEqual(self.image.read_bytes(), self.sparse)
        raw.write_bytes(self.expanded)
        with patch.object(images, "call", side_effect=subprocess.CalledProcessError(1, "verify-images.sh")):
            with self.assertRaises(subprocess.CalledProcessError):
                images.finish_super(self.work, raw)


class Inputs(Scratch):
    def test_cache_path_reports_links_and_parent_segments(self):
        folder = self.work / "folder"
        folder.mkdir()
        link = self.work / "link"
        link.symlink_to(folder)
        for path in (link / "file", folder / ".." / "file"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, r"symlinks or '\.\.'"):
                remix.fetch(path, "0" * 64, "", offline=True)

    def test_default_build_and_explicit_target(self):
        args = remix.arguments([str(self.work)])
        inputs, images, target = remix.pins(args)
        self.assertEqual(args.build, "17174557")
        self.assertEqual(args.target, "aosp_cf_arm64_only_phone-userdebug")
        self.assertIn(images, inputs)
        self.assertIn(target, inputs)
        explicit = remix.arguments(["--build", args.build, "--target", args.target, str(self.work)])
        self.assertEqual(remix.pins(args), remix.pins(explicit))

    def test_guest_skips_image_and_ota_tools(self):
        args = remix.arguments([str(self.work), "--guest-only"])
        inputs, images, target = remix.pins(args)
        self.assertIn(target, inputs)
        self.assertFalse({images, "keys/rsa4096.pem.b64", "otatools.zip"} & inputs.keys())

    def test_unknown_build_and_target(self):
        for flags in (["--build", "123"], ["--target", "other-userdebug"]):
            with self.assertRaisesRegex(ValueError, "no pins"):
                remix.pins(remix.arguments([str(self.work), *flags]))

    def test_invalid_arguments(self):
        for args in ([], [str(ROOT)], [str(TOOL / "work")], [str(self.work), "--build", "../"],
                     [str(self.work), "--target", "a/b-userdebug"]):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                remix.arguments(args)

    def test_malformed_pins_and_mismatched_url(self):
        config = (TOOL / "inputs.ini").read_text()
        path = self.work / "pins"
        for old, new in (("jdk.tar.gz =", "missing ="), ("android.jar =", "android.jar = bad"),
                         ("https://", "http://"), ("/17174557/", "/999/")):
            path.write_text(config.replace(old, new))
            with self.assertRaises(ValueError):
                remix.pins(remix.arguments([str(self.work)]), path)

    def test_bad_cached_input_is_never_overwritten(self):
        path = self.work / "archive"
        path.write_bytes(b"old")
        with patch("subprocess.run") as run, self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            remix.fetch(path, "0" * 64, "https://example.org/")
        run.assert_not_called()
        self.assertEqual(path.read_bytes(), b"old")

    def test_failed_download_does_not_poison_cache(self):
        path = self.work / "archive"
        url = "https://example.org/"
        digest = hashlib.sha256(b"archive").hexdigest()

        def download(command, **kwargs):
            Path(command[command.index("-o") + 1]).write_bytes(b"archive")

        with patch("subprocess.run", side_effect=download) as run, contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                remix.fetch(path, "0" * 64, url)
            self.assertFalse(path.exists())
            remix.fetch(path, digest, url)
            remix.fetch(path, digest, url)
            self.assertEqual(run.call_count, 2)


class Payload(Scratch):
    def test_guest_only_ignores_unrelated_sources(self):
        data = json.loads((TOOL / "payload.json").read_text())
        data["files"] = [{"source": "missing", "destination": "vendor/etc/missing"}]
        path = self.work / "payload.json"
        path.write_text(json.dumps(data))
        guest = payload.load(path, guest_only=True)
        self.assertEqual([app["name"] for app in guest["apps"]], ["EmulatteGuestService"])
        self.assertFalse(guest["overlays"])
        self.assertFalse(guest["policy"])
        self.assertFalse(guest["vendor_policy"])

    def test_install_extra_partitions(self):
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.work)
        Path("META").mkdir()
        Path("packages").mkdir()
        Path("packages/Extra.apk").write_bytes(b"app")
        Path("packages/Defaults.apk").write_bytes(b"overlay")
        Path("policy.xml").write_text("<config/>")
        Path("grants.xml").write_text('<permissions><privapp-permissions package="example.test">'
                                      '<permission name="A"/></privapp-permissions></permissions>')
        Path("fs/product/etc").mkdir(parents=True)
        Path("fs/product/etc/build.prop").write_text("a=old\n")
        Path("fs/vendor/etc").mkdir(parents=True)
        Path("fs/vendor/etc/policy.xml").write_text("old")
        data = {
            "files": [{"source": Path("policy.xml"), "destination": "vendor/etc/policy.xml"}],
            "properties": {"product": {"a": "new"}},
            "apps": [{"name": "Extra", "package": "example.test", "partition": "product",
                      "allowlist": Path("grants.xml")}],
            "overlays": [{"name": "Defaults", "partition": "product"}],
            "policy": [],
        }
        with patch("policy.compile_policy"):
            self.assertEqual(payload.install(data), {"system_ext", "product", "vendor"})
        self.assertEqual(Path("fs/vendor/etc/policy.xml").read_text(), "<config/>")
        self.assertEqual(Path("fs/product/etc/build.prop").read_text(), "a=new\n")
        self.assertEqual(Path("fs/product/priv-app/Extra/Extra.apk").read_bytes(), b"app")
        self.assertEqual(Path("fs/product/overlay/Defaults.apk").read_bytes(), b"overlay")
        grants = Path("fs/product/etc/permissions/privapp-permissions-example.test.xml")
        self.assertEqual(grants.read_bytes(), Path("grants.xml").read_bytes())
        config = Path("META/product_filesystem_config.txt").read_text()
        self.assertIn("product/priv-app/Extra 0 0 755", config)
        self.assertIn("product/priv-app/Extra/Extra.apk 0 0 644", config)
        self.assertNotIn("build.prop", config)

    def test_composer_option(self):
        text = (TOOL / "payload.json").read_text()
        path = self.work / "payload.json"
        hwc3 = "Android/Image/goldfish-hwc3.patch"

        def load(option):
            data = json.loads(text)
            data["composer"] = option
            path.write_text(json.dumps(data))
            return payload.load(path)["composer"]

        # The development image builds the resize patch by default. null keeps the stock composer.
        self.assertEqual(payload.load(TOOL / "payload.json")["composer"], {"patches": [ROOT / hwc3]})
        self.assertIsNone(payload.load(TOOL / "payload.json", guest_only=True)["composer"])
        self.assertIsNone(load(None))
        both = [hwc3, "Android/Image/goldfish-external-display.patch"]
        self.assertEqual(load({"patches": both}), {"patches": [ROOT / p for p in both]})
        for option in ({}, [], "stock", False, {"patches": []}, {"patches": hwc3}, {"patches": [1]},
                       {"patches": ["Android/Image/missing.patch"]}, {"patches": ["Android/Image"]},
                       {"patches": ["../outside.patch"]}, {"patches": [hwc3], "apex": "prebuilt.apex"}):
            with self.subTest(option=option), self.assertRaises(ValueError):
                load(option)
        data = json.loads(text)
        del data["composer"]
        path.write_text(json.dumps(data))
        with self.assertRaises(ValueError):
            payload.load(path)

    def test_install_replaces_the_stock_composer(self):
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.work)
        Path("META").mkdir()
        stock = Path("fs") / composer.APEX
        stock.parent.mkdir(parents=True)
        stock.write_bytes(b"stock")
        Path("built.apex").write_bytes(b"patched")
        data = {"files": [], "properties": {}, "apps": [], "overlays": [], "policy": [],
                "composer": {"apex": Path("built.apex")}}
        with patch("policy.compile_policy"):
            self.assertEqual(payload.install({**data, "composer": None}), {"system_ext"})
            self.assertEqual(stock.read_bytes(), b"stock")
            self.assertEqual(payload.install(data), {"system_ext", "vendor"})
        self.assertEqual(stock.read_bytes(), b"patched")
        # The stock entry keeps its owner, mode and label.
        self.assertEqual(Path("META/vendor_filesystem_config.txt").read_text(), "")
        # A loose file for the same path would hide which composer the image carries.
        data["files"] = [{"source": Path("built.apex"), "destination": composer.APEX}]
        with patch("policy.compile_policy"), self.assertRaisesRegex(ValueError, "duplicate"):
            payload.install(data)

    def test_checkout_sources(self):
        data = payload.load(TOOL / "payload.json")
        app = next(a for a in data["apps"] if a["name"] == "EmulatteGuestService")
        self.assertEqual(app["source"], ROOT / "Android/GuestService")
        self.assertEqual(app["package"], "org.local.emulatte.guest")
        self.assertIn(app["source"] / "sepolicy/private/player_guest_app.te", data["policy"])
        self.assertIn(ROOT / "Android/Image/input/input-port-associations.xml",
                      [f["source"] for f in data["files"]])

    def test_image_properties_keep_stock_contexts(self):
        data = payload.load(TOOL / "payload.json")
        contexts = ROOT / "Android/GuestService/sepolicy/private/property_contexts"
        self.assertIn(contexts, data["policy"])
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.work)
        target = Path("fs/system_ext/etc/selinux/system_ext_property_contexts")
        target.parent.mkdir(parents=True)
        target.write_text("stock")
        Path("META").mkdir()
        with patch("policy.compile_policy") as compile_policy:
            payload.install(dict(files=[], properties={}, overlays=[], apps=[],
                                 policy=[contexts]))
            compile_policy.assert_called_once_with(Path("fs"), [])
        self.assertEqual(target.read_text(), "stock\n" + contexts.read_text())
        self.assertEqual([line.split() for line in contexts.read_text().splitlines()],
                         [[f"ro.emulatte.{key}", "u:object_r:build_prop:s0", "exact", "string"]
                          for key in ("revision", "payload_sha256", "stock_build", "features",
                                      "composer_sha256")])

    def test_vendor_policy_preserves_stock_rules(self):
        data = payload.load(TOOL / "payload.json")
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.work)
        target = Path("fs/vendor/etc/selinux/vendor_sepolicy.cil")
        target.parent.mkdir(parents=True)
        target.write_text("(type setup_wifi)\n")
        with patch("policy.compile_policy") as compile_policy:
            changed = payload.install(dict(files=[], properties={}, overlays=[], apps=[],
                                           policy=[], vendor_policy=data["vendor_policy"]))
            compile_policy.assert_called_once_with(Path("fs"), [])
        self.assertIn("vendor", changed)
        self.assertEqual(target.read_text(), "(type setup_wifi)\n\n" +
                         policy.translate(data["vendor_policy"][0].read_text()))

    def test_reject_unsafe_destination(self):
        for name in ("/product/file", "product/../escape", "vendor//bad", "system/etc/a", "vendor/*"):
            with self.assertRaises(ValueError):
                payload.destination(name)

    def test_invalid_manifest(self):
        path = self.work / "payload.json"
        for field, value in (("source", "../outside"), ("partition", "data"), ("name", "../app"),
                             ("allowlists", "typo")):
            data = json.loads((TOOL / "payload.json").read_text())
            data["apps"][0][field] = value
            path.write_text(json.dumps(data))
            with self.assertRaises(ValueError):
                payload.load(path)

    def test_properties_replace_all_old_values(self):
        self.assertEqual(payload.properties("# keep\na=1\nb=2\na=3", {"a": "4", "c": "5"}),
                         "# keep\nb=2\na=4\nc=5\n")

    def test_allowlist_keeps_other_packages_and_deduplicates(self):
        old = b"""<permissions><privapp-permissions package="other"/>
            <privapp-permissions package="app"><permission name="A"/></privapp-permissions>
            </permissions>"""
        new = b"""<permissions><privapp-permissions package="app">
            <permission name="A"/><permission name="B"/></privapp-permissions></permissions>"""
        result = payload.merge_allowlist(old, new, "app")
        root = ET.fromstring(result)
        self.assertIsNotNone(root.find("privapp-permissions[@package='other']"))
        self.assertEqual([item.get("name") for item in root.iter("permission")], ["A", "B"])
        self.assertEqual(payload.merge_allowlist(result, new, "app"), result)

    def test_reject_wrong_package_and_denied_permission(self):
        xml = b"""<permissions><privapp-permissions package="app">
            <permission name="A"/></privapp-permissions></permissions>"""
        with self.assertRaises(ValueError):
            payload.merge_allowlist(b"", xml, "other")
        with self.assertRaises(ValueError):
            payload.merge_allowlist(xml, xml.replace(b"<permission ", b"<deny-permission "), "app")


class Composer(Scratch):
    def test_build_runs_the_standalone_build_on_the_unpacked_image(self):
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.work)
        cache = self.work / "cache/composer"
        patches = [IMAGE / "goldfish-hwc3.patch", IMAGE / "goldfish-external-display.patch"]
        with patch("subprocess.run") as run:
            output = composer.build({"patches": patches}, cache)
        self.assertEqual(output, self.work / "composer.apex")
        self.assertEqual(run.call_args.kwargs, {"check": True})
        command = [str(c) for c in run.call_args.args[0]]
        self.assertEqual(command[:3], [sys.executable, "-B", str(IMAGE / "composer/build.py")])
        self.assertTrue(os.access(command[2], os.X_OK))
        # The build's own parser accepts the command and sees the same inputs.
        args = composer_build.arguments(command[3:])
        self.assertEqual((args.cache, args.patches, args.apex), (cache, patches, output))
        self.assertEqual(args.stock_apex, Path("fs") / composer.APEX)
        self.assertEqual(args.otatools, self.work / "ota")
        self.assertEqual(args.system_lib64, Path("fs/system/system/lib64"))
        # The repacker and the standalone build name the same APEX.
        self.assertEqual(Path(composer.APEX).name, composer_build.apex.NAME)

    def test_verify_reads_back_the_composer(self):
        fs = self.work / "fs"
        (fs / composer.APEX).parent.mkdir(parents=True)
        (fs / composer.APEX).write_bytes(b"patched")
        (fs / "vendor/etc").mkdir()
        for name in product.STOCK_AUDIO:
            (fs / "vendor/etc" / name).touch()
        built = self.work / "built.apex"
        built.write_bytes(b"patched")
        manifest = {"remove_files": [], "files": [], "overlays": [], "properties": {}, "composer": {"apex": built}}
        images.verify_settings(fs, manifest)
        built.write_bytes(b"other")
        with self.assertRaisesRegex(ValueError, "wrong composer"):
            images.verify_settings(fs, manifest)
        images.verify_settings(fs, {**manifest, "composer": None})


class Policy(Scratch):
    def test_append_te_cil_and_contexts(self):
        te, cil, contexts = [self.work / name for name in ("app.te", "extra.cil", "seapp_contexts")]
        te.write_text("# test\ntype demo, domain;\ntypeattribute demo coredomain;\n"
                      "app_domain(demo)\nallow demo self:vsock_socket { read\nwrite };")
        cil.write_text("(type another)")
        contexts.write_text("user=_app name=test domain=demo")
        rules, apps = policy.merge_policy("(type stock)", "original", [te, cil, contexts])
        self.assertTrue(rules.startswith("(type stock)\n(type demo)"))
        self.assertIn("(typeattributeset coredomain (demo))", rules)
        self.assertIn("(type demo_userfaultfd)", rules)
        self.assertIn("(neverallow demo_other_domains demo_userfaultfd", rules)
        self.assertIn("(allow demo self (vsock_socket (read write)))", rules)
        self.assertTrue(rules.endswith("(type another)\n"))
        self.assertEqual(apps, "original\nuser=_app name=test domain=demo\n")

    def test_unknown_or_incomplete_te_fails(self):
        for text in ("other_macro(domain)", "allow app self:file read", "unrecognised;",
                     "allowxperm setup_wifi self:netlink_route_socket nlmsg *;"):
            with self.assertRaises(ValueError):
                policy.translate(text)

    def test_digest_covers_policy_then_mapping(self):
        (self.work / "system_ext_sepolicy.cil").write_bytes(b"policy")
        (self.work / "mapping").mkdir()
        (self.work / "mapping/1.cil").write_bytes(b"map")
        self.assertEqual(policy.policy_digest(self.work, "1"),
                         hashlib.sha256(b"policymap").hexdigest() + "\n")


if __name__ == "__main__":
    unittest.main()
