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
from zipfile import ZIP_DEFLATED, ZipFile

ROOT = Path(__file__).resolve().parents[2]
IMAGE = ROOT / "Android/Image"
TOOL = IMAGE / "release"
sys.path[:0] = [str(TOOL), str(IMAGE / "remix")]
import audit
import compare
import composer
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
        mappings = {command[i + 1] for i, arg in enumerate(command) if arg == "-k"}
        self.assertEqual(mappings, {f"{old}=emulatte-keys/{new}" for old, new in certificates.items()})
        self.assertIn(f"{SECURITY}testkey=emulatte-keys/releasekey", command)
        self.assertIn(f"{apex}=/k/com.android.adbd", command)
        self.assertIn(f"{apex}=/k/com.android.adbd.pem", command)
        for name in ("vbmeta", "boot", "init_boot", "vbmeta_system", "system_other"):
            self.assertEqual(command[command.index(f"--avb_{name}_key") + 1], "/k/avb.pem")
        self.assertEqual(command[-2:], ["in.zip", "out.zip"])

    def test_key_alias_lasts_only_for_the_signer(self):
        before = Path.cwd()
        self.addCleanup(os.chdir, before)
        os.chdir(self.work)
        folder = self.work / "private name"
        folder.mkdir()
        self.write("private name/releasekey.x509.pem", "public")
        self.write("private name/releasekey.pk8", "private")
        Path("ota").mkdir()
        alias = Path("ota/emulatte-keys")

        def run(command, *, cwd, **options):
            self.assertEqual(cwd, "ota")
            self.assertTrue(alias.is_symlink())
            self.assertEqual(alias.resolve(), folder)
            base = next(value.split("=")[1] for value in command if value.startswith(SECURITY + "testkey="))
            self.assertEqual((Path(cwd) / (base + ".x509.pem")).read_text(), "public")
            self.assertEqual((Path(cwd) / (base + ".pk8")).read_text(), "private")
            if status is None:
                raise OSError("failed to start")
            return subprocess.CompletedProcess(command, status)

        for status in (None, 1, 0):
            with self.subTest(status=status), patch("release.subprocess.run", side_effect=run):
                unsigned = self.write("unsigned.zip")
                if status == 0:
                    release.sign(folder, {}, Path("log"), True)
                else:
                    with self.assertRaisesRegex(OSError if status is None else ValueError,
                                                "failed to start" if status is None else "signing failed"):
                        release.sign(folder, {}, Path("log"), True)
                self.assertEqual(unsigned.exists(), status != 0)
                self.assertFalse(os.path.lexists(alias))
                self.assertEqual((folder / "releasekey.pk8").read_text(), "private")

    def test_never_replaces_an_existing_key_alias(self):
        before = Path.cwd()
        self.addCleanup(os.chdir, before)
        os.chdir(self.work)
        self.write("unsigned.zip")
        Path("ota").mkdir()
        alias = Path("ota/emulatte-keys")
        alias.symlink_to("missing")
        with patch("release.subprocess.run") as run, self.assertRaises(FileExistsError):
            release.sign(self.work / "keys", {}, Path("log"), True)
        run.assert_not_called()
        self.assertEqual(os.readlink(alias), "missing")

    def test_arguments(self):
        base = [str(self.work), "--keys", str(self.work)]
        with contextlib.redirect_stderr(io.StringIO()):
            for wrong in (base, base + ["--version", "0"], [str(ROOT / "x"), *base[1:], "--version", "1"],
                          base + ["--version", "3", "--rollback", "4"], base + ["--version", "3", "--rollback", "0"]):
                with self.assertRaises(SystemExit):
                    release.arguments(wrong)
        args = release.arguments(base + ["--version", "3"])
        self.assertEqual((args.version, args.rollback), (3, 3))
        self.assertEqual(release.arguments(base + ["--version", "3", "--rollback", "2"]).rollback, 2)


class ReleaseNumber(Scratch):
    def test_a_used_number_stops_before_the_build(self):
        text = '{"android": {"fingerprint": "a/b/c:17/ID/17174557.%d:user/release-keys"}}'
        work = self.work / "out"
        work.mkdir()
        (work / "player-x.facts.json").write_text(text % 4)
        manifest = self.work / "manifest.json"
        manifest.write_text(text % 5)
        base = [str(work), "--keys", str(self.work), "--earlier", str(manifest), "--version"]
        with patch("keys.check"), patch("remix.pins", side_effect=ValueError("next step")):
            for number, error in ((4, "player-x.facts.json already has"), (5, "manifest.json already has"),
                                  (6, "next step")):
                with self.assertRaisesRegex(ValueError, error):
                    release.main(base + [str(number)])


