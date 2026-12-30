"""Exercise the pre-signing report with small, local target-files ZIPs."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

TOOL = Path(__file__).resolve().parents[2] / "Android/Image/release"
sys.path[:0] = [str(TOOL), str(Path(__file__).resolve().parent)]
import keys
import source_target
import source_policy_fixture
import system_other
import target

PRODUCT, DEVICE = target.PLAYER
PLATFORM = target.PLATFORM
SECURITY = "build/make/target/product/security/"
DEFAULT = SECURITY + "testkey"
HARDWARE = "hardware/interfaces/apexkey/com.android.hardware"
RRO = f"framework-res__{PRODUCT}__auto_generated_rro_product.apk"
OVERLAY = "EmulatteFrameworkOverlay.apk"
SYSTEM_CERTS = "SYSTEM/etc/security/otacerts.zip"
RECOVERY_CERTS = "VENDOR_BOOT/RAMDISK/system/etc/security/otacerts.zip"
COMPOSER = "com.android.hardware.graphics.composer.ranchu.apex"
COMPOSER_APEX = "VENDOR/apex/" + COMPOSER
COMPOSER_RC = "SYSTEM_EXT/etc/init/emulatte-composer.rc"
COMPOSER_PROP = "ro.emulatte.composer_sha256"
AVF = "SYSTEM/apex/com.android.virt.apex"
AVF_FEATURE = "VENDOR/etc/permissions/features_com.android.virt.xml"
COMPOS = "SYSTEM_EXT/apex/com.android.compos.apex"
SEARCH = "SYSTEM/apex/com.android.appsearch.apex"
MODULE_KEYS = {
    AVF: "packages/modules/Virtualization/build/apex/com.android.virt",
    COMPOS: "packages/modules/Virtualization/build/compos/com.android.compos",
    SEARCH: "packages/modules/AppSearch/com.android.appsearch",
}
SHIM = "SYSTEM/apex/com.android.apex.cts.shim.apex"
MANIFESTS = ("SYSTEM/etc/security/fsverity/BuildManifest.apk",
             "SYSTEM_EXT/etc/security/fsverity/BuildManifestSystemExt.apk")
FRAMEWORK = "SYSTEM/framework/framework-res.apk"
EXT_JAR = "SYSTEM_EXT/framework/service.jar"
GUEST_LINK = "SYSTEM_EXT/priv-app/EmulatteGuestService/lib/arm64/libplayerguest_jni.so"
GUEST_LIBRARY = "SYSTEM_EXT/lib64/libplayerguest_jni.so"
PARTITIONS = "odm odm_dlkm product system system_dlkm system_ext vendor vendor_dlkm"
SLOTS = {"boot": 2, "init_boot": 3, "vbmeta_system": 1, "vbmeta_system_dlkm": 5, "vbmeta_vendor_dlkm": 4}


def composer_script(apex):
    return f"on early-init\n    setprop {COMPOSER_PROP} {hashlib.sha256(apex).hexdigest()}\n"


def player(*, full=True):
    system = ("ro.product.system.name=generic_system\nro.product.system.device=generic\n"
              "ro.build.type=user\nro.build.id=CP4A.261205.010\nro.build.version.incremental=12345\n"
              "ro.build.version.release_or_codename=17\nro.build.tags=test-keys\n"
              "ro.build.version.release=17\nro.build.version.sdk=37\nro.build.version.security_patch=2026-12-05\n"
              "ro.secure=1\nro.debuggable=0\nro.adb.secure=1\n")
    product = (f"ro.product.product.name={PRODUCT}\nro.product.product.device={DEVICE}\n"
               f"ro.product.product.brand=generic\nro.product.build.fingerprint=generic/{PRODUCT}/{DEVICE}"
               ":17/CP4A.261205.010/12345:user/test-keys\n")
    vendor = (f"ro.product.vendor.name={PRODUCT}\nro.product.vendor.device={DEVICE}\n"
              "ro.vendor.build.version.sdk=37\nro.vendor.build.security_patch=2026-12-05\n"
              "ro.vendor.boot_security_patch=2026-12-05\n")
    misc = ("build_type=user\navb_enable=true\navb_building_vbmeta_image=true\ninit_boot=true\nvendor_boot=true\n"
            "avb_vbmeta_system=system product system_ext\navb_vbmeta_system_dlkm=system_dlkm\n"
            "avb_vbmeta_vendor_dlkm=vendor_dlkm\navb_custom_vbmeta_images_partition_list=system_dlkm vendor_dlkm\n"
            "use_dynamic_partitions=true\nbuild_super_partition=true\nsuper_image_in_update_package=true\n"
            f"virtual_ab=true\nab_update=true\ndynamic_partition_list={PARTITIONS}\n"
            "super_partition_groups=system_group vendor_group\n"
            "super_system_group_partition_list=product system system_ext system_dlkm\n"
            "super_vendor_group_partition_list=odm vendor vendor_dlkm odm_dlkm\n")
    misc += "".join(f"avb_{part}_key_path=test.pem\n" for part in ("vbmeta", *SLOTS))
    misc += "".join(f"building_{part}_image=true\n" for part in [*PARTITIONS.split(), "system_other"])
    misc += "".join(f"avb_{part}_rollback_index_location={slot}\n" for part, slot in SLOTS.items())
    misc += "".join(f"{key}=--padding_size 4096 --rollback_index 1796428800\n" for key in sorted(target.ROLLBACK))
    apks = {FRAMEWORK: PLATFORM, "PRODUCT/overlay/" + RRO: DEFAULT,
            "SYSTEM_EXT/overlay/" + OVERLAY: DEFAULT, **dict.fromkeys(MANIFESTS, DEFAULT)}
    for app in ("EmulatteGuestService", "EmulatteLogReader"):
        apks[f"SYSTEM_EXT/priv-app/{app}/{app}.apk"] = PLATFORM
    entries = {
        "SYSTEM/build.prop": system, "PRODUCT/etc/build.prop": product, "VENDOR/build.prop": vendor,
        "META/misc_info.txt": misc, "META/otakeys.txt": DEFAULT + ".x509.pem", "OTA/android-info.txt": "board",
        SYSTEM_CERTS: "replaced", RECOVERY_CERTS: "replaced",
        symlink(GUEST_LINK): b"/system_ext/lib64/libplayerguest_jni.so", GUEST_LIBRARY: b"library",
        "META/apkcerts.txt": "".join(f'name="{Path(p).name}" certificate="{key}.x509.pem" '
                                    f'private_key="{key}.pk8" partition="{p.split("/")[0].lower()}"\n'
                                    for p, key in apks.items()),
        "META/apexkeys.txt": f'name="{COMPOSER}" public_key="key.avbpubkey" private_key="{HARDWARE}.pem" '
                             f'container_certificate="{HARDWARE}.x509.pem" '
                             f'container_private_key="{HARDWARE}.pk8" partition="vendor"\n',
        COMPOSER_APEX: b"composer", "BOOT/kernel": "kernel", "INIT_BOOT/RAMDISK/init": "init",
        "VENDOR_BOOT/RAMDISK/lib/modules/early.ko": "module",
        "VENDOR_BOOT/RAMDISK/prop.default": system + vendor + product + "ro.build.type=user\n",
        "VENDOR/etc/init/seriallogging.rc": "service seriallogging /system/bin/logcat -b all -f /dev/hvc2\n",
        "VENDOR/etc/init/init.cutf_cvm.rc": ("on boot\n    start socket_vsock_proxy\n"
                                             "service socket_vsock_proxy /vendor/bin/socket_vsock_proxy\n"
                                             "service vendor.dumpstate-default /vendor/bin/dumpstate\n"),
        "PRODUCT/etc/init/init.rc": "service tombstone_transmit /product/bin/tombstone_transmit\n",
        "VENDOR/bin/socket_vsock_proxy": "proxy",
        "PRODUCT/bin/tombstone_transmit": "transmit",
        "SYSTEM/bin/logcat": "logcat",
        "SYSTEM/etc/fstab.postinstall": system_other.STOCK,
        "PRODUCT/etc/security/avb/system_other.avbpubkey": "public",
    }
    entries[COMPOSER_RC] = composer_script(entries[COMPOSER_APEX])
    entries["SYSTEM_EXT/etc/build.prop"] = "# system_ext\n"
    if full:
        entries["SYSTEM_EXT/etc/build.prop"] += "ro.config.isolated_compilation_enabled=true\n"
        entries["PRODUCT/etc/build.prop"] += "traced.relay_producer_port=vsock://-1:2010\n"
        entries[AVF_FEATURE] = '<permissions><feature name="android.software.virtualization_framework"/></permissions>'
    for path, key in MODULE_KEYS.items():
        if path == COMPOS and not full:
            continue
        partition = path.split("/")[0].lower()
        tool = ' sign_tool="sign_virt_apex"' if full and path == AVF else ""
        entries[path] = "module"
        entries["META/apexkeys.txt"] += (
            f'name="{Path(path).name}" public_key="{key}.avbpubkey" private_key="{key}.pem" '
            f'container_certificate="{key}.x509.pem" container_private_key="{key}.pk8" '
            f'partition="{partition}"{tool}\n')
    entries.update(source_policy_fixture.player())
    entries.update(dict.fromkeys(apks, "apk"))
    entries.update({name + ".idsig": "signature" for name in MANIFESTS})
    entries[EXT_JAR] = "classes"
    entries.update({name + ".fsv_meta": "metadata" for name in (FRAMEWORK, EXT_JAR)})
    for part in [*PARTITIONS.split(), "system_other"]:
        entries[f"{part.upper()}/file"] = part
        entries[f"IMAGES/{part}.img"] = part
    for part in [*SLOTS, "vendor_boot", "vbmeta", "userdata"]:
        entries[f"IMAGES/{part}.img"] = part
    return entries


def with_shim():
    entries = player()
    entries[SHIM] = "presigned test package"
    entries["META/apexkeys.txt"] += (
        'name="com.android.apex.cts.shim.apex" public_key="PRESIGNED" private_key="PRESIGNED" '
        'container_certificate="PRESIGNED" container_private_key="PRESIGNED" partition="system"\n')
    return entries


def symlink(name):
    link = ZipInfo(name)
    link.external_attr = 0o120777 << 16
    return link


class SourceTarget(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "player target_files.zip"
        self.files = player()

    def write(self):
        with ZipFile(self.path, "w", ZIP_DEFLATED) as archive:
            for name, data in self.files.items():
                archive.writestr(name, data)

    def cli(self, code, *args):
        result = subprocess.run([sys.executable, "-B", TOOL / "source_target.py", self.path, *args],
                                capture_output=True, text=True, cwd=self.path.parent)
        self.assertEqual(result.returncode, code, result.stderr + result.stdout)
        self.assertEqual(result.stderr, "")
        return json.loads(result.stdout)

    def blockers(self):
        self.write()
        return "\n".join(source_target.inspect(self.path)["blockers"])

    def test_source_uses_product_identity_and_reports_actual_overlay_signers(self):
        self.write()
        before = self.path.read_bytes()
        report = self.cli(0)
        self.assertEqual(report["blockers"], [])
        self.assertIn("composer stamp", report["scope"])
        self.assertNotIn("product output", report["scope"])
        self.assertEqual(report["expectedTarget"], "aosp_player_cf_arm64-cp4a-user")
        self.assertEqual(report["build"]["product"], PRODUCT)
        self.assertEqual(report["build"]["device"], DEVICE)
        self.assertEqual(report["build"]["buildNumber"], "12345")
        self.assertEqual(report["build"]["patchLevels"], dict.fromkeys(("system", "vendor", "boot"), "2026-12-05"))
        self.assertEqual(report["targetFilesSha256"], hashlib.sha256(before).hexdigest())
        self.assertEqual(report["userdataSha256"], hashlib.sha256(b"userdata").hexdigest())
        self.assertEqual(report["rollbackIndexes"], dict.fromkeys(target.ROLLBACK, 1796428800))
        self.assertEqual(report["policy"]["mappingVersion"], "202604")
        self.assertEqual(report["policy"]["cilAndMappingSha256"], source_policy_fixture.stamp(self.files))
        signing = report["signing"]
        self.assertEqual(signing["overlays"], {"PRODUCT/overlay/" + RRO: DEFAULT,
                                               "SYSTEM_EXT/overlay/" + OVERLAY: DEFAULT})
        self.assertIn("SYSTEM_EXT/overlay/EmulatteDisplays.apk", signing["absentRepackOverlays"])
        self.assertEqual(signing["nonPlatformRepackOverlays"], ["SYSTEM_EXT/overlay/" + OVERLAY])
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_composer_stamp_tracks_the_whole_pre_signing_apex(self):
        data = b"\x00\xffchanged composer\r\n"
        self.files[COMPOSER_APEX] = data
        self.write()
        report = self.cli(1)
        for name in (COMPOSER_RC, COMPOSER_APEX, COMPOSER_PROP):
            self.assertIn(name, "\n".join(report["blockers"]))
        self.files[COMPOSER_RC] = composer_script(data)
        self.write()
        self.assertEqual(self.cli(0)["composerApexSha256"], hashlib.sha256(data).hexdigest())

    def test_composer_requires_the_exact_generated_script(self):
        script = self.files[COMPOSER_RC]
        digest = hashlib.sha256(self.files[COMPOSER_APEX]).hexdigest()
        for bad in (script.replace("early-init", "boot"), script.replace(digest, digest.upper()),
                    script.replace(digest, "stock"), script.replace("    ", "\t"), script.rstrip(),
                    script.replace("\n", "\r\n"), "# " + script, script * 2, script + "    start other\n"):
            with self.subTest(script=bad):
                self.files[COMPOSER_RC] = bad
                self.assertIn(COMPOSER_RC, self.blockers())

    def test_composer_stamp_needs_both_regular_files_at_their_generated_paths(self):
        for name in (COMPOSER_APEX, COMPOSER_RC):
            with self.subTest(name):
                self.files = player()
                self.files["PRODUCT/" + Path(name).name] = self.files.pop(name)
                self.assertIn(name, self.blockers())
                self.files[symlink(name)] = "/product/" + Path(name).name
                self.assertIn(name, self.blockers())

    def test_no_other_init_command_can_set_the_composer_stamp(self):
        # init loads every regular file directly in etc/init, regardless of suffix.
        for path, script in (
            ("SYSTEM/etc/init/other", self.files[COMPOSER_RC]),
            ("VENDOR/etc/init/other.rc.bak", f'on init\n  "setprop"\t"{COMPOSER_PROP}" other # comment\n'),
            ("PRODUCT/etc/init/other.37rc", "on boot\n    setprop ro.emu\\\r\n  latte.composer_sha256 stale\n"),
            ("VENDOR_BOOT/RAMDISK/init.other.rc", f"service other /bin/x\n    onrestart setprop {COMPOSER_PROP} x\n"),
            ("ODM/etc/init/exec.rc", f"on boot\n    exec -- /system/bin/setprop {COMPOSER_PROP} other\n"),
            ("ROOT/init.other.rc", f"service other /system/bin/setprop {COMPOSER_PROP} other\n"),
        ):
            with self.subTest(path):
                self.files = player()
                self.files[path] = script
                errors = self.blockers()
                self.assertIn(path, errors)
                self.assertIn(COMPOSER_PROP, errors)

    def test_composer_property_cannot_be_preloaded_even_with_the_same_value(self):
        digest = hashlib.sha256(self.files[COMPOSER_APEX]).hexdigest()
        for path, operator in (("SYSTEM/build.prop", "="), ("SYSTEM_EXT/etc/build.prop", "\t = "),
                               ("VENDOR_BOOT/RAMDISK/prop.default", "\t?="), ("ODM/default.prop", " ?= "),
                               ("INIT_BOOT/RAMDISK/system/etc/ramdisk/build.prop", "?="),
                               ("PRODUCT/etc/sku_build.prop", "=")):
            with self.subTest(path):
                self.files = player()
                self.files[path] = self.files.get(path, "") + f"\t{COMPOSER_PROP}{operator}{digest}\r\n"
                errors = self.blockers()
                self.assertIn(path, errors)
                self.assertIn(COMPOSER_PROP, errors)

    def test_composer_check_follows_init_file_and_directory_imports(self):
        self.files["SYSTEM/etc/init/hw/init.rc"] = 'import "/vendor/etc/startup.conf"\n'
        self.files["VENDOR/etc/startup.conf"] = "import /system_ext/etc/boot.d\n"
        path = "SYSTEM_EXT/etc/boot.d/player.inc"
        self.files[path] = "import /vendor/etc/startup.conf\n"
        self.files["SYSTEM_EXT/etc/boot.d/nested/unused"] = f"on boot\n    setprop {COMPOSER_PROP} ignored\n"
        self.assertEqual(self.blockers(), "")
        self.files[path] = f"on early-init\n    setprop {COMPOSER_PROP} other\n"
        self.assertIn(path, self.blockers())

    def test_importing_the_installed_composer_directory_is_not_a_second_writer(self):
        self.files["SYSTEM/etc/init/hw/init.rc"] = "import /system_ext/etc/init\n"
        self.assertEqual(self.blockers(), "")

    def test_composer_check_follows_property_imports_and_filters(self):
        self.files["SYSTEM/build.prop"] += "  import /product/etc/extra.prop\n"
        path = "VENDOR/etc/build.prop.blue"
        self.files[path] = f"  {COMPOSER_PROP}\t?=other\n"
        for key in ("", "ro.emulatte.*", COMPOSER_PROP):
            with self.subTest(key):
                self.files["PRODUCT/etc/extra.prop"] = "import /vendor/etc/build.prop.${ro.boot.sku} " + key
                self.assertIn(path, self.blockers())
        self.files["PRODUCT/etc/extra.prop"] = "import /vendor/etc/build.prop.blue ro.product.*\n"
        self.assertEqual(self.blockers(), "")
        # Android only follows nested imports from unfiltered property files.
        self.files["SYSTEM/build.prop"] += "import /product/etc/filtered ro.emulatte.*\n"
        self.files["PRODUCT/etc/filtered"] = "import /vendor/etc/build.prop.blue\n"
        self.assertEqual(self.blockers(), "")

    def test_composer_references_are_not_assignments(self):
        self.files["SYSTEM/etc/init/other.rc"] = (
            f"# setprop {COMPOSER_PROP} wrong\non property:{COMPOSER_PROP}=*\n"
            f'    write /dev/kmsg "setprop {COMPOSER_PROP} text"\n    setprop {COMPOSER_PROP}.other value\n'
            f"    exec -- /system/bin/log /system/bin/setprop {COMPOSER_PROP} example\n"
            "import /vendor/etc/optional.${ro.hardware}.rc\n")
        self.files["VENDOR/build.prop"] += (
            f" # {COMPOSER_PROP}=comment\nother={COMPOSER_PROP}=text\n{COMPOSER_PROP}.other?=ok\n"
            "import /vendor/etc/optional.prop\n")
        self.files["SYSTEM/etc/unrelated.txt"] = f"{COMPOSER_PROP}=example\n"
        self.assertEqual(self.blockers(), "")

    def test_default_build_requires_full_virtualisation(self):
        for path in (AVF, COMPOS, SEARCH, AVF_FEATURE):
            with self.subTest(path=path):
                self.files = player()
                del self.files[path]
                self.assertIn(path, self.blockers())
        self.files = player()
        self.files["META/apexkeys.txt"] = self.files["META/apexkeys.txt"].replace(' sign_tool="sign_virt_apex"', '')
        self.assertIn("unexpected registration for com.android.virt", self.blockers())
        self.files = player()
        self.files[AVF_FEATURE] = "<permissions>"
        self.assertIn("virtualisation", self.blockers())

    def test_reduced_build_requires_an_explicit_comparison(self):
        self.write()
        report = self.cli(0)["virtualisation"]
        self.assertEqual(report["variant"], "full")
        self.assertEqual(report["targetFiles"]["signTool"], "sign_virt_apex")
        self.assertNotIn("files", report)
        self.cli(1, "--expect-avf", "reduced")
        self.files = player(full=False)
        self.write()
        self.assertIn("virtualisation", " ".join(self.cli(1)["blockers"]))
        reduced = self.cli(0, "--expect-avf", "reduced")["virtualisation"]
        self.assertEqual(reduced["variant"], "reduced")
        self.assertFalse(reduced["targetFiles"]["compOS"])

    def test_service_preview_checks_all_scripts_and_preserves_the_input(self):
        self.write()
        before = self.path.read_bytes()
        plan = self.cli(0)["services"]
        self.assertEqual(plan["seriallogging"]["programAction"], "keep")
        self.assertEqual(plan["socket_vsock_proxy"]["scriptAction"], "edit")
        self.assertEqual(plan["tombstone_transmit"]["scriptAction"], "delete")
        self.assertEqual(self.path.read_bytes(), before)
        self.files["VENDOR_BOOT/RAMDISK/init.extra.rc"] = "on boot\n    start seriallogging\n"
        self.write()
        self.assertIn("VENDOR_BOOT/RAMDISK/init.extra.rc would still start seriallogging",
                      self.cli(1)["blockers"])

    def test_empty_ota_list_selects_only_the_mapped_default(self):
        for value in ("", "  \n", DEFAULT + ".x509.pem"):
            with self.subTest(value):
                self.files["META/otakeys.txt"] = value
                self.write()
                self.assertEqual(self.cli(0)["otaCertificates"],
                                 {SYSTEM_CERTS: ["releasekey.x509.pem"], RECOVERY_CERTS: ["releasekey.x509.pem"]})
        self.files["META/otakeys.txt"] = ""
        self.files["META/misc_info.txt"] += f"default_system_dev_certificate={PLATFORM}\n"
        self.write()
        self.assertEqual(self.cli(0)["otaCertificates"][SYSTEM_CERTS], ["platform.x509.pem"])

    def test_explicit_ota_list_and_partition_specific_extras(self):
        self.files["META/otakeys.txt"] = f"{PLATFORM}.x509.pem\n{DEFAULT}.x509.pem\n"
        self.files["META/misc_info.txt"] += ("default_system_dev_certificate=unused\n"
                                             f"extra_ota_keys={SECURITY}media\n"
                                             f"extra_recovery_keys={SECURITY}shared\n")
        self.write()
        common = ["platform.x509.pem", "releasekey.x509.pem"]
        self.assertEqual(self.cli(0)["otaCertificates"],
                         {SYSTEM_CERTS: common + ["media.x509.pem"], RECOVERY_CERTS: common + ["shared.x509.pem"]})

    def test_ota_names_cannot_skip_the_replacement_table(self):
        for field in ("default_system_dev_certificate", "extra_ota_keys", "extra_recovery_keys"):
            for wrong in ("/private/secret", PLATFORM + ".x509.pem"):
                with self.subTest(field=field, wrong=wrong):
                    self.files = player()
                    self.files["META/otakeys.txt"] = ""
                    self.files["META/misc_info.txt"] += f"{field}={wrong}\n"
                    errors = self.blockers()
                    self.assertIn(field, errors)
                    self.assertNotIn(wrong, errors)
        for value in (PLATFORM, DEFAULT + ".x509.pem " + DEFAULT + ".x509.pem"):
            self.files = player()
            self.files["META/otakeys.txt"] = value
            self.assertIn("META/otakeys.txt", self.blockers())
        self.files = player()
        self.files["META/misc_info.txt"] += f"extra_recovery_keys={DEFAULT}\n"
        self.assertIn("duplicate", self.blockers())

    def test_update_list_and_both_replacement_paths_are_required(self):
        for path in ("META/otakeys.txt", SYSTEM_CERTS, RECOVERY_CERTS):
            with self.subTest(path):
                self.files = player()
                del self.files[path]
                self.assertIn(path, self.blockers())
                link = ZipInfo(path)
                link.external_attr = 0o120777 << 16
                self.files[link] = "target"
                self.assertIn(path, self.blockers())
        self.files = player()
        self.files["BOOT/other/otacerts.zip"] = "third copy"
        self.assertIn("otacerts.zip", self.blockers())

    def test_check_build_number_inside_archive(self):
        self.write()
        self.assertEqual(self.cli(0, "--build-number", "12345")["blockers"], [])
        report = self.cli(1, "--build-number", "12346")
        self.assertIn("expected BUILD_NUMBER '12346', found '12345'", report["blockers"])

    def test_policy_must_match_even_when_the_product_name_and_properties_are_correct(self):
        self.files[source_policy_fixture.BINARY] = source_policy_fixture.compiled(permissive=True)
        self.files[source_policy_fixture.EXT] += b"(typepermissive su)\n"
        self.write()
        report = self.cli(1)
        errors = "\n".join(report["blockers"])
        self.assertIn("permissive domain bitmap", errors)
        self.assertIn("makes su permissive", errors)
        self.assertIn("system_ext_sepolicy_and_mapping.sha256", errors)
        self.assertIn("signing", report)
        self.assertIn("userdataSha256", report)

    def test_ci_phone_renamed_as_player_and_made_non_debuggable(self):
        for name, data in self.files.items():
            if isinstance(name, str) and name.endswith((".prop", ".default", "misc_info.txt")):
                phone = data.replace(PRODUCT, target.STOCK[0]).replace(DEVICE, target.STOCK[1])
                self.files[name] = phone.replace("user", "userdebug")
        self.write()
        report = self.cli(1)
        self.assertEqual(report["build"]["product"], target.STOCK[0])
        self.assertEqual(report["build"]["variant"], "userdebug")
        for field in ("ro.product.product.name", "ro.product.product.device", "ro.build.type", "build_type"):
            self.assertIn(field, "\n".join(report["blockers"]))

    def test_player_properties_do_not_hide_a_repacked_phone_or_debug_policy(self):
        self.files["SYSTEM_EXT/etc/build.prop"] = "ro.emulatte.stock_variant=userdebug\n"
        self.files["SYSTEM_EXT/etc/selinux/userdebug_plat_sepolicy.cil"] = "policy"
        self.files["BOOT/RAMDISK/force_debuggable"] = ""
        errors = self.blockers()
        for problem in ("stock_variant", "userdebug_plat_sepolicy", "force_debuggable"):
            self.assertIn(problem, errors)

    def test_missing_or_empty_inputs(self):
        for path in ("META/misc_info.txt", "META/apkcerts.txt", "META/apexkeys.txt", "BOOT/kernel",
                     "PRODUCT/etc/build.prop", "SYSTEM_EXT/overlay/" + OVERLAY, COMPOSER_APEX, COMPOSER_RC,
                     "IMAGES/userdata.img", "IMAGES/vendor_boot.img", "IMAGES/vbmeta_system_dlkm.img",
                     "IMAGES/odm_dlkm.img", "IMAGES/system_other.img"):
            with self.subTest(path):
                self.files = player()
                self.files[path] = ""
                self.assertIn(path, self.blockers())
        self.files = player()
        del self.files["SYSTEM_DLKM/file"], self.files["INIT_BOOT/RAMDISK/init"]
        errors = self.blockers()
        self.assertIn("SYSTEM_DLKM/", errors)
        self.assertIn("INIT_BOOT/RAMDISK/", errors)

    def test_product_output_detects_stale_files_with_the_same_build_number(self):
        self.write()
        product = self.path.parent / "product out"
        paths = [GUEST_LIBRARY, "SYSTEM_EXT/priv-app/EmulatteGuestService/EmulatteGuestService.apk",
                 "SYSTEM_EXT/priv-app/EmulatteLogReader/EmulatteLogReader.apk"]
        with ZipFile(self.path) as archive:
            for name in paths:
                installed = product / "system_ext" / name.split("/", 1)[1]
                installed.parent.mkdir(parents=True)
                installed.write_bytes(archive.read(name))
        args = ("--build-number", "12345", "--product-out", str(product))
        report = self.cli(0, *args)
        self.assertEqual(set(report["guestFiles"]), set(paths))
        self.assertIn("product output", report["scope"])
        installed.write_bytes(b"old")
        report = self.cli(1, *args)
        self.assertIn(paths[-1], "\n".join(report["blockers"]))
        self.assertNotEqual(report["guestFiles"][paths[-1]]["productSha256"],
                            report["guestFiles"][paths[-1]]["targetFilesSha256"])

    def test_guest_jni_requires_the_exact_absolute_symlink(self):
        link = next(p for p in self.files if isinstance(p, ZipInfo) and p.filename == GUEST_LINK)
        target = self.files.pop(link)
        self.assertIn(GUEST_LINK, self.blockers())
        self.files[GUEST_LINK] = target
        self.assertIn(GUEST_LINK, self.blockers())
        del self.files[GUEST_LINK]
        for bad in (b"", b"../../../../lib64/libplayerguest_jni.so", target.replace(b"jni", b"vdm"), target + b"\n"):
            with self.subTest(target=bad):
                self.files[link] = bad
                self.assertIn(GUEST_LINK, self.blockers())

    def test_guest_jni_destination_must_be_nonempty_and_regular(self):
        del self.files[GUEST_LIBRARY]
        self.assertIn(GUEST_LIBRARY, self.blockers())
        self.files[GUEST_LIBRARY] = b""
        self.assertIn(GUEST_LIBRARY, self.blockers())
        del self.files[GUEST_LIBRARY]
        entry = ZipInfo(GUEST_LIBRARY)
        self.files[entry] = b"library"
        for mode in (0o644, 0o100644):  # ZIP writers can omit the regular file type.
            entry.external_attr = mode << 16
            self.assertEqual(self.blockers(), "", oct(mode))
        for mode in (0o120777, 0o40755):
            entry.external_attr = mode << 16
            self.assertIn(GUEST_LIBRARY, self.blockers(), oct(mode))

    def test_ambiguous_and_damaged_archives(self):
        for path in ("IMAGES/userdata.img", "META/misc_info.txt", "PRODUCT/etc/build.prop",
                     GUEST_LINK, GUEST_LIBRARY, COMPOSER_APEX, COMPOSER_RC):
            self.write()
            with ZipFile(self.path, "a") as archive, self.assertWarns(UserWarning):
                archive.writestr(path, "extra")
            self.assertIn(f"duplicate ZIP entry {path}", source_target.inspect(self.path)["blockers"])
        link = ZipInfo("IMAGES/userdata.img")
        link.external_attr = 0o120777 << 16
        del self.files[link.filename]
        self.files[link] = "other"
        self.assertIn(link.filename, self.blockers())
        self.path.write_bytes(b"broken")
        self.assertIn("zip", self.cli(1)["blockers"][0].lower())

    def test_wrong_identity_or_unsafe_property_in_any_partition(self):
        system = self.files["SYSTEM/build.prop"]
        for key, value in (("ro.product.vendor.device", "other"), ("ro.debuggable", "1"), ("ro.secure", "0"),
                           ("ro.adb.secure", "0"), ("ro.vendor.build.type", "eng"),
                           ("persist.adb.tcp.port", "5555"), ("ro.product.build.version.incremental", "other"),
                           ("service.adb.listen_addrs", "vsock:5555"), ("persist.sys.usb.config", "mtp,adb"),
                           ("remote_provisioning.hostname", "preprod-remoteprovisioning.googleapis.com")):
            with self.subTest(key):
                self.files["VENDOR_BOOT/RAMDISK/prop.default"] = f"{key}?={value}\n" + system
                self.assertIn(key, self.blockers())
        self.files = player()
        self.files["SYSTEM/build.prop"] += "ro.debuggable=1\n"
        self.assertIn("repeats ro.debuggable", self.blockers())

    def test_repeated_identical_partition_settings_are_valid(self):
        self.files["VENDOR/build.prop"] += "ro.virtual_ab.batch_writes=true\n" * 2
        self.assertEqual(self.blockers(), "")
        self.files["META/misc_info.txt"] += "build_type=user\n"
        self.assertIn("repeats build_type", self.blockers())

    def test_mismatched_android_version_or_patch(self):
        for name, key, bad in (("SYSTEM/build.prop", "ro.build.version.release", "16"),
                               ("SYSTEM/build.prop", "ro.build.version.sdk", "36"),
                               ("SYSTEM/build.prop", "ro.build.version.security_patch", "2026-11-05"),
                               ("VENDOR/build.prop", "ro.vendor.build.version.sdk", "36"),
                               ("VENDOR/build.prop", "ro.vendor.boot_security_patch", "2026-11-05"),
                               ("VENDOR/build.prop", "ro.vendor.build.security_patch", "2026-11-05")):
            with self.subTest(key):
                self.files = player()
                lines = [s for s in self.files[name].splitlines() if not s.startswith(key + "=")]
                self.files[name] = "\n".join(lines) + "\n"
                self.assertIn(key, self.blockers())
                self.files[name] += f"{key}={bad}\n"
                self.assertIn(key, self.blockers())

    def test_recovery_checks_every_vendor_sdk_assignment(self):
        path = "VENDOR_BOOT/RAMDISK/prop.default"
        self.files[path] = "ro.vendor.build.version.sdk=36\n" + self.files[path]
        self.assertEqual(self.blockers(), f"{path} sets ro.vendor.build.version.sdk=36")

    def test_packages_must_have_regular_nonempty_contents(self):
        self.files["PRODUCT/app/Missing.apk"] = ""
        self.assertIn("Missing.apk", self.blockers())
        self.files = player()
        link = ZipInfo("SYSTEM/apex/Other.apex")
        link.external_attr = 0o120777 << 16
        self.files[link] = "target"
        self.assertIn("Other.apex", self.blockers())

    def test_build_number_must_survive_the_release_version_rewrite(self):
        def numbered(number):
            return {path: data.replace("12345", number) if isinstance(data, str) else data
                    for path, data in player().items()}

        self.files = numbered("17")
        self.assertEqual(self.blockers(), "")
        for number in ("eng", "12345.1", "", "１２３"):
            with self.subTest(number):
                self.files = numbered(number)
                self.assertIn("BUILD_NUMBER", self.blockers())

    def test_source_build_and_userdata_blockers(self):
        self.files["SYSTEM_EXT/bin/set_adb.sh"] = "setprop"
        self.files["SYSTEM/etc/fstab.postinstall"] = "changed"
        self.files["META/misc_info.txt"] += "userdata_img_with_data=true\n"
        self.files["PRODUCT/etc/build.prop"] = self.files["PRODUCT/etc/build.prop"].replace("12345", "54321")
        errors = self.blockers()
        for problem in ("set_adb", "fstab.postinstall", "userdata_img_with_data", "init would report"):
            self.assertIn(problem, errors)

    def test_super_and_rollback_metadata(self):
        misc = self.files["META/misc_info.txt"]
        for key in ("build_super_partition", "super_image_in_update_package", "use_dynamic_partitions",
                    "avb_enable", "avb_boot_rollback_index_location", "avb_vbmeta_vendor_dlkm_key_path",
                    "building_vendor_image", "avb_vbmeta_system", "avb_custom_vbmeta_images_partition_list"):
            with self.subTest(key):
                self.files["META/misc_info.txt"] = misc.replace(key + "=", "missing=")
                self.assertIn(key, self.blockers())
        self.files["META/misc_info.txt"] = misc.replace("list=odm vendor", "list=vendor")
        self.assertIn("super_partition_groups", self.blockers())
        self.files["META/misc_info.txt"] = misc + "build_type=user\n"
        self.assertIn("repeats build_type", self.blockers())
        for change in ("", "--rollback_index 1", "--rollback_index 1x",
                       "--rollback_index 1 --rollback_index 1796428800"):
            with self.subTest(change):
                self.files["META/misc_info.txt"] = misc.replace("--rollback_index 1796428800", change, 1)
                self.assertIn("rollback", self.blockers())

    def test_registration_drift(self):
        for path, old, new, expected in (
            ("META/apkcerts.txt", DEFAULT, "other", "replacement certificate"),
            ("META/apkcerts.txt", RRO, "renamed.apk", RRO),
            ("META/apexkeys.txt", HARDWARE + ".pem", "PRESIGNED", "replacement payload key"),
            ("META/apexkeys.txt", HARDWARE + ".x509.pem", "other.x509.pem", "replacement certificate"),
            ("META/apexkeys.txt", COMPOSER, "other.apex", COMPOSER),
        ):
            with self.subTest(old):
                self.files = player()
                self.files[path] = self.files[path].replace(old, new)
                self.assertIn(expected, self.blockers())
        for path in ("META/apkcerts.txt", "META/apexkeys.txt"):
            self.files = player()
            self.files[path] *= 2
            self.assertIn("duplicate registration", self.blockers())

    def test_only_installed_packages_and_their_keys_count(self):
        self.files["META/apkcerts.txt"] += 'name="Unused.apk" certificate="PRESIGNED" private_key=""\n'
        registration = self.files["META/apexkeys.txt"].splitlines(keepends=True)[0].replace(COMPOSER, "second.apex")
        self.files["META/apexkeys.txt"] += registration.replace(HARDWARE, "other")
        self.assertEqual(self.blockers(), "")
        self.files["VENDOR/apex/second.apex"] = "uncompressed"
        self.assertIn("second.apex has no replacement", self.blockers())

    def test_framework_coverage_follows_the_partition_and_directory_depth(self):
        covered = ["SYSTEM/etc/boot-image.prof", "SYSTEM/etc/dirty-image-objects",
                   "SYSTEM/etc/preloaded-classes", "SYSTEM/etc/classpaths/test.pb",
                   "SYSTEM/framework/arm64/boot.art", "SYSTEM_EXT/framework/oat/arm64/app.odex"]
        for name in covered:
            self.files[name] = "input"
        for name in ("SYSTEM_EXT/etc/preloaded-classes", "SYSTEM/etc/classpaths/raw.txt",
                     "SYSTEM/framework/extra/arm64/file", "VENDOR/framework/service.jar"):
            self.files[name] = "outside the pinned rules"
        errors = self.blockers()
        for name in covered:
            self.assertIn(name + ".fsv_meta", errors)
            self.files[name + ".fsv_meta"] = "metadata"
        self.assertEqual(self.blockers(), "")
        self.files["VENDOR/framework/service.jar.fsv_meta"] = "extra"
        self.assertIn("VENDOR/framework/service.jar.fsv_meta", self.blockers())

    def test_source_requires_framework_pairs_and_both_build_manifests(self):
        for name in (FRAMEWORK, EXT_JAR, FRAMEWORK + ".fsv_meta", EXT_JAR + ".fsv_meta"):
            with self.subTest(name):
                self.files = player()
                self.files[name] = ""
                self.assertIn(name, self.blockers())
                del self.files[name]
                self.assertIn(name, self.blockers())
        for path in MANIFESTS:
            self.files = player()
            del self.files[path], self.files[path + ".idsig"]
            self.assertIn(path, self.blockers())
        self.files = player()
        del self.files[EXT_JAR], self.files[EXT_JAR + ".fsv_meta"]
        self.assertIn("SYSTEM_EXT", self.blockers())

    def test_framework_links_must_match_and_end_at_a_regular_pair_in_the_same_partition(self):
        name = "SYSTEM/framework/arm64/boot.vdex"
        dest = "../boot.vdex"
        meta = ".fsv_meta"
        self.files["SYSTEM/framework/boot.vdex"] = "boot"
        self.files["SYSTEM/framework/boot.vdex" + meta] = "metadata"
        source, companion = symlink(name), symlink(name + meta)
        self.files[source], self.files[companion] = dest, dest + meta
        self.write()
        before = self.path.read_bytes()
        self.assertEqual(self.cli(0)["fsVerity"],
                         {"system": {"regularPairs": 2, "linkPairs": 1},
                          "system_ext": {"regularPairs": 1, "linkPairs": 0}})
        self.assertEqual(self.path.read_bytes(), before)
        for bad in ("boot.vdex", "../absent", "/SYSTEM/framework/boot.vdex",
                    "../../../" + EXT_JAR, "../../../SYSTEM/framework/boot.vdex"):
            with self.subTest(target=bad):
                self.files[source], self.files[companion] = bad, bad + meta
                self.assertIn(name, self.blockers())
        self.files[source], self.files[companion] = dest, "../framework-res.apk" + meta
        self.assertIn(name, self.blockers())
        self.files[companion] = dest + meta
        del self.files[source]
        self.files[name] = "regular"
        self.assertIn(name, self.blockers())

    def test_only_the_installed_test_shim_and_manifest_pairs_are_set_aside(self):
        self.files = with_shim()
        self.write()
        before = self.path.read_bytes()
        signing = self.cli(0)["signing"]
        delete = {SHIM, *MANIFESTS, *(name + ".idsig" for name in MANIFESTS)}
        self.assertEqual(signing["removeBeforeSigning"], sorted(delete))
        self.assertLessEqual(delete, set(target.removed()))
        self.assertFalse(signing["unmappedCertificates"])
        self.assertFalse(signing["unmappedPayloadKeys"])
        self.assertEqual(self.path.read_bytes(), before)
        tree = self.path.parent / "tree"
        for name, data in self.files.items():
            if isinstance(name, ZipInfo):
                continue  # The package signing plan only needs regular files.
            path = tree / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data if isinstance(data, bytes) else data.encode())
        with self.assertRaisesRegex(ValueError, "no replacement payload key"):
            target.signing_plan(tree, *keys.table())
        target.remove(tree, signing["removeBeforeSigning"])
        expected = {Path(path).name: (key, key + ".pem") for path, key in MODULE_KEYS.items()}
        expected[COMPOSER] = (HARDWARE, HARDWARE + ".pem")
        self.assertEqual(target.signing_plan(tree, *keys.table()), expected)
        for name in delete:
            del self.files[name]
        self.write()
        stripped = self.cli(1)
        self.assertEqual(stripped["signing"]["removeBeforeSigning"], [])
        self.assertTrue(all(any(name in b for b in stripped["blockers"]) for name in MANIFESTS))

    def test_cts_shim_exception_requires_the_exact_registration_and_location(self):
        for field in ("public_key", "private_key", "container_certificate", "container_private_key"):
            with self.subTest(field=field):
                self.files = with_shim()
                name = "META/apexkeys.txt"
                self.files[name] = self.files[name].replace(f' {field}="PRESIGNED"', f' {field}="other"')
                self.assertIn(SHIM, self.blockers())
        self.files = with_shim()
        self.files["META/apexkeys.txt"] = self.files["META/apexkeys.txt"].replace(' partition="system"', '')
        self.assertIn(SHIM, self.blockers())
        self.files = with_shim()
        self.files["SYSTEM/other/" + Path(SHIM).name] = self.files.pop(SHIM)
        self.assertIn("SYSTEM/other/", self.blockers())
        self.files = with_shim()
        self.files["SYSTEM/apex/Unexpected.apex"] = "presigned"
        self.files["META/apexkeys.txt"] += self.files["META/apexkeys.txt"].splitlines()[-1].replace(
            Path(SHIM).name, "Unexpected.apex")
        self.assertIn("Unexpected.apex has no replacement", self.blockers())

    def test_detached_signatures_must_belong_to_a_known_manifest(self):
        for path in MANIFESTS:
            for name in (path, path + ".idsig"):
                with self.subTest(name=name):
                    self.files = with_shim()
                    del self.files[name]
                    self.assertIn(path, self.blockers())
                    self.files[name] = ""
                    self.assertIn(name, self.blockers())
            self.files = with_shim()
            row = self.files["META/apkcerts.txt"].splitlines(keepends=True)
            for change in (lambda line: line.replace(DEFAULT, PLATFORM),
                           lambda line: line.split(' partition=')[0] + "\n"):
                self.files["META/apkcerts.txt"] = "".join(
                    change(line) if Path(path).name in line else line for line in row)
                self.assertIn(path, self.blockers())
        self.files = player()
        self.files["SYSTEM/framework/framework-res.apk.idsig"] = "unexpected"
        self.assertIn("framework-res.apk.idsig", self.blockers())
        self.files = player()
        self.files["PREBUILT_IMAGES/pvmfw_embedded.avbpubkey"] = "key"
        self.assertIn("pvmfw_embedded.avbpubkey", self.blockers())

    def test_known_package_names_cannot_move_even_with_mapped_keys(self):
        for path in (SHIM, *MANIFESTS):
            with self.subTest(path=path):
                self.files = with_shim()
                moved = path.split("/")[0] + "/other/" + Path(path).name
                self.files[moved] = self.files.pop(path)
                if path == SHIM:
                    name = "META/apexkeys.txt"
                    self.files[name] = self.files[name].splitlines()[0] + "\n"
                    self.files[name] += self.files[name].replace(COMPOSER, Path(path).name).replace(
                        'partition="vendor"', 'partition="system"')
                else:
                    del self.files[path + ".idsig"]
                self.assertIn(moved, self.blockers())

    def test_compressed_apex_blocks_release_even_with_both_key_mappings(self):
        self.files["VENDOR/apex/second.capex"] = "compressed"
        registration = self.files["META/apexkeys.txt"].splitlines(keepends=True)[0].replace(COMPOSER, "second.apex")
        self.files["META/apexkeys.txt"] += registration
        self.assertIn("compressed APEX", self.blockers())
        self.files["META/apexkeys.txt"] = self.files["META/apexkeys.txt"].replace(
            registration, registration.replace(HARDWARE, "other"))
        self.write()
        signing = source_target.inspect(self.path)["signing"]
        self.assertEqual(signing["unmappedCertificates"], {"VENDOR/apex/second.capex": "other"})
        self.assertEqual(signing["unmappedPayloadKeys"], {"VENDOR/apex/second.capex": "other.pem"})

    def test_bad_signer_inputs(self):
        for path, old, new, expected in (
            ("META/otakeys.txt", DEFAULT, "unknown", "replacement certificate"),
            ("META/apkcerts.txt", DEFAULT + ".pk8", PLATFORM + ".pk8", "mismatched certificate"),
            ("META/apkcerts.txt", 'partition="product"', 'partition="vendor"', "registered on"),
            ("META/apexkeys.txt", 'public_key="key.avbpubkey" ', "", "malformed registration"),
        ):
            with self.subTest(old):
                self.files = player()
                self.files[path] = self.files[path].replace(old, new)
                self.assertIn(expected, self.blockers())


if __name__ == "__main__":
    unittest.main()
