"""Check the extra manifest and system_ext payload against android-17.0.0_r2."""

import re
import sys
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


GUEST = Path(__file__).resolve().parents[2] / "Android/GuestService"
VDM = GUEST / "vdm"
NAME = "{http://schemas.android.com/apk/res/android}name"
PACKAGE = "org.local.emulatte.guest"
REMIX = GUEST.parent / "Image/remix"
sys.path.insert(0, str(REMIX))
import payload
import policy


class VirtualDeviceTests(unittest.TestCase):
    def test_manifest_and_privileged_permissions(self):
        # Protection levels from frameworks/base/core/res/AndroidManifest.xml.
        privileged = {"android.permission.REQUEST_COMPANION_SELF_MANAGED",
                      "android.permission.REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING",
                      "android.permission.SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE"}
        other = {"android.permission.CREATE_VIRTUAL_DEVICE",
                 "android.permission.ADD_TRUSTED_DISPLAY",
                 "android.permission.CAPTURE_VIDEO_OUTPUT"}
        manifest = ET.parse(VDM / "AndroidManifest.xml").getroot()
        self.assertEqual({p.get(NAME) for p in manifest.findall("uses-permission")},
                         privileged | other)
        self.assertEqual(manifest.find("uses-feature").get(NAME),
                         "android.software.companion_device_setup")
        name = f"privapp-permissions-{PACKAGE}-vdm"
        allowlist = ET.parse(VDM / f"{name}.xml").getroot()
        self.assertEqual({p.get("name") for block in allowlist.findall("privapp-permissions")
                          if block.get("package") == PACKAGE for p in block.findall("permission")},
                         privileged)
        blueprint = (GUEST / "Android.bp").read_text()
        self.assertIn('additional_manifests: ["vdm/AndroidManifest.xml"]', blueprint)
        self.assertIn(f'src: "vdm/{name}.xml"', blueprint)
        self.assertRegex(blueprint, r'required: \[[^\]]*"' + re.escape(name) + '"')

    def test_no_secure_output_in_either_build(self):
        for folder in (GUEST, VDM):
            manifest = ET.parse(folder / "AndroidManifest.xml")
            self.assertNotIn("android.permission.CAPTURE_SECURE_VIDEO_OUTPUT",
                             {p.get(NAME) for p in manifest.findall("uses-permission")})
        for source in (VDM / "src").rglob("*.java"):
            self.assertNotIn("VIRTUAL_DISPLAY_FLAG_SECURE", source.read_text())

    def test_cdm_pairs_package_with_development_platform_cert(self):
        overlay = VDM / "overlay/frameworks/base/core/res/res/values/config.xml"
        arrays = {a.get("name"): [item.text for item in a.findall("item")]
                  for a in ET.parse(overlay).getroot().findall("string-array")}
        self.assertEqual(arrays["config_companionDevicePackages"], [PACKAGE])
        digest, = arrays["config_companionDeviceCerts"]
        self.assertEqual(digest.replace(":", ""),
                         "C8A2E9BCCF597C2FB6DC66BEE293FC13F2FC47EC77BC6B2B0D52C11F51192AB8")

    def test_repacker_accepts_fragment_and_translates_both_rules(self):
        loaded = payload.load(REMIX / "payload.json", vdm=True)
        self.assertEqual(loaded["overlays"][-1]["resources"],
                         VDM / "overlay/frameworks/base/core/res/res")
        self.assertEqual(loaded["files"][-1]["destination"],
                         f"system_ext/etc/permissions/privapp-permissions-{PACKAGE}-vdm.xml")
        self.assertEqual(policy.translate(loaded["policy"][-1].read_text()).splitlines(), [
            "(allow player_guest_app gpu_device (dir (search)))",
            "(allow player_guest_app gpu_device (chr_file (open read write ioctl)))",
        ])
