"""Check the update rules on small made-up releases. No images or Android tools needed."""

import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Android/Image/release"), str(ROOT / "Android/Image/remix")]
import compare

DATA = ("/dev/block/by-name/userdata /data f2fs nodev,inlinecrypt latemount,formattable,"
        "keydirectory=/metadata/vold/metadata_encryption,fileencryption=aes-256-xts:aes-256-hctr2")
METADATA = "/dev/block/by-name/metadata /metadata ext4 nodev wait,check,formattable,first_stage_mount"
PLATFORM, MEDIA, MODULE = "a" * 64, "b" * 64, "c" * 64


def fingerprint(number):
    return f"generic/player/device:17/ID/{number}:user/release-keys"


def made(number=1, patch="2026-12-05"):
    """Return what Reader.read collects, for a tiny release."""
    build = {"ro.build.version.incremental": f"100.{number}", "ro.build.version.release": "17",
             "ro.build.version.release_or_codename": "17", "ro.build.id": "ID", "ro.build.type": "user",
             "ro.build.tags": "release-keys", "ro.build.version.sdk": "37", "ro.build.version.sdk_full": "37.2",
             "ro.build.version.security_patch": patch}
    return {
        "key": "d" * 64, "beside": "d" * 64,
        "signed": {"os_version": "17", "system": patch, "vendor": patch, "boot": patch},
        "indexes": {"vbmeta at 0": 1000 + number, "boot at 2": 1000 + number, "system_other": 1000 + number},
        "props": {
            "system/system/build.prop": dict(build, **{"ro.system.build.fingerprint": fingerprint(f"100.{number}")}),
            "product/etc/build.prop": dict(build, **{
                "ro.product.product.brand": "generic", "ro.product.product.name": "player",
                "ro.product.product.device": "device",
                "ro.product.build.fingerprint": fingerprint(f"100.{number}")}),
            "system_ext/etc/build.prop": {"ro.debuggable": "0", "ro.secure": "1"},
            "vendor/build.prop": {"ro.vendor.build.security_patch": patch, "ro.vendor.boot_security_patch": patch,
                                  "ro.product.first_api_level": "37", "external_storage.projid.enabled": "1"},
        },
        "fstab": {path: [DATA, METADATA] for path in compare.FSTABS},
        "namespaces": {"100": "u:object_r:vold_key:s0", "103": "u:object_r:locksettings_key:s0"},
        "page": 4096, "composer": "9" * 64, "services": ["incidentd", "surfaceflinger", "traced"],
        "packages": {
            "system/system/framework/framework-res.apk":
                dict(name="android", version=37, shared="android.uid.system", signer=PLATFORM),
            "system_ext/priv-app/Settings/Settings.apk":
                dict(name="com.android.settings", version=37, shared="android.uid.system", signer=PLATFORM),
            "system/system/apex/m.apex!app/Media/Media.apk":
                dict(name="com.android.media", version=5, shared=None, signer=MEDIA)},
        "apexes": {"m.apex": dict(name="com.android.m", version=370000, signer=MODULE, payload="e" * 64)},
    }


SETTINGS = "system_ext/priv-app/Settings/Settings.apk"