class Composer(Scratch):
    STAMP = "ro.emulatte.composer_sha256"

    def run_until_install(self, options):
        """Run main up to the point where prepare_tree would install the payload."""
        before, mask = Path.cwd(), os.umask(0o022)
        built = self.work / "built.apex"
        built.write_bytes(b"built")
        seen = []

        def install(archive, args, manifest, directory):
            # The stamp of the composer comes after the build. Before it, nothing knows the APEX.
            self.assertNotIn(self.STAMP, manifest["properties"]["system_ext"])
            self.features = manifest["properties"]["system_ext"]["ro.emulatte.features"]
            with patch("composer.build", return_value=built) as build, \
                    patch("release.apex_name", return_value="composer"):
                release.obtain_composer(manifest, args.work / "cache/composer")
            seen.append((manifest["composer"], build.call_args, manifest["properties"]["system_ext"][self.STAMP]))
            raise ValueError("stop")

        def stamp(manifest, build, path, apex):
            # Stands in for remix.stamp, which reads Git.
            manifest["properties"].setdefault("system_ext", {})["ro.emulatte.features"] = "milestones"
            seen.append(apex)

        base = [str(self.work / "out"), "--keys", str(self.work), "--version", "1"]
        try:
            with patch.dict(os.environ), patch("keys.check"), patch("remix.stamp", side_effect=stamp), \
                    patch("remix.prepare"), patch("packages.build"), \
                    patch("release.prepare_tree", side_effect=install), \
                    contextlib.redirect_stdout(io.StringIO()) as out, self.assertRaisesRegex(ValueError, "stop"):
                release.main(base + options)
        finally:
            # main works in a folder that is gone by now.
            os.chdir(before)
            os.umask(mask)
        unpinned, (option, build, stamped) = seen
        return option, build, stamped, unpinned, out.getvalue()

    def test_only_the_lab_image_advertises_the_log_stream(self):
        self.run_until_install([])
        self.assertEqual(self.features, "milestones")
        *_, output = self.run_until_install(["--lab-only-keep-log-stream"])
        self.assertEqual(self.features, "milestones lab-log-stream")
        self.assertIn("without consent", output)

    def test_default_is_the_composer_of_the_development_image(self):
        patches = [IMAGE / "goldfish-hwc3.patch"]
        option, build, stamped, unpinned, output = self.run_until_install([])
        # The repacker's own build, with its cache below the work directory as the repacker has it.
        self.assertEqual(build.args, ({"patches": patches, "apex": self.work / "built.apex"},
                                      self.work / "out/cache/composer"))
        # payload.install takes the APEX from here, as it does in the repacker.
        self.assertEqual(option, {"patches": patches, "apex": self.work / "built.apex"})
        # The stamp is the hash of what was built, which a development image reports too. The
        # build has compared it with the checkout's pin, so it cannot mark the revision.
        self.assertEqual(stamped, hashlib.sha256(b"built").hexdigest())
        self.assertIsNone(unpinned)
        self.assertIn("Composer: built here from the pinned source with goldfish-hwc3.patch", output)
        self.assertIn("\nBuild the composer\n", output)
        self.assertIn(f"{self.STAMP}={stamped}\n", output)

    def test_given_and_stock_composers_build_nothing(self):
        given = self.work / "new.apex"
        given.write_bytes(b"given")
        option, build, stamped, unpinned, output = self.run_until_install(["--composer", str(given)])
        self.assertEqual((option, build), ({"apex": given}, None))
        self.assertEqual(stamped, hashlib.sha256(b"given").hexdigest())
        # A composer the checkout does not pin marks the revision.
        self.assertEqual(unpinned, given)
        self.assertIn(f"Composer: {given}, as --composer asks", output)
        option, build, stamped, unpinned, output = self.run_until_install(["--stock-composer"])
        self.assertEqual((option, build, stamped, unpinned), (None, None, "stock", None))
        self.assertIn("Composer: stock, as --stock-composer asks", output)
        self.assertNotIn("Build the composer", output)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            release.arguments([str(self.work), "--keys", str(self.work), "--version", "1",
                               "--composer", str(given), "--stock-composer"])

    def test_payload_without_a_composer_patch_keeps_stock(self):
        loaded = release.payload.load(release.PAYLOAD)
        loaded["composer"] = None
        with patch("payload.load", return_value=loaded):
            option, build, stamped, unpinned, output = self.run_until_install([])
        self.assertEqual((option, build, stamped, unpinned), (None, None, "stock", None))
        self.assertIn("Composer: stock. The payload names no composer patch.", output)

    def test_given_composer_must_be_the_ranchu_apex(self):
        given = self.work / "new.apex"
        names = {given: "com.android.hardware.other",
                 Path("fs") / composer.APEX: "com.android.hardware.graphics.composer"}
        manifest = {"composer": {"apex": given}, "properties": {}}
        with patch("release.apex_name", side_effect=names.get), \
                self.assertRaisesRegex(ValueError, "another APEX name"):
            release.obtain_composer(manifest, self.work / "cache")
        self.assertEqual(manifest["properties"], {})

    def test_signing_must_leave_the_composer_files_alone(self):
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.work)
        given = self.work / "built.apex"
        files = {composer.SERVICE: "service", "lib64/libdrm.so": "library", "etc/hwc3.rc": "init"}

        def extract(*command):
            self.assertEqual(command[0], "deapexer")
            self.assertEqual(command[-3:-1], ("extract", given))
            for name, data in files.items():
                self.write(f"{command[-1]}/{name}", data)

        def signed(**changes):
            folder = Path("audit/apex") / (composer.APEX + "!")
            release.shutil.rmtree("audit", ignore_errors=True)
            for name, data in {**files, **changes}.items():
                if data is not None:
                    self.write(f"{folder}/{name}", data)

        with patch("images.call", side_effect=extract) as call, contextlib.redirect_stdout(io.StringIO()) as out:
            signed()
            release.verify_composer({"apex": given})
            self.assertIn(f"has the files of {given}", out.getvalue())
            for changes in ({composer.SERVICE: "stock"}, {"lib64/libdrm.so": None}, {"bin/extra": "tool"}):
                signed(**changes)
                with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "does not carry the files"):
                    release.verify_composer({"apex": given})
            # An APEX without the service is no composer, even if signing kept it as it was.
            del files[composer.SERVICE]
            signed()
            with self.assertRaisesRegex(ValueError, "does not carry the files"):
                release.verify_composer({"apex": given})
            # A stock release has nothing to compare.
            call.reset_mock()
            release.verify_composer(None)
            call.assert_not_called()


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

    def test_build_number_does_not_change_android_or_rollback_versions(self):
        for build in ("17", "2026", "12", "05", "1796428800"):
            with self.subTest(build=build):
                def properties(number):
                    fingerprint = f"generic/aosp_player_cf_arm64/player_arm64:17/CP4A.261205.010/{number}:user/test-keys"
                    description = f"generic_system-user 17 CP4A.261205.010 {number} test-keys"
                    return (f"ro.product.build.fingerprint={fingerprint}\n"
                            f"ro.build.description={description}\n"
                            f"ro.build.display.id={description}\n"
                            f"ro.vendor.build.version.incremental={number}\n"
                            "ro.build.id=CP4A.261205.010\n"
                            "avb_boot_add_hash_footer_args=--prop com.android.build.boot.os_version:17 "
                            f"--prop com.android.build.boot.fingerprint:{fingerprint} "
                            "--prop com.android.build.boot.security_patch:2026-12-05 --rollback_index 1796428800\n")

                expected = properties(build + ".3")
                self.assertEqual(target.identify(properties(build), build, 3), expected)
                self.assertEqual(target.identify(expected, build, 3), expected)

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
                          f"avb_boot_add_hash_footer_args=--prop com.android.build.boot.fingerprint:{FINGERPRINT}"
                          " --rollback_index 100\n" +
                          "".join(f"{name}=--rollback_index 100\n" for name in
                                  sorted(target.ROLLBACK - {"avb_boot_add_hash_footer_args"})))
        self.assertEqual(target.set_misc_info(path, Path("/k/avb.pem"), "17174557", 1, 1), 101)
        text = path.read_text()
        self.assertEqual(text.count("_key_path=/k/avb.pem"), 3)
        self.assertIn("avb_system_other_key_path=/k/avb.pem\n", text)
        self.assertNotIn("pvmfw", text)
        self.assertIn("build_type=user\n", text)
        self.assertIn("aosp_player_cf_arm64/player_arm64:17/CP4A.261205.010/17174557.1:user/", text)
        path.write_text("".join(f"{name}=--rollback_index 100\n" for name in sorted(target.ROLLBACK)))
        with self.assertRaisesRegex(ValueError, "DLKM"):
            target.set_misc_info(path, Path("/k/avb.pem"), "17174557", 1, 1)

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
    def test_compressed_packages_cannot_drop_out_of_the_audit(self):
        self.write("IMAGES/ignore.capex")
        self.write("META/ignore.capex")
        self.assertEqual(list(target.packages(self.work)), [])
        self.write("system/apex/unexpected.capex", "compressed")
        for check in (lambda: list(target.packages(self.work)),
                      lambda: audit.signers(self.work, self.work / "keys"),
                      lambda: compare.Reader().packages(self.work, self.work, {})):
            with self.assertRaisesRegex(ValueError, "compressed APEX: system/apex/unexpected.capex"):
                check()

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


