"""Check the release flow's decisions offline. No Android downloads or real keys."""

import contextlib
import hashlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "Android/Image/release"
sys.path[:0] = [str(TOOL), str(ROOT / "Android/Image/remix")]
import audit
import keys
import release
import target

SECURITY = "build/make/target/product/security/"
FINGERPRINT = "generic/aosp_cf_arm64_only_phone/vsoc_arm64_only:17/CP4A.261205.010/17174557:userdebug/test-keys"


class Scratch(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = Path(directory.name).resolve()

    def write(self, name, text=""):
        path = self.work / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path


class Keys(Scratch):
    def key_folder(self):
        folder = self.work / "keys"
        folder.mkdir(mode=0o700)
        for name in keys.files(*keys.table()):
            (folder / name).write_text("SECRET")
            (folder / name).chmod(0o600)
        return folder

    def test_table_covers_the_platform_keys(self):
        certificates, payloads = keys.table()
        self.assertEqual({c.removeprefix(SECURITY) for c in certificates if c.startswith(SECURITY)},
                         {"testkey", "platform", "shared", "media", "networkstack", "sdk_sandbox", "nfc"})
        self.assertEqual(certificates[SECURITY + "testkey"], "releasekey")
        self.assertEqual((len(certificates), len(payloads)), (60, 42))
        self.assertEqual(len(keys.files(certificates, payloads)), 60 * 2 + 42 + 1)

    def test_refuses_unsafe_folders(self):
        folder = self.key_folder()
        self.assertEqual(keys.check(folder), folder)
        with self.assertRaisesRegex(ValueError, "outside the repository"):
            keys.check(TOOL)
        with self.assertRaisesRegex(ValueError, "outside the repository"):
            keys.create(ROOT / "keys", "test")
        with self.assertRaisesRegex(ValueError, "empty folder"):
            keys.create(folder, "test")
        (folder / "platform.pk8").chmod(0o640)
        with self.assertRaisesRegex(ValueError, "platform.pk8"):
            keys.check(folder)
        (folder / "platform.pk8").unlink()
        with self.assertRaisesRegex(ValueError, "1 keys missing"):
            keys.check(folder)

    def test_open_folder_is_refused(self):
        folder = self.key_folder()
        folder.chmod(0o755)
        with self.assertRaisesRegex(ValueError, "0700"):
            keys.check(folder)

    def test_failed_key_creation_does_not_print_keys(self):
        error = subprocess.CalledProcessError(1, ["openssl", "genrsa"], stderr=b"SECRET")
        with patch.object(keys.subprocess, "run", side_effect=error):
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                keys.create(self.work / "new", "test")
        self.assertNotIn("SECRET", str(caught.exception))
        self.assertEqual(list((self.work / "new").iterdir()), [])

    def test_repository_holds_no_private_key(self):
        tracked = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True).stdout
        for name in tracked.decode().split("\0"):
            path = ROOT / name
            if name and path.is_file():
                self.assertNotEqual(path.suffix, ".pk8", name)
                self.assertNotRegex(path.read_bytes(), rb"-----BEGIN [A-Z ]*PRIVATE KEY-----\s", name)