class Rules(unittest.TestCase):
    def run_rules(self, old, new):
        report, text = compare.Report(), io.StringIO()
        with contextlib.redirect_stdout(text):
            compare.compare(old, new, report)
        return report.failed, text.getvalue()

    def fails(self, change, *checks, old=None):
        """Change a good NEW and expect exactly these checks to fail, each with a reason and a fix."""
        old, new = old or made(1), made(2)
        change(new)
        failed, text = self.run_rules(old, new)
        found = [line.split(":")[0].removeprefix("FAIL  ") for line in text.splitlines() if line.startswith("FAIL")]
        self.assertEqual(found, list(checks), text)
        self.assertEqual((failed, text.count("      Why: "), text.count("      Fix: ")), (len(checks),) * 3)
        return text

    def test_a_good_pair_prints_one_line_for_each_check(self):
        failed, text = self.run_rules(made(1), made(2))
        self.assertEqual(failed, 0, text)
        lines = text.splitlines()
        self.assertTrue(all(line.startswith("PASS  ") for line in lines), text)
        self.assertEqual(len(lines), len({line.split(":")[0] for line in lines}))
        self.assertIn("100.1", text)
        self.assertIn("2 packages in 1 shared users", text)
        # Platform, media, module, its payload and the AVB key.
        self.assertIn("5 different signers with the AVB key", text)

    def test_the_way_back(self):
        failed, text = self.run_rules(made(2), made(1))
        self.assertIn("FAIL  rollback indexes", text)
        self.assertEqual(failed, 1)
        failed, text = self.run_rules(made(2, "2027-01-05"), made(3))
        self.assertEqual(failed, 3, text)
        for name in ("system", "vendor", "boot"):
            self.assertIn(f"FAIL  patch level of {name}: 2027-01-05 became 2026-12-05", text)

    def test_same_release_twice(self):
        failed, text = self.run_rules(made(1), made(1))
        self.assertEqual(failed, 1)
        self.assertIn("FAIL  fingerprint", text)

    def test_keys(self):
        self.fails(lambda new: new.update(key="f" * 64, beside="f" * 64), "AVB key")
        self.fails(lambda new: new.update(beside="f" * 64), "AVB key")
        self.fails(lambda new: new["packages"]["system/system/apex/m.apex!app/Media/Media.apk"].update(signer=PLATFORM),
                   "signers")
        self.fails(lambda new: new["apexes"]["m.apex"].update(payload="f" * 64), "signers")
        self.fails(lambda new: new["apexes"]["m.apex"].update(signer="f" * 64), "signers")

    def test_what_is_gone(self):
        text = self.fails(lambda new: new["packages"].pop(SETTINGS), "packages present")
        self.assertIn("com.android.settings", text)
        self.fails(lambda new: new["apexes"].pop("m.apex"), "APEXes present")
        # A new package or a move to another partition keeps the data.
        new = made(2)
        new["packages"]["product/app/Settings.apk"] = new["packages"].pop(SETTINGS)
        new["packages"]["product/app/New.apk"] = dict(name="new", version=1, shared=None, signer=MEDIA)
        self.assertEqual(self.run_rules(made(1), new)[0], 0)

    def test_shared_users(self):
        self.fails(lambda new: new["packages"][SETTINGS].update(shared=None), "shared user IDs")
        self.fails(lambda new: new["packages"][SETTINGS].update(signer=MEDIA),
                   "signers", "one signer per shared user")
        # A package that joins with another signer stops the boot, even if OLD never had it.
        text = self.fails(lambda new: new["packages"].update(
            {"product/app/New.apk": dict(name="new", version=1, shared="android.uid.system", signer=MEDIA)}),
            "one signer per shared user")
        self.assertIn("2 signers in NEW", text)

    def test_versions(self):
        def prop(key, value):
            def change(new):
                for props in new["props"].values():
                    if key in props:
                        props[key] = value
            return change
        self.fails(prop("ro.build.version.sdk", "36"), "SDK level")
        self.fails(prop("ro.build.version.sdk_full", "37.1"), "full SDK level")
        for key, part, date in (("ro.vendor.build.security_patch", "vendor", "2026-11-05"),
                                ("ro.vendor.boot_security_patch", "boot", "2025-12-31")):
            def lower(new):
                prop(key, date)(new)
                new["signed"][part] = date
            self.fails(lower, f"patch level of {part}")
        # Text order would get this wrong.
        old = made(1)
        prop("ro.build.version.sdk_full", "37.9")(old)
        self.fails(prop("ro.build.version.sdk_full", "37.10"), old=old)
        self.fails(lambda new: new["packages"][SETTINGS].update(version=36), "app versions")
        self.fails(lambda new: new["apexes"]["m.apex"].update(version=369999), "APEX versions")

    def test_rollback_index_of_each_image(self):
        for name in ("vbmeta at 0", "system_other"):
            self.assertIn(name, self.fails(lambda new: new["indexes"].update({name: 5}), "rollback indexes"))
        # The engine keeps one number for each location.
        self.fails(lambda new: new["indexes"].update({"boot at 9": new["indexes"].pop("boot at 2")}), "rollback indexes")

    def test_signed_versions(self):
        for name, value in (("os_version", None), ("os_version", "16"), ("boot", "2026-11-05"), ("vendor", None)):
            text = self.fails(lambda new: new["signed"].update({name: value}), "signed Android version and patch dates")
            self.assertIn(f"the signed one is {value or 'missing'}", text)
        # The engine asks nothing of the release that is there.
        old = made(1)
        old["signed"] = dict.fromkeys(old["signed"])
        self.assertEqual(self.run_rules(old, made(2))[0], 0)

    def test_guidance_names_the_floor_that_keeps_the_way_back(self):
        old = made(4)
        old["indexes"]["boot at 2"] = 1003
        text = compare.guidance(old)
        self.assertIn("--avb-min-rollback 1003 or less", text)
        self.assertIn("lists updates-in-place", text)

    def test_exposure(self):
        def prop(key, value):
            return lambda new: new["props"]["system_ext/etc/build.prop"].update({key: value})
        self.fails(prop("ro.debuggable", "1"), "not debuggable")
        self.fails(prop("ro.secure", "0"), "not debuggable")
        text = self.fails(lambda new: new["services"].append("seriallogging"), "services that report to the host")
        self.assertIn("regains seriallogging", text)
        # Two test releases may both have it.
        old, new = made(1), made(2)
        for one in (old, new):
            one["services"].append("seriallogging")
        self.assertEqual(self.run_rules(old, new)[0], 0)

    def test_disks(self):
        ramdisk, vendor = sorted(compare.FSTABS)
        name = "fstab of userdata and metadata"
        for path in (ramdisk, vendor):
            self.fails(lambda new: new["fstab"].update({path: [DATA.replace("hctr2", "cts"), METADATA]}), name)
            self.fails(lambda new: new["fstab"].pop(path), name)
        self.fails(lambda new: new["fstab"].update({vendor: [METADATA, DATA]}), name)
        self.fails(lambda new: new["fstab"].update({vendor: [DATA]}), name)
        # libfstab reads this one first.
        self.fails(lambda new: new["fstab"].update({f"odm/etc/{compare.FSTAB}": [DATA, METADATA]}), name)
        self.fails(lambda new: new["props"]["vendor/build.prop"].update({"ro.product.first_api_level": "29"}),
                   "disk encryption settings")
        self.fails(lambda new: new["props"]["vendor/build.prop"].update({"ro.crypto.volume.options": "x"}),
                   "disk encryption settings")
        self.fails(lambda new: new["namespaces"].update({"103": "u:object_r:other_key:s0"}), "Keystore namespaces")
        self.fails(lambda new: new.update(page=16384), "page size")

    def test_copies_of_a_property_must_agree(self):
        new = made(2)
        new["props"]["product/etc/build.prop"]["ro.build.version.security_patch"] = "2027-01-05"
        with self.assertRaisesRegex(ValueError, "security_patch is 2026-12-05 in system.*2027-01-05 in product"):
            self.run_rules(made(1), new)