class LabPackages(Scratch):
    def test_renamed_lab_apk_is_refused_even_with_a_release_key(self):
        self.write("fs/system/app/Renamed.apk")
        self.write("keys/release.x509.pem")
        with patch.object(audit, "der", return_value=b"cert"), \
                patch.object(audit.packages, "certificate", return_value=hashlib.sha256(b"cert").hexdigest()), \
                patch.object(audit, "check_output") as package:
            for name in ("org.local.emulatte.lab", "org.local.emulatte.lab.game", "org.local.emulatte.lab.search",
                         "org.local.emulatte.lab.other.fixture"):
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, "lab fixture"):
                    package.return_value = name + "\n"
                    audit.signers(self.work / "fs", self.work / "keys")
            package.return_value = "org.local.emulatte.labels\n"
            self.assertEqual(audit.signers(self.work / "fs", self.work / "keys"),
                             {"system/app/Renamed.apk": "release.x509.pem"})


class LabFeatures(Scratch):
    def setUp(self):
        super().setUp()
        self.fs = self.work / "fs"
        self.apex = self.work / "apex"
        self.props = self.write("fs/system_ext/etc/build.prop", "ro.emulatte.features=keyboard milestones\n")
        self.policy = self.write("fs/system_ext/etc/selinux/system_ext_sepolicy.cil",
                                 "(allow player_guest_app self (vsock_socket (read)))\n")
        self.write("fs/vendor/etc/init/other.rc", "# service seriallogging /bin/x\nservice seriallogging2 /bin/y\n")
        self.write("fs/system_ext/etc/permissions/guest.xml",
                   (IMAGE.parent / "GuestService/privapp-permissions-org.local.emulatte.guest.xml").read_text())
        apk = self.write("fs/system_ext/priv-app/EmulatteGuestService/EmulatteGuestService.apk")
        self.apk = apk
        with ZipFile(apk, "w") as guest:
            guest.writestr("classes.dex", b"Lorg/local/emulatte/guest/GuestApplication;")
        self.badging = "uses-permission: name='android.permission.REBOOT'\n"

        def dump(command, text):
            self.assertEqual(command, ["aapt2", "dump", "badging", apk])
            return self.badging

        mock = patch("audit.check_output", side_effect=dump)
        mock.start()
        self.addCleanup(mock.stop)

    def check(self, **options):
        audit.check_lab_features(self.fs, self.apex, **options)

    def test_clean_image(self):
        self.write("fs/product/etc/permissions/other.xml", """
            <permissions><privapp-permissions package="other">
                <permission name="android.permission.CREATE_VIRTUAL_DEVICE"/>
            </privapp-permissions></permissions>""")
        self.check()

    def test_seriallogging_in_any_init_script(self):
        for name in ("fs/vendor/etc/init/renamed.rc", "apex/service.apex!/etc/init.rc"):
            with self.subTest(name=name):
                path = self.write(name, "  service seriallogging /system/bin/logcat -b all\n")
                with self.assertRaisesRegex(ValueError, "seriallogging"):
                    self.check()
                with self.assertRaisesRegex(ValueError, "marker"):
                    self.check(lab_log_stream=True)
                path.unlink()

    def test_lab_log_stream_needs_explicit_option_and_matching_image(self):
        self.props.write_text("ro.emulatte.features=milestones lab-log-stream\n")
        with self.assertRaisesRegex(ValueError, "lab-log-stream"):
            self.check()
        with self.assertRaisesRegex(ValueError, "seriallogging"):
            self.check(lab_log_stream=True)
        self.write("fs/vendor/etc/init/seriallogging.rc", "service seriallogging /system/bin/logcat\n")
        self.check(lab_log_stream=True)
        with self.assertRaisesRegex(ValueError, "seriallogging"):
            self.check()
        self.write("fs/product/etc/build.prop", "ro.emulatte.features=keyboard vdm milestones\n")
        with self.assertRaisesRegex(ValueError, "vdm"):
            self.check(lab_log_stream=True)

    def test_vdm_feature_without_permissions(self):
        self.props.write_text("ro.emulatte.features=keyboard\tvdm milestones\n")
        with self.assertRaisesRegex(ValueError, "ro.emulatte.features.*vdm"):
            self.check()

    def test_vdm_allowlist_without_feature(self):
        grants = IMAGE.parent / "GuestService/vdm/privapp-permissions-org.local.emulatte.guest-vdm.xml"
        self.write("fs/system_ext/etc/permissions/renamed.xml", grants.read_text())
        with self.assertRaisesRegex(ValueError, "vdm permission android.permission.REQUEST_COMPANION_SELF_MANAGED"):
            self.check()

    def test_vdm_apk_permissions_without_feature_or_grants(self):
        for name in ("REQUEST_COMPANION_SELF_MANAGED", "REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING",
                     "CREATE_VIRTUAL_DEVICE", "ADD_TRUSTED_DISPLAY", "SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE"):
            with self.subTest(name=name):
                self.badging = f"uses-permission: name='android.permission.{name}'\n"
                with self.assertRaisesRegex(ValueError, "vdm permissions.*" + name):
                    self.check()

    def test_swipe_lock_in_secondary_dex_without_lab_permissions(self):
        with ZipFile(self.apk, "a", ZIP_DEFLATED) as guest:
            guest.writestr("classes2.dex", b"\x00Lorg/local/emulatte/guest/SwipeLock;\x00")
        with self.assertRaisesRegex(ValueError, "SwipeLock"):
            self.check()

    def test_trace_patch_without_swipe_lock_in_secondary_dex(self):
        with ZipFile(self.apk, "a", ZIP_DEFLATED) as guest:
            guest.writestr("classes2.dex", b"\x00log.tag.EmulatteLabLabels\x00")
        with self.assertRaisesRegex(ValueError, "EmulatteLab.*classes2.dex"):
            self.check()

    def test_capture_permissions_absent_from_development_manifest(self):
        self.write("Android/GuestService/vdm/AndroidManifest.xml", "<manifest/>")
        clean = self.badging
        with patch.object(audit, "__file__", self.work / "Android/Image/release/audit.py"):
            self.check()
            for name in ("CAPTURE_VIDEO_OUTPUT", "CAPTURE_SECURE_VIDEO_OUTPUT",
                         "RECORD_SENSITIVE_CONTENT", "ADD_MIRROR_DISPLAY"):
                for tag in ("uses-permission", "uses-permission-sdk-23"):
                    with self.subTest(name=name, tag=tag):
                        self.badging = f"{tag}: name='android.permission.{name}'\n"
                        with self.assertRaisesRegex(ValueError, "vdm permissions.*" + name):
                            self.check()
                self.badging = clean
                with self.subTest(name=name, tag="privapp-permissions"):
                    grant = self.write("fs/product/etc/permissions/capture.xml", f"""
                        <permissions><privapp-permissions package="org.local.emulatte.guest">
                            <permission name="android.permission.{name}"/>
                        </privapp-permissions></permissions>""")
                    with self.assertRaisesRegex(ValueError, "grants.*" + name):
                        self.check()
                    grant.unlink()

    def test_vdm_gpu_rule_without_feature(self):
        self.policy.write_text("(allow player_guest_app gpu_device (chr_file (open read write ioctl)))\n")
        with self.assertRaisesRegex(ValueError, "vdm.*gpu_device"):
            self.check()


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