class Command(Scratch):
    def test_every_key_is_named(self):
        certificates, payloads = keys.table()
        apex = "com.android.adbd.apex"
        plan = {apex: ("packages/modules/adb/apex/com.android.adbd",
                       "packages/modules/adb/apex/com.android.adbd.pem")}
        command = release.sign_command(Path("in.zip"), Path("out.zip"), Path("/k"), plan, certificates, payloads)
        # -d misses APEX keys, nfc and bluetooth, so each mapping is explicit.
        self.assertNotIn("-d", command)
        self.assertEqual(command.count("-k"), 60)
        self.assertIn(f"{SECURITY}nfc=/k/nfc", command)
        self.assertIn(f"{SECURITY}testkey=/k/releasekey", command)
        self.assertIn(f"{apex}=/k/com.android.adbd", command)
        self.assertIn(f"{apex}=/k/com.android.adbd.pem", command)
        for name in ("vbmeta", "boot", "init_boot", "vbmeta_system", "system_other"):
            self.assertEqual(command[command.index(f"--avb_{name}_key") + 1], "/k/avb.pem")
        self.assertEqual(command[-2:], ["in.zip", "out.zip"])

    def test_arguments(self):
        base = [str(self.work), "--keys", str(self.work)]
        with contextlib.redirect_stderr(io.StringIO()):
            for wrong in (base, base + ["--version", "0"], [str(ROOT / "x"), *base[1:], "--version", "1"]):
                with self.assertRaises(SystemExit):
                    release.arguments(wrong)
        self.assertEqual(release.arguments(base + ["--version", "3"]).version, 3)

    def test_composer_option_of_the_repacker_does_not_reach_install(self):
        self.addCleanup(os.chdir, Path.cwd())
        self.addCleanup(os.umask, os.umask(0o022))
        (self.work / "new.apex").touch()
        seen = []

        def stop(archive, args, manifest, directory):
            seen.append((args.composer, manifest["properties"]["system_ext"]["ro.emulatte.composer_sha256"]))
            # payload.install would take the APEX from this option.
            self.assertIsNone(manifest["composer"])
            raise ValueError("stop")

        base = [str(self.work / "out"), "--keys", str(self.work), "--version", "1"]
        for options, note in (([], "Composer: stock, without the resize patch"),
                              (["--composer", str(self.work / "new.apex")], f"Composer: {self.work}/new.apex")):
            with patch.dict(os.environ), patch("keys.check"), patch("remix.stamp") as stamp, \
                    patch("remix.prepare"), patch("packages.build"), patch("release.prepare_tree", side_effect=stop), \
                    contextlib.redirect_stdout(io.StringIO()) as out, self.assertRaisesRegex(ValueError, "stop"):
                release.main(base + options)
            self.assertIn(note, out.getvalue())
            # A composer the checkout does not pin marks the revision.
            self.assertEqual(stamp.call_args.args[-1], seen[-1][0])
        self.assertEqual(seen, [(None, "stock"), (self.work / "new.apex", hashlib.sha256(b"").hexdigest())])


