"""Inventory the player on top of Cuttlefish and compare both directions offline."""

import contextlib
import hashlib
import io
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from xml.etree import ElementTree as ET

ANDROID = Path(__file__).resolve().parents[2] / "Android"
IMAGE = ANDROID / "Image"
TOOL = IMAGE / "remix"
GUEST = ANDROID / "GuestService"
sys.path[:0] = [str(TOOL), str(IMAGE / "composer")]
import apex
import blueprint
import packages
import payload
import policy
import remix

# Source build only. These select the product, device and build graph. Stock
# stays a userdebug phone with its real fingerprints.
BUILD_ONLY = {
    "PRODUCT_MAKEFILES": "aosp_player_cf_arm64:vendor/emulatte/Image/aosp_player_cf_arm64.mk",
    "COMMON_LUNCH_CHOICES": "aosp_player_cf_arm64-cp4a-user",
    "PRODUCT_NAME": "aosp_player_cf_arm64",
    "PRODUCT_DEVICE": "player_arm64",
    "PRODUCT_SOONG_ONLY": "release_value",
}
# The board rejects these in a user build. Development retains stock adb.
KEEP_ADB = {
    "PRODUCT_PACKAGES": ["set_adb"],
    "PRODUCT_SYSTEM_PROPERTIES": ["service.adb.listen_addrs=vsock:8382,vsock:5555"],
    "PRODUCT_PRODUCT_PROPERTIES": ["persist.adb.tcp.port=5555", "ro.adb.secure=0"],
}
# Cuttlefish 2258630a shared/device.mk and shared/bluetooth/device_vendor.mk.
# These inputs are outside the checkout. Each flag suppresses stock outputs.
OMITTED = {
    "BOARD_HAVE_BLUETOOTH": ("false", [
        "vendor/apex/com.google.cf.bt.apex",
        "vendor/etc/permissions/android.hardware.bluetooth_le.channel_sounding.xml",
    ]),
    "CF_VENDOR_NO_UWB": ("true", [
        "vendor/apex/com.android.hardware.uwb.apex",
        "vendor/etc/permissions/android.hardware.uwb.xml",
        "vendor/overlay/cuttlefish_overlay_uwb_gsi.apk",
        "product/overlay/cuttlefish_overlay_uwb.apk",
    ]),
    "CF_VENDOR_NO_THREADNETWORK": ("true", [
        "vendor/apex/com.android.hardware.threadnetwork.apex",
        "system_ext/priv-app/ThreadNetworkDemoApp/ThreadNetworkDemoApp.apk",
        "system_ext/etc/permissions/privapp-permissions-com.android.threadnetwork.demoapp.xml",
    ]),
}
# Replacing LOCAL_AUDIO_PRODUCT_PACKAGE also drops the stock burst minimum.
OMITTED_PROPERTIES = {
    "product": {"aaudio.hw_burst_min_usec": None},
    "vendor": {"vendor.ser.bt-uart": None, "ro.vendor.uwb.dev": None},
}
# Stock already ships both audio packages, these vendor files and the effects.
STOCK_AUDIO = ["audio_policy_configuration.xml", "bluetooth_with_le_audio_policy_configuration_7_0.xml"]
STOCK_PACKAGES = ["android.hardware.audio.parameter_parser.example_service", "com.android.hardware.audio"]