class Facts(unittest.TestCase):
    def export(self, release, *, omit=None):
        stdout = io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for part in ("boot", "init_boot", "vendor_boot", "super", "userdata", "vbmeta",
                         "vbmeta_system", "vbmeta_system_dlkm", "vbmeta_vendor_dlkm"):
                if part != omit:
                    (folder / f"{part}.img").write_text(part)
            previous = Path.cwd()
            try:
                with patch.dict(os.environ), contextlib.redirect_stdout(stdout), \
                        contextlib.redirect_stderr(io.StringIO()), \
                        patch.object(compare, "tools", side_effect=lambda _: print("Downloading OTA tools")), \
                        patch.object(compare.Reader, "read", return_value=release):
                    self.assertEqual(compare.main(["facts", str(folder)]), 0)
            except ValueError:
                self.assertEqual(stdout.getvalue(), "")
                raise
            finally:
                os.chdir(previous)
            return stdout.getvalue(), compare.facts_text(release, folder)

    def test_standalone_facts_print_only_the_release_json(self):
        output, expected = self.export(made(1))
        self.assertEqual(output, expected)

    def test_standalone_facts_reject_incomplete_or_nonrelease_images(self):
        with self.assertRaisesRegex(ValueError, "nine release images"):
            self.export(made(1), omit="userdata")
        for service in compare.services.REMOVED:
            release = made(1)
            release["services"].append(service)
            with self.subTest(service=service), self.assertRaisesRegex(ValueError, service):
                self.export(release)
        for prop, bad in (("ro.secure", "0"), ("ro.debuggable", "1")):
            release = made(1)
            release["props"]["system_ext/etc/build.prop"][prop] = bad
            with self.subTest(prop=prop), self.assertRaisesRegex(ValueError, "debuggable"):
                self.export(release)
        release = made(1)
        release["signed"]["vendor"] = "2026-10-05"
        with self.assertRaisesRegex(ValueError, "signed for another Android"):
            self.export(release)

    def test_every_fact(self):
        release = made(3)
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "vbmeta.img").write_bytes(b"two")
            (folder / "boot.img").write_bytes(b"one")
            facts = json.loads(compare.facts_text(release, folder))
        listing = "".join(f"{name}\0{hashlib.sha256(data).hexdigest()}\n"
                          for name, data in (("boot.img", b"one"), ("vbmeta.img", b"two")))
        self.assertEqual(facts.pop("signersSha256"), compare.signers_digest(release))
        self.assertEqual(facts, {
            "kind": "emulatte-image-facts", "format": 1, "identity": hashlib.sha256(listing.encode()).hexdigest(),
            "android": {
                "avbKeySha256": "d" * 64, "fingerprint": fingerprint("100.3"), "rollbackIndex": 1003,
                "securityPatch": {"system": "2026-12-05", "vendor": "2026-12-05", "boot": "2026-12-05"}},
            "release": 3, "sdk": 37, "osVersion": "17",
            "rollbackIndexes": {"vbmeta at 0": 1003, "boot at 2": 1003, "system_other": 1003},
            "composerServiceSha256": "9" * 64, "virtualizationModule": None,
            "debuggable": False, "secure": True, "watchedServices": ["traced", "incidentd"]})
        release["indexes"]["boot at 2"] = 7
        with self.assertRaisesRegex(ValueError, "different rollback indexes"):
            compare.facts(release)

    def test_the_packager_takes_the_facts(self):
        spec = importlib.util.spec_from_file_location("image_package", ROOT / "Tools/Release/image-package.py")
        packager = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(packager)
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory, "images")
            folder.mkdir()
            files = []
            for name in packager.IMAGE_NAMES:
                (folder / name).write_text(name)
                files.append({"name": name, "sha256": hashlib.sha256(name.encode()).hexdigest()})
            path = Path(directory, "facts.json")
            path.write_text(compare.facts_text(made(3), folder))
            facts = packager.read_facts(path)
        self.assertEqual(facts["identity"], packager.identity(files))
        self.assertEqual(facts["android"]["rollbackIndex"], 1003)

    def test_a_release_number_is_used_once(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            facts, manifest = folder / "player.facts.json", folder / "manifest.json"
            facts.write_text(compare.facts_text(made(2, patch="2027-01-05"), folder))
            manifest.write_text(json.dumps({"sequence": 9, "android": {"fingerprint": fingerprint("100.3")}}))
            compare.refuse_used(1, [facts, manifest])
            compare.refuse_used(100, [facts, manifest])
            for number, name in ((2, facts.name), (3, manifest.name)):
                with self.assertRaisesRegex(ValueError, f"{name} already has release {number}"):
                    compare.refuse_used(number, [facts, manifest])
            for text in ("{}", "[]", "no", '{"android": {"fingerprint": "stock"}}'):
                manifest.write_text(text)
                with self.assertRaisesRegex(ValueError, "no facts file or manifest"):
                    compare.refuse_used(1, [manifest])

    def test_signers_digest(self):
        first = compare.signers_digest(made(1))
        self.assertEqual(first, compare.signers_digest(made(2)))
        moved, resigned = made(2), made(2)
        moved["packages"]["product/app/Settings.apk"] = moved["packages"].pop(SETTINGS)
        resigned["apexes"]["m.apex"]["payload"] = "f" * 64
        self.assertEqual(first, compare.signers_digest(moved))
        self.assertNotEqual(first, compare.signers_digest(resigned))

    def test_facts_that_cannot_be_trusted(self):
        for key, value, error in (("ro.product.build.fingerprint", "other", "init would report"),
                                  ("ro.build.version.incremental", "100", "")):
            release = made(1)
            release["props"]["product/etc/build.prop"][key] = value
            with self.assertRaisesRegex(ValueError, error):
                compare.facts(release)
        stock = made(1)
        for props in stock["props"].values():
            if "ro.build.version.incremental" in props:
                props["ro.build.version.incremental"] = "100"
        with self.assertRaisesRegex(ValueError, "names no release"):
            compare.release_number(stock)

    def test_the_flow_checks_what_it_built(self):
        compare.check_facts(made(3), 3, 1003)
        with self.assertRaisesRegex(ValueError, "release 3"):
            compare.check_facts(made(3), 4, 1003)
        with self.assertRaisesRegex(ValueError, "rollback"):
            compare.check_facts(made(3), 3, 1002)
        built = made(3)
        built["signed"]["system"] = "2026-11-05"
        with self.assertRaisesRegex(ValueError, "system is 2026-12-05, and the signed one is 2026-11-05"):
            compare.check_facts(built, 3, 1003)
        built = made(3)
        built["services"].append("seriallogging")
        with self.assertRaisesRegex(ValueError, "still have seriallogging"):
            compare.check_facts(built, 3, 1003)
        compare.check_facts(built, 3, 1003, ("seriallogging",))
        built = made(3)
        built["props"]["system_ext/etc/build.prop"]["ro.debuggable"] = "1"
        with self.assertRaisesRegex(ValueError, "debuggable"):
            compare.check_facts(built, 3, 1003)

    def test_virtualization_module(self):
        release = made(1)
        self.assertIsNone(compare.facts(release)["virtualizationModule"])
        # The package name counts, whatever the file is called.
        release["apexes"]["renamed.apex"] = dict(release["apexes"]["m.apex"], name="com.android.virt", version=372899999)
        self.assertEqual(compare.facts(release)["virtualizationModule"], 372899999)

    def test_another_composer(self):
        # It is an APEX like any other to the rules. Only the fact tells the two apart.
        old, new = made(1), made(2)
        new["composer"] = "8" * 64
        report = compare.Report()
        with contextlib.redirect_stdout(io.StringIO()):
            compare.compare(old, new, report)
        self.assertEqual(report.failed, 0)
        self.assertNotEqual(compare.facts(old)["composerServiceSha256"], compare.facts(new)["composerServiceSha256"])
        new["composer"] = None
        with self.assertRaisesRegex(ValueError, "composer.ranchu.apex"):
            compare.facts(new)


class Parsers(unittest.TestCase):
    def test_manifest(self):
        android = "    A: http://schemas.android.com/apk/res/android:"
        text = ("N: android=http://schemas.android.com/apk/res/android (line=20)\n  E: manifest (line=20)\n"
                f'{android}sharedUserId(0x0101000b)="android.uid.system" (Raw: "android.uid.system")\n'
                f"{android}versionCode(0x0101021b)=37\n"
                f'{android}versionName(0x0101021c)="17" (Raw: "17")\n'
                '    A: package="android" (Raw: "android")\n'
                "    A: platformBuildVersionCode=99\n"
                "      E: application (line=22)\n"
                f'{android}sharedUserId(0x0101000b)="wrong"\n')
        self.assertEqual(compare.parse_manifest(text), dict(name="android", version=37, shared="android.uid.system"))
        text = text.replace("versionCode(0x0101021b)=37", "versionCode(0x0101021b)=5\n" +
                            f"{android}versionCodeMajor(0x01010576)=2")
        self.assertEqual(compare.parse_manifest(text)["version"], (2 << 32) + 5)
        plain = compare.parse_manifest('  E: manifest (line=1)\n    A: package="x"\n      E: uses-sdk (line=2)\n')
        self.assertEqual(plain, dict(name="x", version=0, shared=None))

    def test_fstab(self):
        text = f"# /dev /data f2fs\n\nsystem /system erofs ro wait\n{DATA.replace(' ', '   ')}\n{METADATA}\n/dev/x /data2 ext4 a b\n"
        self.assertEqual(compare.parse_fstab(text), [DATA, METADATA])

    def test_props(self):
        self.assertEqual(compare.parse_props("# a=1\nb = 2\nc?=3\nd=x=y\n"), {"b": "2", "c": "3", "d": "x=y"})

    def test_cpio(self):
        def entry(name, data, mode=0o100644):
            fields = [0, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0]
            head = b"070701" + b"".join(b"%08X" % n for n in fields) + name.encode() + b"\0"
            return head + bytes(-len(head) % 4) + data + bytes(-len(data) % 4)
        archive = (entry("etc", b"", 0o40755) + entry("etc/a", b"12345") + entry("TRAILER!!!", b"", 0) + bytes(512) +
                   entry("b", b"second archive") + entry("TRAILER!!!", b"", 0))
        self.assertEqual(list(compare.cpio(archive)), [("etc/a", b"12345"), ("b", b"second archive")])

    def test_page_size(self):
        for flag, size in ((0b0010, 4096), (0b0100, 16384), (0b0110, 65536)):
            kernel = bytes(24) + flag.to_bytes(8, "little") + bytes(24) + b"ARM\x64" + bytes(4)
            self.assertEqual(compare.page_size(kernel), size)
        with self.assertRaisesRegex(ValueError, "no arm64 kernel"):
            compare.page_size(bytes(64))

    def test_made_releases_stay_separate(self):
        release = made(1)
        before = copy.deepcopy(release)
        compare.facts(release)
        self.assertEqual(release, before)


if __name__ == "__main__":
    unittest.main()