class Tree(Scratch):
    def test_identity(self):
        text = (f"ro.product.build.fingerprint={FINGERPRINT}\n"
                "ro.product.product.name=aosp_cf_arm64_only_phone\n"
                "ro.product.vendor.device=vsoc_arm64_only\n"
                "ro.soc.model=vsoc_arm64_only\n"
                "ro.vendor.build.type=userdebug\n"
                "ro.build.flavor=generic_system-userdebug\n"
                "ro.build.version.incremental=17174557\n"
                "ro.build.version.sdk=37\n"
                "# ro.build.type=userdebug\n")
        self.assertEqual(target.identify(text, "17174557", 2).splitlines(), [
            "ro.product.build.fingerprint=generic/aosp_player_cf_arm64/player_arm64:17/CP4A.261205.010/"
            "17174557.2:user/test-keys",
            "ro.product.product.name=aosp_player_cf_arm64",
            "ro.product.vendor.device=player_arm64",
            "ro.soc.model=vsoc_arm64_only",
            "ro.vendor.build.type=user",
            "ro.build.flavor=generic_system-user",
            "ro.build.version.incremental=17174557.2",
            "ro.build.version.sdk=37",
            "# ro.build.type=userdebug",
        ])

    def test_properties_turn_debugging_off(self):
        self.write("SYSTEM/build.prop", "ro.debuggable=1\nro.build.type=userdebug\n"
                   "persist.sys.usb.config=adb\ndalvik.vm.lockprof.threshold=500\n")
        self.write("PRODUCT/etc/build.prop", "persist.adb.tcp.port=5555\nro.product.product.name=x\n")
        self.write("VENDOR_BOOT/RAMDISK/prop.default", "ro.debuggable=1\npersist.adb.tcp.port=5555\n"
                   "remote_provisioning.hostname=preprod\n")
        (self.work / "VENDOR_BOOT/RAMDISK/default.prop").symlink_to("prop.default")
        manifest = {"properties": {"vendor": {"remote_provisioning.hostname": None, "ro.new": "1"}}}
        target.set_properties(self.work, "17174557", 1, manifest)
        self.assertEqual((self.work / "SYSTEM/build.prop").read_text(),
                         "ro.build.type=user\nro.debuggable=0\nro.adb.secure=1\npersist.sys.usb.config=none\n")
        self.assertEqual((self.work / "PRODUCT/etc/build.prop").read_text(), "ro.product.product.name=x\n")
        self.assertEqual((self.work / "VENDOR_BOOT/RAMDISK/prop.default").read_text(), "ro.debuggable=0\n")

    def test_misc_info(self):
        path = self.write("misc_info.txt", "avb_vbmeta_system_dlkm_key_path=test.pem\n"
                          "avb_vbmeta_vendor_dlkm_key_path=test.pem\nhas_pvmfw=true\npvmfw_size=1\n"
                          "avb_pvmfw_add_hash_footer_args=x\nbuild_type=userdebug\n"
                          f"avb_boot_add_hash_footer_args=--prop com.android.build.boot.fingerprint:{FINGERPRINT}\n")
        target.set_misc_info(path, Path("/k/avb.pem"), "17174557", 1)
        text = path.read_text()
        self.assertEqual(text.count("_key_path=/k/avb.pem"), 3)
        self.assertIn("avb_system_other_key_path=/k/avb.pem\n", text)
        self.assertNotIn("pvmfw", text)
        self.assertIn("build_type=user\n", text)
        self.assertIn("aosp_player_cf_arm64/player_arm64:17/CP4A.261205.010/17174557.1:user/", text)
        path.write_text("a=b\n")
        with self.assertRaisesRegex(ValueError, "DLKM"):
            target.set_misc_info(path, Path("/k/avb.pem"), "17174557", 1)

    def test_su_leaves_permissive_mode(self):
        base = "fs/system/system/etc/selinux/"
        cil = self.write(base + "plat_sepolicy.cil", "(type su)\n(typepermissive su)\n(allow su x)\n")
        self.write(base + "mapping/202604.cil", "(m)\n")
        target.enforce_su(self.work / "fs")
        self.assertEqual(cil.read_text(), "(type su)\n(allow su x)\n")
        self.assertEqual((cil.parent / "plat_sepolicy_and_mapping.sha256").read_text(),
                         target.digest(cil.parent, "plat", "202604"))
        # A second permissive domain or none means the input changed.
        with self.assertRaisesRegex(ValueError, "only permissive"):
            target.enforce_su(self.work / "fs")

    def test_removal_list(self):
        names = target.removed()
        self.assertEqual(len(names), len(set(names)))
        for name in ("SYSTEM/xbin/su", "SYSTEM_EXT/bin/set_adb.sh", "SYSTEM_EXT/etc/init/set_adb.rc",
                     "SYSTEM/apex/com.android.apex.cts.shim.apex"):
            self.assertIn(name, names)
        self.write("SYSTEM/xbin/su")
        target.remove(self.work, ["SYSTEM/xbin/su"])
        with self.assertRaises(FileNotFoundError):
            target.remove(self.work, ["SYSTEM/xbin/su"])