def product_settings(init=None, derived="", *, vdm=False):
    # Let Make expand the real includes, assignments and partition names
    # independently of the Python repacker. Record calls into absent AOSP.
    script = """
LOCAL_DIR := vendor/emulatte/Image
RELEASE_SOONG_ONLY_CUTTLEFISH := release_value
TARGET_COPY_OUT_VENDOR := vendor
TARGET_COPY_OUT_PRODUCT := product
TARGET_COPY_OUT_SYSTEM_EXT := system_ext
inherit-product = $(info inherit=$(strip $(1)))
soong_config_set = $(info soong=$(strip $(1)) $(strip $(2)) $(strip $(3)))
before := $(.VARIABLES) before
include $(LOCAL_DIR)/AndroidProducts.mk
include $(LOCAL_DIR)/aosp_player_cf_arm64.mk $(DERIVED)
include $(LOCAL_DIR)/player_arm64/BoardConfig.mk
$(foreach v,$(filter-out $(before),$(.VARIABLES)),$(if $(filter file,$(origin $(v))),$(info $(v)=$(strip $($(v))))))
all: ; @:
"""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "vendor/emulatte").mkdir(parents=True)
        image = root / "vendor/emulatte/Image"
        image.mkdir()
        for path in IMAGE.iterdir():
            if path.name == "init" and init is not None:
                (image / "init").mkdir()
                (image / "init/init.emulatte.rc").symlink_to(init)
            else:
                (image / path.name).symlink_to(path)
        base = root / "device/google/cuttlefish/vsoc_arm64_only/BoardConfig.mk"
        base.parent.mkdir(parents=True)
        base.touch()
        result = subprocess.run(["make", "-s", "-f", "-", f"DERIVED={derived}",
                                 "EMULATTE_VDM=" + ("true" if vdm else "")], cwd=root, input=script,
                                text=True, capture_output=True, check=True)
    settings = {}
    for line in result.stdout.splitlines():
        name, value = line.split("=", 1)
        settings.setdefault(name, []).append(value)
    return {k: " ".join(v) for k, v in settings.items()}


def patch_exclusions():
    # The patch wraps stock assignments in player exclusions. A new exclusion
    # needs a matching removal or an explicit development exception.
    patch = (IMAGE / "cuttlefish.patch").read_text()
    blocks = re.findall(r"^\+ifneq \(\$\(TARGET_PRODUCT\),aosp_player_cf_arm64\)\n(.*?)^\+endif",
                        patch, re.M | re.S)
    result = {}
    for block in blocks:
        body = "".join(line[1:] + "\n" for line in block.splitlines() if line.startswith((" ", "+")))
        for line in body.replace("\\\n", " ").splitlines():
            if line.startswith(("ifneq ", "endif")):
                continue
            name, values = line.split("+=")
            result.setdefault(name.strip(), []).extend(values.split())
    return result


class RepackParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.product = product_settings()
        cls.data = payload.load(TOOL / "payload.json")
        cls.maxDiff = None

    def test_every_make_setting_has_a_destination_or_exception(self):
        settings = self.product.copy()
        for key in ("PRODUCT_COPY_FILES", "LOCAL_AUDIO_PRODUCT_COPY_FILES", "PRODUCT_PACKAGES",
                    "PRODUCT_PACKAGE_OVERLAYS", "SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS", "BOARD_VENDOR_SEPOLICY_DIRS",
                    "TARGET_SYSTEM_EXT_PROP",
                    "PRODUCT_PRODUCT_PROPERTIES", "PRODUCT_VENDOR_PROPERTIES", "PRODUCT_SYSTEM_EXT_PROPERTIES"):
            settings.pop(key)
        self.assertEqual(settings, {
            **BUILD_ONLY,
            **{flag: value for flag, (value, _) in OMITTED.items()},
            "LOCAL_AUDIO_PRODUCT_PACKAGE": " ".join(STOCK_PACKAGES),
            "inherit": ("hardware/interfaces/audio/aidl/default/audio_effects.mk "
                        "device/google/cuttlefish/vsoc_arm64_only/phone/aosp_cf.mk"),
            "soong": "audio_hal fcm_version SYSTEM",
            # images.pack drops the firmware descriptor and emits only the nine Mac disks.
            "PRODUCT_BUILD_PVMFW_IMAGE": "false",
        })
        self.assertEqual({p.name for p in IMAGE.glob("*.patch")}, {
            "cuttlefish.patch", "goldfish-hwc3.patch",  # The repack compiles HWC3 into the Ranchu APEX.
            "goldfish-external-display.patch",  # Opt-in C++ patch, absent from both defaults.
            "cuttlefish-reduced-virt.patch",  # Source comparison only. The CI image has full AVF.
        })

    def test_composer_patches(self):
        # player_patches in the README applies the source build's patches by name.
        readme = (IMAGE / "README.md").read_text()
        applied = re.findall(r"^    'device/generic/goldfish ([0-9a-f]{40}) ([\w-]+)'", readme, re.M)
        self.assertEqual(len(applied), 1)
        revision, name = applied[0]
        self.assertEqual(self.data["composer"], {"patches": [IMAGE / f"{name}.patch"]})
        # The repack compiles the same goldfish revision the source build checks.
        pins = (IMAGE / "composer/inputs.ini").read_text()
        self.assertIn(f"/device/generic/goldfish/+archive/{revision}.tar.gz", pins)

    def test_both_images_name_the_composer_they_carry(self):
        tree = blueprint.Tree(IMAGE / "composer")
        script = tree.module("emulatte-composer.rc")
        self.assertIn(script["name"], self.product["PRODUCT_PACKAGES"].split())
        self.assertEqual((script["_type"], script["sub_dir"], script["system_ext_specific"]),
                         ("prebuilt_etc", "init", True))
        rule = tree.module(script["src"].removeprefix(":"))
        # Soong gives a plain genrule no variant that an APEX has.
        self.assertEqual(rule["_type"], "java_genrule")
        # The input is the APEX the repacker replaces, by its name in goldfish's Soong namespace.
        self.assertEqual(rule["srcs"], [f"//device/generic/goldfish:{Path(apex.NAME).stem}"])
        with tempfile.TemporaryDirectory() as tmp:
            built, out = Path(tmp, apex.NAME), Path(tmp, rule["out"][0])
            built.write_bytes(b"composer")
            command = rule["cmd"].replace("$(in)", str(built)).replace("$(out)", str(out)).replace("$$", "$")
            subprocess.run(["sh", "-c", command], check=True)
            data = {"properties": {}}
            with contextlib.redirect_stdout(io.StringIO()):
                remix.stamp_composer(data, built)
            (key, value), = data["properties"]["system_ext"].items()
            self.assertEqual(value, hashlib.sha256(b"composer").hexdigest())
            self.assertEqual(out.read_text(), f"on early-init\n    setprop {key} {value}\n")
        self.assertIn(key, (GUEST / "sepolicy/private/property_contexts").read_text().split())

    @unittest.skipUnless(shutil.which("make"), "requires make")
    def test_only_the_comparison_skips_virtualization_and_keeps_fsverity(self):
        phone = "vsoc_arm64_only/phone/aosp_cf.mk"
        avf = "packages/modules/Virtualization/apex/product_packages.mk"
        patch = IMAGE / "cuttlefish-reduced-virt.patch"
        # Context at device/google/cuttlefish 2258630a, lines 39 through 45.
        vendor = "device/google/cuttlefish/shared/phone/device_vendor.mk"
        original = (f"$(call inherit-product, {vendor})\n\n# Nested virtualization support\n"
                    f"$(call inherit-product, {avf})\n\n#\n# Special settings for the target\n")
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp, phone)
            path.parent.mkdir(parents=True)
            path.write_text(original)
            for stage in ("original", "comparison", "restored"):
                if stage != "original":
                    flag = "--apply" if stage == "comparison" else "--reverse"
                    subprocess.run(["git", "apply", flag, patch], cwd=temp, check=True)
                # Record inherited makefiles separately from direct assignments in the phone product.
                script = ("PRODUCT_FSVERITY_GENERATE_METADATA :=\nPRODUCT_AVF_ENABLED :=\n"
                          f"inherit-product = $(info $(strip $(1)))\ninclude {phone}\n"
                          "$(info fsverity=$(PRODUCT_FSVERITY_GENERATE_METADATA))\n"
                          "$(info avf=$(PRODUCT_AVF_ENABLED))\nall: ; @:\n")
                for product in ("aosp_player_cf_arm64", "aosp_player_cf_arm64_microg", "aosp_cf_arm64_only_phone"):
                    with self.subTest(product=product, stage=stage):
                        result = subprocess.run(["make", "-s", "-f", "-", f"TARGET_PRODUCT={product}"],
                                                input=script, cwd=temp, check=True, capture_output=True, text=True)
                        reduced = stage == "comparison" and product == "aosp_player_cf_arm64"
                        expected = [vendor, "fsverity=true"] if reduced else [vendor, avf, "fsverity="]
                        self.assertEqual(result.stdout.splitlines(), expected + ["avf="])
            self.assertEqual(path.read_text(), original)
        self.assertNotIn(phone, (IMAGE / "cuttlefish.patch").read_text())
        self.assertNotIn(patch.name, (TOOL / "payload.json").read_text())

    def test_external_displays_stay_opt_in(self):
        patch = (IMAGE / "goldfish-external-display.patch").read_text()
        # vendor/build.prop can carry a ro.vendor property in both images, and the composer
        # may read it. A repacked stock image keeps the stock device name.
        switch, = re.findall(r'GetBoolProperty\("(ro\.vendor\.[a-z_.]+)", false\)', patch)
        self.assertNotIn("ro.product.device", patch)
        self.assertNotIn(BUILD_ONLY["PRODUCT_DEVICE"], patch)
        self.assertIn(f"`{switch}=true`", (IMAGE / "README.md").read_text())
        for part in ("system_ext", "vendor", "product"):
            self.assertNotIn(switch, self.product[f"PRODUCT_{part.upper()}_PROPERTIES"])
            self.assertNotIn(switch, self.data["properties"].get(part, {}))
        settings = [p for p in ANDROID.rglob("*") if p.is_file() and p.suffix not in (".md", ".patch")
                    and switch.encode() in p.read_bytes()]
        self.assertEqual(settings, [])

    def test_properties_and_patch(self):
        expected = {part: props.copy() for part, props in OMITTED_PROPERTIES.items()}
        excluded = patch_exclusions()
        # BOARD_HAVE_BLUETOOTH=false would withdraw the feature. Neither image installs this file.
        self.assertEqual(excluded.pop("PRODUCT_COPY_FILES"), [
            "device/google/cuttlefish/shared/bluetooth/excluded_hardware.xml:"
            "$(TARGET_COPY_OUT_VENDOR)/etc/permissions/bluetooth_excluded_hardware.xml"])
        for name, keep in KEEP_ADB.items():
            for item in keep:
                excluded[name].remove(item)
        for name, items in excluded.items():
            if items:
                part = re.fullmatch(r"PRODUCT_(\w+)_PROPERTIES", name)[1].lower()
                for item in items:
                    expected.setdefault(part, {})[item.split("=", 1)[0]] = None
        for part in ("system_ext", "vendor", "product"):
            for item in self.product[f"PRODUCT_{part.upper()}_PROPERTIES"].split():
                key, value = item.split("=", 1)
                self.assertNotIn(key, expected.setdefault(part, {}))
                expected[part][key] = value
        self.assertEqual(self.data["properties"], expected)
        self.assertEqual(expected["system_ext"].get("debug.sf.isolate_display_refresh"), "true")
        # A null removes every assignment, including an optional stock default.
        self.assertEqual(payload.properties("a?=1\na=2\nb=3\n", {"a": None}), "b=3\n")

    def test_image_features(self):
        def product_line(settings):
            path = settings["TARGET_SYSTEM_EXT_PROP"].removeprefix("vendor/emulatte/")
            return (ANDROID / path).read_text().strip()

        key = "ro.emulatte.features"
        self.assertEqual(product_line(self.product),
                         f"{key}={remix.image_features(self.data['files'], self.data['properties'])}")
        load = ("exec_background u:r:modprobe:s0 root root -- /system/bin/modprobe "
                "-d /system/lib/modules virtio_balloon.ko")
        with tempfile.TemporaryDirectory() as tmp:
            init = Path(tmp) / "init.emulatte.rc"
            files = [dict(entry, source=init) if entry["destination"] == "vendor/etc/init/init.emulatte.rc"
                     else entry for entry in self.data["files"]]
            for command, suffix in (("# " + load, ""), (load, " virtio-balloon")):
                init.write_text(f"on early-init\n    {command}\n")
                expected = "external-camera keyboard" + suffix + " milestones quiet-display-events"
                self.assertEqual(product_line(product_settings(init)), f"{key}={expected}")
                self.assertEqual(remix.image_features(files, self.data['properties']), expected)

    def test_files_and_init(self):
        copies = (self.product["PRODUCT_COPY_FILES"] + " " +
                  self.product["LOCAL_AUDIO_PRODUCT_COPY_FILES"]).split()
        for name in STOCK_AUDIO:
            copies.remove(f"device/google/cuttlefish/shared/config/audio/policy/{name}:vendor/etc/{name}")
        expected = []
        for entry in copies:
            source, destination = entry.split(":")
            self.assertTrue(source.startswith("vendor/emulatte/"), entry)
            expected.append((ANDROID / source.removeprefix("vendor/emulatte/"), destination))
        self.assertCountEqual([(f["source"], f["destination"]) for f in self.data["files"]], expected)
        self.assertCountEqual(self.data["remove_files"], [p for _, paths in OMITTED.values() for p in paths])

    def test_balloon_module(self):
        source = IMAGE / "init/init.emulatte.rc"
        destination = "vendor/etc/init/init.emulatte.rc"
        self.assertIn(f"vendor/emulatte/Image/init/{source.name}:{destination}",
                      self.product["PRODUCT_COPY_FILES"].split())
        self.assertIn({"source": source, "destination": destination}, self.data["files"])
        self.assertRegex(source.read_text(),
                         r"(?m)^on early-init\n\s+exec_background u:r:modprobe:s0 root root -- "
                         r"/system/bin/modprobe -d /system/lib/modules virtio_balloon\.ko$")

    def test_boot_milestones(self):
        source = IMAGE / "init/init.emulatte-milestones.rc"
        destination = "vendor/etc/init/init.emulatte-milestones.rc"
        self.assertIn(f"vendor/emulatte/Image/init/{source.name}:{destination}",
                      self.product["PRODUCT_COPY_FILES"].split())
        files = self.data["files"]
        self.assertEqual([f["source"] for f in files if f["destination"] == destination], [source])
        triggers = [
            ("early-init", "start"),
            ("post-fs-data", "data"),
            ("property:sys.boot_completed=1", "boot"),
            ("property:sys.user.0.ce_available=true", "unlock"),
        ]
        expected = []
        for trigger, word in triggers:
            expected.append(f"on {trigger}")
            expected.append(rf'    write /dev/kmsg "<6>emulatte-milestone: {word}"\n')
        self.assertEqual([line for line in source.read_text().splitlines() if line], expected)
        self.assertIn("milestones", remix.image_features(files, self.data['properties']).split())
        without = [f for f in files if f["destination"] != destination]
        self.assertNotIn("milestones", remix.image_features(without, self.data['properties']).split())
        for entry in without:
            if entry["destination"].endswith(".rc"):
                self.assertNotIn("emulatte-milestone:", entry["source"].read_text())

    def test_obb_access_applies_on_any_boot_only_in_default_mode(self):
        manifest = ET.parse(GUEST / "AndroidManifest.xml").getroot()
        name = "{http://schemas.android.com/apk/res/android}name"
        self.assertEqual(manifest.get("package"), "org.local.emulatte.guest")
        self.assertIn("android.permission.REQUEST_INSTALL_PACKAGES",
                      [p.get(name) for p in manifest.findall("uses-permission")])
        script = IMAGE / "init/obb-access.sh"
        destination = "system_ext/etc/emulatte/obb-access.sh"
        self.assertIn(f"vendor/emulatte/Image/init/{script.name}:{destination}",
                      self.product["PRODUCT_COPY_FILES"].split())
        self.assertIn({"source": script, "destination": destination}, self.data["files"])
        self.assertIn("on property:sys.user.0.ce_available=true\n"
                      f"    exec_background u:r:shell:s0 shell shell -- /system/bin/sh /{destination}\n",
                      (IMAGE / "init/init.emulatte.rc").read_text())

        with tempfile.TemporaryDirectory() as tmp:
            cmd = Path(tmp) / "cmd"
            cmd.write_text("""#!/bin/sh
case "$*" in
    "settings --user 0 get global boot_count") echo "$BOOT" ;;
    "appops get --user 0 org.local.emulatte.guest REQUEST_INSTALL_PACKAGES") echo "$MODE" ;;
    *) echo "$*" ;;
esac
""")
            cmd.chmod(0o700)
            initial = "No operations.\nDefault mode: default"
            grant = "appops set --user 0 org.local.emulatte.guest REQUEST_INSTALL_PACKAGES allow\n"
            cases = [
                ("1", initial, grant),
                ("2", initial, grant),  # First boot stopped before user 0 unlocked.
                ("3", "REQUEST_INSTALL_PACKAGES: default", grant),
                ("3", "REQUEST_INSTALL_PACKAGES: default; time=+2h ago", grant),
                ("1", "REQUEST_INSTALL_PACKAGES: deny", ""),
                ("2", "REQUEST_INSTALL_PACKAGES: deny; rejectTime=+3m ago", ""),
                ("2", "Uid mode: REQUEST_INSTALL_PACKAGES: ignore\nREQUEST_INSTALL_PACKAGES: default", ""),
                ("2", "REQUEST_INSTALL_PACKAGES: allow", ""),
                ("2", "", ""),
            ]
            for boot, mode, expected in cases:
                with self.subTest(boot=boot, mode=mode):
                    result = subprocess.check_output(["/bin/sh", script], text=True,
                                                     env={"PATH": tmp, "BOOT": boot, "MODE": mode})
                    self.assertEqual(result, expected)

    def test_window_removal_and_input_share_each_app_port(self):
        destination = "product/etc/display_settings.xml"
        source = IMAGE / "keyboard/display_settings.xml"
        self.assertIn(f"vendor/emulatte/Image/keyboard/{source.name}:{destination}",
                      self.product["PRODUCT_COPY_FILES"].split())
        self.assertEqual([f["source"] for f in self.data["files"] if f["destination"] == destination],
                         [source])
        root = ET.parse(source).getroot()
        self.assertEqual(root.tag, "display-settings")
        self.assertEqual([node.attrib for node in root.findall("config")], [{"identifier": "1"}])
        self.assertCountEqual([node.attrib for node in root.findall("display")], [
            {"name": f"port:{port}", "imePolicy": "0", "removeContentMode": "2"}
            for port in range(1, 16)
        ])

    def test_bluetooth_adapter_exists_but_stays_off(self):
        absent = {node.get("name") for node in
                  ET.parse(IMAGE / "permissions/emulatte-absent-hardware.xml").getroot()}
        # Stock handheld_core_hardware.xml declares the feature that starts the Bluetooth service.
        self.assertNotIn("android.hardware.bluetooth", absent)
        self.assertLessEqual({"android.hardware.bluetooth_le",
                              "android.hardware.bluetooth_le.channel_sounding"}, absent)
        self.assertIn("vendor/apex/com.google.cf.bt.apex", self.data["remove_files"])
        values = {}
        for entry in self.data["overlays"]:
            for path in entry["resources"].glob("values/*.xml"):
                for node in ET.parse(path).getroot():
                    values[entry.get("target", "android"), node.get("name")] = (
                        [item.text for item in node] or node.text)
        self.assertEqual(values["android", "config_defaultFirstUserRestrictions"], ["no_bluetooth"])
        self.assertEqual(values["com.android.providers.settings", "def_bluetooth_on"], "false")
        for name in ("quick_settings_tiles_default_split", "quick_settings_tiles_stock"):
            tiles = values["com.android.systemui", name].split(",")
            self.assertIn("wifi", tiles)
            self.assertNotIn("bt", tiles)
        for role in ("assist", "source"):
            key = f"bluetooth.profile.bap.broadcast.{role}.enabled"
            self.assertEqual(self.data["properties"]["product"][key], "false")

    def test_external_camera_config(self):
        destination = "vendor/etc/external_camera_config.xml"
        source = IMAGE / "camera/external_camera_config.xml"
        self.assertIn(f"vendor/emulatte/Image/camera/{source.name}:{destination}",
                      self.product["PRODUCT_COPY_FILES"].split())
        self.assertIn({"source": source, "destination": destination}, self.data["files"])

        root = ET.parse(source).getroot()
        self.assertEqual(root.tag, "ExternalCamera")
        self.assertEqual([node.text for node in root.findall("Provider/ignore/id")], ["0"])
        limit, = root.findall("Device/FpsList/Limit")
        self.assertEqual(limit.attrib, {"width": "1920", "height": "1080", "fpsBound": "30.0"})
        self.assertEqual(root.find("Device/Orientation").get("degree"), "270")

    def test_wifi_vendor_policy(self):
        self.assertEqual(self.product["BOARD_VENDOR_SEPOLICY_DIRS"], "vendor/emulatte/Image/sepolicy/vendor")
        source = IMAGE / "sepolicy/vendor/setup_wifi.te"
        self.assertCountEqual(self.data["vendor_policy"], source.parent.glob("*"))
        self.assertEqual(policy.translate(source.read_text()).splitlines(), [
            "(allow setup_wifi self (netlink_route_socket (nlmsg)))",
            "(allowx setup_wifi self (nlmsg netlink_route_socket (0x10 0x13)))",
        ])

    def test_packages_and_policy(self):
        app, reader = self.data["apps"]
        self.assertEqual(reader, {
            "name": "EmulatteLogReader", "partition": "system_ext", "source": GUEST / "LogReader",
            "package": "org.local.emulatte.logreader",
            "allowlist": GUEST / "LogReader/privapp-permissions-org.local.emulatte.logreader.xml",
        })
        self.assertEqual(app, {
            "name": "EmulatteGuestService", "partition": "system_ext", "source": GUEST,
            "package": "org.local.emulatte.guest",
            "allowlist": GUEST / "privapp-permissions-org.local.emulatte.guest.xml",
        })
        tree = blueprint.Tree(GUEST)
        activity = tree.module(reader["name"])
        grant = tree.module(reader["allowlist"].stem)
        self.assertTrue(activity["privileged"] and activity["system_ext_specific"])
        self.assertEqual(activity["certificate"], "platform")
        self.assertEqual(activity["srcs"], ["LogReader/" + packages.JAVA_SOURCES])
        self.assertEqual(activity["manifest"], "LogReader/" + packages.MANIFEST)
        self.assertEqual(activity["required"], [grant["name"]])
        self.assertEqual(grant["src"], "LogReader/" + reader["allowlist"].name)
        self.assertTrue(grant["system_ext_specific"] and grant["filename_from_src"])
        self.assertEqual(grant["sub_dir"], "permissions")
        service = tree.module(app["name"])
        library = tree.module(packages.LIBRARY.removesuffix(".so"))
        permissions = tree.module(app["allowlist"].stem)
        for module in (service, library, permissions):
            self.assertTrue(module["system_ext_specific"])
            self.assertEqual(module["_dir"], ".")
        self.assertEqual(service["_type"], "android_app")
        self.assertTrue(service["privileged"])
        self.assertTrue(service["platform_apis"])
        self.assertEqual(service["certificate"], "platform")
        self.assertEqual(service["java_version"], "17")
        self.assertEqual(service["srcs"], [packages.JAVA_SOURCES])
        self.assertEqual(service["jni_libs"], [library["name"]])
        self.assertEqual(library["srcs"], [packages.JNI_SOURCE])
        self.assertFalse(library.get("exclude_srcs"))
        # Soong defaults to the manifest and res directory beside Android.bp.
        self.assertEqual(service.get("manifest", "AndroidManifest.xml"), packages.MANIFEST)
        self.assertEqual(service.get("resource_dirs", ["res"]), [packages.RESOURCES])
        for key in ("exclude_srcs", "exclude_resource_dirs", "additional_manifests", "static_libs"):
            self.assertFalse(service.get(key), key)
        self.assertEqual(service["required"], [permissions["name"]])
        self.assertEqual(permissions["src"], app["allowlist"].name)
        self.assertEqual(permissions["sub_dir"], "permissions")
        self.assertTrue(permissions["filename_from_src"])
        self.assertEqual(self.product["SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS"],
                         "vendor/emulatte/GuestService/sepolicy/private")
        self.assertCountEqual(self.data["policy"], (GUEST / "sepolicy/private").glob("*"))
        self.assertCountEqual(self.product["PRODUCT_PACKAGES"].split(),
                              [app["name"], reader["name"], "EmulatteFrameworkOverlay",
                               "emulatte-composer.rc"])

    def test_virtual_window_option(self):
        product = product_settings(vdm=True)
        data = payload.load(TOOL / "payload.json", vdm=True)
        directory = GUEST / "vdm"
        prefix = "vendor/emulatte/GuestService/vdm"
        self.assertEqual(product["soong"], self.product["soong"] + " emulatte vdm true")
        self.assertEqual(product["PRODUCT_PACKAGE_OVERLAYS"],
                         self.product["PRODUCT_PACKAGE_OVERLAYS"] + f" {prefix}/overlay")
        self.assertEqual(product["SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS"],
                         self.product["SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS"] + f" {prefix}/sepolicy/private")
        self.assertEqual(data["policy"], self.data["policy"] + sorted((directory / "sepolicy/private").glob("*")))
        self.assertEqual(data["overlays"], self.data["overlays"] + [
            dict(name="EmulatteCompanion", package="org.local.emulatte.companion",
                 resources=directory / "overlay/frameworks/base/core/res/res", partition="system_ext")])
        tree = blueprint.Tree(GUEST)
        app, reader = data["apps"]
        self.assertEqual(reader, self.data["apps"][1])
        service = tree.module(app["name"])
        options = service["soong_config_variables"]["vdm"]
        self.assertEqual(app, dict(self.data["apps"][0], vdm=True))
        self.assertEqual(tree.module("player_guest_defaults")["config_namespace"], "emulatte")
        self.assertEqual(tree.module("player_guest_defaults")["bool_variables"], ["vdm"])
        self.assertEqual(options["additional_manifests"], ["vdm/AndroidManifest.xml"])
        self.assertEqual(options["srcs"], ["vdm/src/**/*.java", ":player_vdm_handler"])
        handler = tree.module("player_vdm_handler")
        self.assertEqual(options["exclude_srcs"], handler["srcs"])
        self.assertEqual(handler["tool_files"], ["vdm/dispatch.sed"])
        self.assertEqual(service["jni_libs"] + options["jni_libs"],
                         [name.removesuffix(".so") for name in packages.guest_libraries(app)])
        self.assertEqual(tree.module(options["jni_libs"][0])["srcs"], ["jni/vdm/*.cpp"])
        extra, = options["required"]
        source = GUEST / tree.module(extra)["src"]
        self.assertEqual(data["files"], self.data["files"] + [
            dict(source=source, destination=f"system_ext/etc/permissions/{source.name}")])
        prop = ANDROID / product["TARGET_SYSTEM_EXT_PROP"].removeprefix("vendor/emulatte/")
        self.assertEqual(prop.read_text().strip(), "ro.emulatte.features=" + remix.image_features(data["files"], data["properties"]))

    def test_framework_resources(self):
        self.assertEqual(self.product["PRODUCT_PACKAGE_OVERLAYS"], "vendor/emulatte/Image/overlay")
        overlay = IMAGE / "overlay/EmulatteFrameworkOverlay"
        manifest = ET.parse(overlay / "AndroidManifest.xml").getroot()
        attrs = manifest.find("overlay").attrib
        android = "{http://schemas.android.com/apk/res/android}"
        self.assertEqual(attrs[android + "isStatic"], "true")
        bp = (overlay / "Android.bp").read_text()
        self.assertIn(f'name: "{overlay.name}"', bp)
        self.assertIn("system_ext_specific: true", bp)
        # The source build overlays framework-res directly. Remix uses a
        # second, platform-signed static APK with the same resource directory.
        base = IMAGE / "overlay/frameworks/base"
        display = base / "core/res/res"
        settings = base / "packages/SettingsProvider/res"
        tiles = base / "packages/SystemUI/res"
        self.assertCountEqual(self.data["overlays"], [
            dict(name="EmulatteDisplays", package="org.local.emulatte.displays",
                 resources=display, partition="system_ext"),
            dict(name="EmulatteSettingsDefaults", package="org.local.emulatte.settings",
                 resources=settings, partition="system_ext", target="com.android.providers.settings"),
            dict(name="EmulatteQuickSettings", package="org.local.emulatte.quicksettings",
                 resources=tiles, partition="system_ext", target="com.android.systemui"),
            dict(name=overlay.name, package=manifest.get("package"), resources=overlay / "res",
                 partition="system_ext", priority=int(attrs[android + "priority"])),
        ])
        self.assertEqual(attrs[android + "targetPackage"], "android")
        self.assertCountEqual((IMAGE / "overlay").rglob("res/values*/*.xml"),
                              [display / "values/config.xml", overlay / "res/values/config.xml",
                               settings / "values/defaults.xml", tiles / "values/config.xml"])
        resources = [(node.tag, node.get("name"), node.text) for folder in (display, overlay / "res")
                     for node in ET.parse(folder / "values/config.xml").getroot()
                     if node.tag != "string-array"]
        swipe = ("bool", "config_disableLockscreenByDefault", "true")
        self.assertIn(swipe, resources,
                      "Make the swipe sharing case required for this image before enabling swipe")
        self.assertCountEqual(resources, [
            ("bool", "config_localDisplaysMirrorContent", "false"),
            swipe,
            ("integer", "config_multiuserMaximumUsers", "1"),
            ("bool", "config_enableMultiUserUI", "false"),
        ])


if __name__ == "__main__":
    unittest.main()
