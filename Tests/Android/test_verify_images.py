"""Run with python3 Tests/Android/test_verify_images.py. No Android tools needed."""

import io
import subprocess
import sys
import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path
from struct import pack, pack_into


ANDROID = Path(__file__).resolve().parents[2] / "Android"
VERIFY = ANDROID / "Image/verify-images.sh"
CHAINS = ("boot", "init_boot", "vbmeta_system", "vbmeta_system_dlkm", "vbmeta_vendor_dlkm")
APK = "SYSTEM_EXT/priv-app/EmulatteGuestService/EmulatteGuestService.apk"
LIB = "libplayerguest_jni.so"
PORTS = "VENDOR/etc/input-port-associations.xml"
ALLOWLIST = "SYSTEM_EXT/etc/permissions/privapp-permissions-org.local.emulatte.guest.xml"
SEPOLICY = "SYSTEM_EXT/etc/selinux/system_ext_sepolicy.cil"
CONTEXTS = "SYSTEM_EXT/etc/selinux/system_ext_seapp_contexts"


def vbmeta(chains=(), flags=0):
    # Unsigned AVB metadata. Descriptors align to 8 bytes, the auxiliary block to 64.
    descriptors = bytearray()
    for slot, partition in enumerate(chains, 1):
        name = partition.encode()
        size = (92 + len(name) + 7) // 8 * 8
        entry = pack(">QQIII64x", 4, size - 16, slot, len(name), 0) + name
        descriptors.extend(entry.ljust(size, b"\0"))
    header = bytearray(256)
    aux = descriptors.ljust((len(descriptors) + 63) // 64 * 64, b"\0")
    pack_into(">4sIIQQ", header, 0, b"AVB0", 1, 0, 0, len(aux))
    pack_into(">Q", header, 104, len(descriptors))
    pack_into(">I", header, 120, flags)
    return header + aux


def with_footer(data):
    metadata = vbmeta()
    footer = pack(">4sIIQQQ28x", b"AVBf", 1, 0, len(data), len(data), len(metadata))
    return data + metadata + footer


def images():
    files = {name: vbmeta() for name in CHAINS[2:]}
    files["vbmeta"] = vbmeta(CHAINS)
    for name, kernel, ramdisk in (("boot", 64, 0), ("init_boot", 0, 4)):
        data = bytearray(8192)
        pack_into("<8sII4xI16xI", data, 0, b"ANDROID!", kernel, ramdisk, 1584, 4)
        if kernel:
            data[4096 + 56:4096 + 60] = b"ARM\x64"
        files[name] = with_footer(data)
    vendor = bytearray(12288)  # v4 header, ramdisk and fragment table, one page each
    pack_into("<8sII8xI", vendor, 0, b"VNDRBOOT", 4, 4096, 4)
    pack_into("<I12xIIII", vendor, 2096, 2128, 108, 1, 108, 0)
    pack_into("<III32s", vendor, 8192, 4, 0, 1, b"platform")
    files["vendor_boot"] = vendor
    files["super"] = bytes(4096) + b"gDla"
    files["userdata"] = bytes(1024) + b"\x10\x20\xf5\xf2"
    return {name + ".img": bytes(data) for name, data in files.items()}


def zipped(entries):
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        for name, data in entries.items():
            archive.writestr(name, data)
    return buffer.getvalue()


def duplicate_member(data, name):
    buffer = io.BytesIO(data)
    with zipfile.ZipFile(buffer, "a") as archive, warnings.catch_warnings():
        warnings.filterwarnings("ignore", "Duplicate name:", UserWarning)
        archive.writestr(name, archive.read(name))
    return buffer.getvalue()


def target_files(files, embedded=True):
    entries = {"IMAGES/" + name: data for name, data in files.items() if name != "super.img"}
    elf = b"\x7fELF\x02\x01" + bytes(12) + b"\xb7\0"
    manifest = "org.local.emulatte.guest".encode("utf-16-le" if embedded else "utf-8")
    apk = {"AndroidManifest.xml": manifest, "classes.dex": b"dex"}
    if embedded:
        apk["lib/arm64-v8a/" + LIB] = elf
        entries["PRODUCT/etc/build.prop"] = "ro.product.product.name=aosp_player_cf_arm64"
    else:
        entries["SYSTEM_EXT/lib64/" + LIB] = elf
        entries["VENDOR/build.prop"] = "ro.product.vendor.name=aosp_player_cf_arm64"
    entries[APK] = zipped(apk)
    entries["SYSTEM/build.prop"] = "ro.build.type=user\nro.debuggable=0\nro.adb.secure=1\n"
    entries[ALLOWLIST] = (ANDROID / "GuestService" / Path(ALLOWLIST).name).read_bytes()
    entries[SEPOLICY] = (
        "(type player_guest_app)\n(allow player_guest_app self (vsock_socket (listen)))")
    entries[CONTEXTS] = "user=_app name=org.local.emulatte.guest domain=player_guest_app"
    entries[PORTS] = (ANDROID / "Image/input/input-port-associations.xml").read_bytes()
    return entries


class VerifyImagesTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        # Keep the developer's avbtool and Android build environment out of the test.
        (self.root / "python3").symlink_to(sys.executable)
        self.folder = self.root / "player images"
        self.folder.mkdir()
        self.archive = self.root / "target files.zip"
        self.files = images()
        for name, data in self.files.items():
            (self.folder / name).write_bytes(data)

    def verify(self, status, *args, env=None):
        run_env = {"PATH": str(self.root)}
        if env:
            run_env.update(env)
        result = subprocess.run(["/bin/bash", VERIFY, *args], env=run_env,
                                cwd=self.root, capture_output=True, text=True)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        if status == 2:
            return result.stderr
        self.assertEqual(result.stderr, "")
        self.assertIn("Metadata checks only.", result.stdout)
        self.assertEqual("FAIL " in result.stdout, status == 1, result.stdout)
        return result.stdout

    def check(self, status, *messages, entries=None, env=None):
        args = [self.folder]
        if entries is not None:
            self.archive.write_bytes(zipped(entries))
            args.append(self.archive)
        report = self.verify(status, *args, env=env)
        for message in messages:
            self.assertIn(message, report)
        return report

    def write_folder(self, overrides=None, remove=()):
        for path in self.folder.iterdir():
            path.unlink()
        for name, data in self.files.items():
            if name not in remove:
                (self.folder / name).write_bytes(data)
        for name, data in (overrides or {}).items():
            (self.folder / name).write_bytes(data)

    def test_usage(self):
        for args in ((), (self.folder, self.folder / "boot.img", "extra")):
            self.assertIn("IMAGE_DIR [TARGET_FILES_ZIP]", self.verify(2, *args))
        self.assertIn("not a folder", self.verify(2, self.folder / "boot.img"))
        self.assertIn("not a file", self.verify(2, self.folder, self.folder))
        (self.root / "python3").unlink()
        self.assertIn("needs python3", self.verify(2, self.folder))

    def test_folder_only(self):
        self.check(0, "boot header v4, arm64 kernel", "vendor boot header v4", "raw liblp",
                   "raw f2fs", "every chained partition", "avbtool not found",
                   "no target_files zip", "0 failed, 0 warnings, 2 not checked")
        self.assertEqual({p.name: p.read_bytes() for p in self.folder.iterdir()}, self.files)

    def test_invalid_files(self):
        (self.folder / "boot.img").unlink()
        (self.folder / "init_boot.img").write_bytes(b"")
        (self.folder / "super.img").unlink()
        (self.folder / "super.img").mkdir()
        (self.folder / "userdata.img").unlink()
        (self.folder / "userdata.img").symlink_to("vbmeta.img")
        self.check(1, "boot.img is missing", "init_boot.img: empty file",
                   "super.img: not a regular file", "userdata.img: symlink", "4 failed")

    def test_sparse_images(self):
        # 1024 skipped four-byte blocks followed by one raw block.
        sparse = (pack("<IHHHHIIII", 0xed26ff3a, 1, 0, 28, 12, 4, 1025, 2, 0)
                  + pack("<HHII", 0xcac3, 0, 1024, 12)
                  + pack("<HHII", 0xcac1, 0, 1, 16) + b"gDla")
        (self.folder / "super.img").write_bytes(sparse)
        (self.folder / "userdata.img").write_bytes(bytes(1080) + b"\x53\xef")
        self.check(0, "sparse liblp", "userdata.img is ext4", "0 failed, 1 warning")
        (self.folder / "boot.img").write_bytes(sparse)
        (self.folder / "super.img").write_bytes(sparse[:-1])
        self.check(1, "boot.img: sparse", "super.img: truncated or inconsistent sparse chunk")

    def test_boot_headers_and_ramdisks(self):
        for name, offset, value in (("boot", 4096 + 56, 0), ("init_boot", 12, 0),
                                    ("vendor_boot", 8192 + 8, 2)):  # recovery only
            with (self.folder / (name + ".img")).open("r+b") as image:
                image.seek(offset)
                image.write(pack("<I", value))
        self.check(1, "not an uncompressed arm64", "init_boot.img: no ramdisk",
                   "no vendor ramdisk data for a normal boot")

    def test_chain_rules(self):
        root = self.folder / "vbmeta.img"
        root.write_bytes(vbmeta(CHAINS + ("vendor_boot",)))
        self.check(1, "chained vendor_boot.img has no AVB footer")
        (self.folder / "vendor_boot.img").write_bytes(with_footer(self.files["vendor_boot.img"]))
        self.check(0, "every chained partition")
        root.write_bytes(vbmeta(CHAINS[:-1] + ("boot", "pvmfw"), flags=1))
        (self.folder / "vbmeta_system.img").write_bytes(vbmeta(["boot"], flags=2))
        self.check(1, "vbmeta.img has flags 1", "chains the same partition twice",
                   "chains 'pvmfw'", "does not chain vbmeta_vendor_dlkm",
                   "vbmeta_system.img has vbmeta flags 2", "vbmeta_system.img chains further")

    def test_invalid_metadata_ranges(self):
        boot = bytearray(self.files["boot.img"])
        pack_into(">Q", boot, len(boot) - 64 + 20, 4096)  # vbmeta inside the kernel
        (self.folder / "boot.img").write_bytes(boot)
        root = vbmeta(CHAINS)
        pack_into(">Q", root, 256 + 8, len(root))  # descriptor longer than its block
        (self.folder / "vbmeta.img").write_bytes(root)
        self.check(1, "AVB footer places vbmeta", "vbmeta descriptor runs past its block",
                   "vbmeta chain not checked")

    def test_matching_archive_layouts(self):
        for embedded in (True, False):
            with self.subTest(embedded=embedded):
                self.check(0, "8 images are byte-identical", "super.img is not compared",
                           "aosp_player_cf_arm64 user build", "no set_adb", "is a priv-app",
                           LIB + " is arm64", "privapp allowlist is present",
                           "SELinux sources map the service", "input ports map all 16",
                           "0 failed, 0 warnings", entries=target_files(self.files, embedded))

    def test_guest_domain_allows_cil_spacing_and_ignores_comments(self):
        entries = target_files(self.files)
        rule = "( allow player_guest_app self ( vsock_socket (listen)))"
        for declaration in ("(type\tplayer_guest_app )", "( type\nplayer_guest_app)"):
            with self.subTest(declaration=declaration):
                entries[SEPOLICY] = declaration + "\n" + rule
                self.check(0, "SELinux sources map the service", "0 failed, 0 warnings", entries=entries)
        for declaration in ("(type player_guest_app_userfaultfd )", "(type player_guest_app extra )",
                            "; (type player_guest_app)", '"(type player_guest_app)"'):
            with self.subTest(declaration=declaration):
                entries[SEPOLICY] = declaration + "\n" + rule
                self.check(1, "does not declare player_guest_app", entries=entries)

    def test_missing_and_mismatched_images(self):
        entries = target_files(self.files)
        del entries["IMAGES/userdata.img"]
        self.check(0, "userdata.img is unmatched", "0 failed, 1 warning", entries=entries)
        entries["IMAGES/boot.img"] = b"X" + self.files["boot.img"][1:]
        entries["IMAGES/init_boot.img"] = b"short"
        self.check(1, "boot.img differs from IMAGES/boot.img",
                   "init_boot.img differs from IMAGES/init_boot.img", entries=entries)

    def test_bad_archive_and_missing_metadata(self):
        self.archive.write_bytes(b"not a zip")
        self.assertIn("could not read target_files", self.verify(1, self.folder, self.archive))
        self.check(1, "no SYSTEM/build.prop", APK + " is missing", LIB + " is in neither",
                   ALLOWLIST + " is missing", PORTS + " is missing", entries={})

    def test_duplicate_archive_member(self):
        for name in ("SYSTEM/build.prop", "IMAGES/boot.img", "AndroidManifest.xml"):
            with self.subTest(name=name):
                entries = target_files(self.files)
                if name == "AndroidManifest.xml":
                    entries[APK] = duplicate_member(entries[APK], name)
                    self.archive.write_bytes(zipped(entries))
                else:
                    self.archive.write_bytes(duplicate_member(zipped(entries), name))
                report = self.verify(1, self.folder, self.archive)
                self.assertIn("duplicate", report.lower())
                self.assertIn(name, report)
                self.assertIn("1 failed,", report)
                if name == "AndroidManifest.xml":
                    self.assertIn("could not check " + LIB + " inside the APK", report)

    def test_build_and_debug_settings(self):
        entries = target_files(self.files)
        entries["VENDOR/build.prop"] = "ro.product.vendor.name=other\nro.vendor.build.type=eng"
        entries["SYSTEM/etc/prop.default"] = "ro.debuggable?=1\nro.debuggable=0\nro.adb.secure=0"
        entries["VENDOR/bin/set_adb"] = b""
        entries["INIT_BOOT/RAMDISK/force_debuggable"] = b""
        self.check(1, "names product other", "sets ro.vendor.build.type=eng",
                   "sets ro.debuggable=1", "sets ro.adb.secure=0", "set_adb turns adb on",
                   "debug ramdisk file", entries=entries)

    def test_guest_and_touch_metadata(self):
        entries = target_files(self.files, embedded=False)
        entries[APK] = zipped({"AndroidManifest.xml": "other.package"})
        entries["SYSTEM_EXT/lib64/" + LIB] = b"wrong architecture"
        entries[ALLOWLIST] = "<permissions/>"
        entries[CONTEXTS] = "# " + entries[CONTEXTS]
        entries["ODM/etc/input-port-associations.xml"] = entries[PORTS]
        entries[PORTS] = "<ports/>"
        self.check(1, "has no manifest naming", "is not an arm64 ELF", "does not allow",
                   "does not put org.local.emulatte.guest", "would replace the vendor file",
                   "does not map the engine", entries=entries)

    def test_short_copies(self):
        for name, size, message in (
            ("boot.img", -1, "chained boot.img has no AVB footer"),
            ("init_boot.img", 5000, "init_boot.img: boot sections need"),
            ("vendor_boot.img", -1, "vendor_boot.img: vendor boot sections need"),
            ("vbmeta.img", -1, "vbmeta.img: truncated vbmeta"),
            ("vbmeta_system.img", -1, "vbmeta_system.img: no AVB0 vbmeta header"),
            ("super.img", 4099, "super.img: no liblp geometry"),
        ):
            with self.subTest(image=name):
                self.write_folder({name: self.files[name][:size]})
                self.check(1, message)

        self.write_folder({"userdata.img": self.files["userdata.img"][:512]})
        self.check(0, "userdata.img has no f2fs or ext4 superblock")
        report = self.check(1, "userdata.img differs from IMAGES/userdata.img",
                            entries=target_files(self.files))
        self.assertNotIn("images are byte-identical", report)

    def test_avbtool_cross_check(self):
        tool = self.root / "fake_avbtool.py"
        tool.write_text(
            "import os, sys\n"
            "image = os.path.basename(sys.argv[sys.argv.index('--image') + 1])\n"
            "mode = os.environ.get('FAKE_AVB_MODE', 'match')\n"
            "if mode == 'fail-child' and image == 'boot.img':\n"
            "    sys.stderr.write('corrupt boot footer\\n')\n"
            "    sys.exit(1)\n"
            "if image == 'vbmeta.img':\n"
            "    names = ('boot', 'init_boot') if mode == 'mismatch' else (\n"
            "        'boot', 'init_boot', 'vbmeta_system', 'vbmeta_system_dlkm', 'vbmeta_vendor_dlkm')\n"
            "    for name in names:\n"
            "        print('    Chain Partition descriptor:\\n      Partition Name: ' + name)\n"
        )
        env = {"AVBTOOL": str(tool)}
        report = self.check(0, "avbtool info_image agrees on the chain",
                            "0 failed, 0 warnings, 1 not checked", env=env)
        self.assertNotIn("avbtool not found", report)
        self.check(1, "avbtool reads a different chain: boot, init_boot",
                   env={**env, "FAKE_AVB_MODE": "mismatch"})
        self.check(1, "avbtool info_image failed: corrupt boot footer",
                   env={**env, "FAKE_AVB_MODE": "fail-child"})

    def test_missing_required_readback_files(self):
        for name in sorted(self.files):
            with self.subTest(missing_image=name):
                self.write_folder(remove=(name,))
                report = self.check(1, name + " is missing", "1 failed, 0 warnings")
                if name == "vbmeta.img":
                    self.assertIn("vbmeta chain not checked, there is no readable vbmeta.img", report)
                if name[:-4] in CHAINS:
                    self.assertNotIn("every chained partition", report)

        self.write_folder()
        required = (
            ("SYSTEM/build.prop", "target_files has no SYSTEM/build.prop",
             "user build with ro.debuggable=0"),
            ("PRODUCT/etc/build.prop", "no product or vendor product name in target_files",
             "user build with ro.debuggable=0"),
            (ALLOWLIST, ALLOWLIST + " is missing", "privapp allowlist is present"),
            (SEPOLICY, SEPOLICY + " is missing", "SELinux sources map the service"),
            (CONTEXTS, CONTEXTS + " is missing", "SELinux sources map the service"),
            (PORTS, PORTS + " is missing", "input ports map all 16"),
        )
        for missing, expected, suppressed in required:
            with self.subTest(missing_archive_file=missing):
                entries = target_files(self.files, embedded=True)
                del entries[missing]
                report = self.check(1, expected, "1 failed, 0 warnings", entries=entries)
                self.assertNotIn(suppressed, report)

        with self.subTest(missing_archive_file=APK):
            entries = target_files(self.files, embedded=False)
            del entries[APK]
            self.check(1, APK + " is missing", LIB + " is arm64",
                       "1 failed, 0 warnings", entries=entries)

        with self.subTest("missing JNI library with a valid APK"):
            entries = target_files(self.files, embedded=False)
            del entries["SYSTEM_EXT/lib64/" + LIB]
            self.check(1, LIB + " is in neither SYSTEM_EXT/lib64 nor the APK",
                       "EmulatteGuestService.apk is a priv-app",
                       "1 failed, 0 warnings", entries=entries)

        with self.subTest("missing AndroidManifest.xml inside APK"):
            entries = target_files(self.files, embedded=False)
            entries[APK] = zipped({"classes.dex": b"dex"})
            self.check(1, "EmulatteGuestService.apk has no manifest naming org.local.emulatte.guest",
                       "1 failed, 0 warnings", entries=entries)

        with self.subTest("missing classes.dex inside APK produces a warning"):
            entries = target_files(self.files, embedded=False)
            entries[APK] = zipped({"AndroidManifest.xml": "org.local.emulatte.guest"})
            self.check(0, "EmulatteGuestService.apk has no classes.dex",
                       "0 failed, 1 warning", entries=entries)

        with self.subTest("missing IMAGES entry produces a warning and withholds byte-identical pass"):
            entries = target_files(self.files, embedded=True)
            del entries["IMAGES/boot.img"]
            report = self.check(0, "IMAGES/boot.img is not in target_files, so boot.img is unmatched",
                                "0 failed, 1 warning", entries=entries)
            self.assertNotIn("images are byte-identical", report)

    def test_only_compare_regular_files_with_target_files(self):
        outside = self.root / "outside.img"
        outside.write_bytes(self.files["userdata.img"])
        entries = target_files(self.files)
        for target in (outside, "vbmeta.img", "missing.img", None):
            with self.subTest(target=target):
                self.write_folder(remove=("userdata.img",))
                if target is not None:
                    (self.folder / "userdata.img").symlink_to(target)
                reason = "userdata.img: symlink" if target is not None else "userdata.img is missing"
                report = self.check(1, reason, "1 failed, 0 warnings", entries=entries)
                self.assertNotIn("userdata.img differs from IMAGES/userdata.img", report)
                self.assertNotIn("images are byte-identical", report)

        # A bad entry must not prevent independent checks of the rest of the folder.
        self.write_folder(remove=("userdata.img",))
        (self.folder / "userdata.img").symlink_to(outside)
        entries["IMAGES/vendor_boot.img"] = b"short"
        self.check(1, "userdata.img: symlink", "vendor_boot.img differs from IMAGES/vendor_boot.img",
                   "2 failed, 0 warnings", entries=entries)


if __name__ == "__main__":
    unittest.main()