class Plan(Scratch):
    def tree(self, certificate="platform"):
        self.write("SYSTEM/app/A/A.apk")
        self.write("VENDOR/apex/b.apex")
        self.write("IMAGES/ignored.apk")
        self.write("META/apkcerts.txt", f'name="A.apk" certificate="{SECURITY}{certificate}.x509.pem" '
                   f'private_key="{SECURITY}{certificate}.pk8" partition="system"\n')
        self.write("META/apexkeys.txt", 'name="b.apex" public_key="k.avbpubkey" private_key="k.pem" '
                   'container_certificate="k.x509.pem" container_private_key="k.pk8" partition="vendor"\n')
        return self.work

    def test_plan_and_missing_keys(self):
        certificates = {SECURITY + "platform": "platform", "k": "k"}
        self.assertEqual(target.signing_plan(self.tree(), certificates, {"k.pem": "k"}),
                         {"b.apex": ("k", "k.pem")})
        with self.assertRaisesRegex(ValueError, "payload key for b.apex"):
            target.signing_plan(self.tree(), certificates, {})
        with self.assertRaisesRegex(ValueError, "certificate for A.apk"):
            target.signing_plan(self.tree("other"), certificates, {"k.pem": "k"})
        self.tree()
        self.write("META/apexkeys.txt", 'name="b.apex" public_key="PRESIGNED" private_key="PRESIGNED" '
                   'container_certificate="PRESIGNED" container_private_key="PRESIGNED"\n')
        with self.assertRaisesRegex(ValueError, "PRESIGNED"):
            target.signing_plan(self.work, certificates, {"k.pem": "k"})

    def test_apexes_with_one_name_share_a_key(self):
        names = {"ranchu.apex": "composer", "drm.apex": "composer", "other.apex": "other"}
        plan = {"ranchu.apex": ("c", "one"), "drm.apex": ("c", "one"), "other.apex": ("c", "two")}
        target.same_name_same_key(plan, names)
        plan["drm.apex"] = ("c", "two")
        with self.assertRaisesRegex(ValueError, "composer need one payload key"):
            target.same_name_same_key(plan, names)

    def test_own_apks_get_the_platform_key(self):
        path = self.write("apkcerts.txt", 'name="Stock.apk" certificate="x"\n')
        manifest = {"apps": [{"name": "EmulatteGuestService", "partition": "system_ext"}], "overlays": []}
        target.register(path, manifest)
        self.assertEqual(path.read_text().splitlines()[1],
                         f'name="EmulatteGuestService.apk" certificate="{SECURITY}platform.x509.pem" '
                         f'private_key="{SECURITY}platform.pk8" partition="system_ext"')
        with self.assertRaisesRegex(ValueError, "already has"):
            target.register(path, manifest)


class Search(Scratch):
    def test_finds_every_form_of_a_published_key(self):
        modulus = bytes(range(17, 17 + 200)) + os.urandom(56)
        certificate = b"certificate"
        patterns = audit.needles({"testkey": modulus}, {"platform": certificate})
        sha = audit.hashlib.sha256(certificate).digest()
        forms = {"raw": modulus, "hex": modulus.hex().encode(),
                 "pem": b"x" + audit.base64.b64encode(b"ab" + modulus),
                 "digest": sha.hex(":").upper().encode()}
        for name, data in forms.items():
            path = self.work / "tree" / name
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(b"\0\n\xff" + data + b"\0")
        (self.work / "tree/clean").write_bytes(os.urandom(4096))
        before = Path.cwd()
        os.chdir(self.work)
        try:
            hits = audit.search(patterns, Path("tree"))
        finally:
            os.chdir(before)
        self.assertEqual(hits, {("raw", "testkey"), ("hex", "testkey"), ("pem", "testkey"),
                                ("digest", "platform")})

    def test_locked_test_key_does_not_prompt(self):
        with patch.object(audit, "run") as run:
            run.return_value.stdout = ""
            self.assertIsNone(audit.pem_modulus("locked.pem", "rsa"))
        self.assertIs(run.call_args.kwargs["stdin"], subprocess.DEVNULL)
        self.assertIn("-passin", run.call_args.args[0])

    def test_only_listed_leftovers_pass(self):
        virt = "system/system/apex/com.android.virt.apex"
        allowed = {("product/app/webview/webview.apk", "platform certificate"), (virt, "testkey_rsa4096 key"),
                   (virt + "!/etc/u-boot.bin", "testkey_rsa4096 key")}
        self.assertEqual(audit.unexpected(allowed), [])
        bad = {("system/system/app/A.apk", "platform"), (virt, "platform")}
        self.assertEqual(audit.unexpected(allowed | bad), sorted(bad))


if __name__ == "__main__":
    unittest.main()
