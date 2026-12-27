"""Static checks for the opt-in image. No APKs or Android tools needed."""

import re
import shutil
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


IMAGE = Path(__file__).resolve().parents[2] / "Android/Image"
MICROG = IMAGE / "microg"
GMS = "com.google.android.gms"
COMPANION = "com.android.vending"
sys.path.insert(0, str(MICROG))
import repack
import test_remix_parity as parity


class MicroGTests(unittest.TestCase):
    def test_default_product_has_no_microg_dependencies(self):
        references = re.compile(r"microg|gmscore|com\.google\.android\.gms|com\.android\.vending",
                                re.IGNORECASE)
        for path in [IMAGE / "AndroidProducts.mk", IMAGE / "aosp_player_cf_arm64.mk",
                     IMAGE / "cuttlefish.patch", *IMAGE.glob("player_arm64/*.mk"),
                     *IMAGE.glob("input/*.mk"), *IMAGE.glob("overlay/**/*.xml")]:
            with self.subTest(path=path):
                self.assertNotRegex(path.read_text(), references)
        # Soong reads every Android.bp, even when its modules are absent from PRODUCT_PACKAGES.
        self.assertFalse(list(MICROG.rglob("Android.bp")))
        self.assertFalse(list(MICROG.rglob("*.apk")))

    def test_product_installs_only_the_two_signed_apps_as_privileged(self):
        product = (MICROG / "aosp_player_cf_arm64_microg.mk").read_text()
        self.assertIn("$(call inherit-product, vendor/emulatte/Image/aosp_player_cf_arm64.mk)", product)
        blueprint = (MICROG / "Android.bp.in").read_text()
        apps = re.findall(r"android_app_import \{(.*?)\n\}", blueprint, re.S)
        self.assertEqual(len(apps), 2)
        packages = set()
        for app in apps:
            name, = re.findall(r'\bname: "([^"]+)"', app)
            package, = re.findall(r'package_name: "([^"]+)"', app)
            packages.add(package)
            self.assertIn(name, product.split())
            for prop in ("privileged", "system_ext_specific", "preprocessed"):
                self.assertIn(f"{prop}: true,", app)
        self.assertEqual(packages, {GMS, COMPANION})

    def test_privileges_and_power_exemption(self):
        root = ET.parse(MICROG / "privapp-permissions-microg.xml")
        blocks = root.findall("privapp-permissions")
        self.assertCountEqual([b.get("package") for b in blocks], [GMS, COMPANION])
        companion = next(b for b in blocks if b.get("package") == COMPANION)
        self.assertEqual(companion.findall("permission"), [])
        denied = {p.get("name") for p in companion.findall("deny-permission")}
        self.assertLessEqual({"android.permission.INSTALL_PACKAGES",
                              "android.permission.DELETE_PACKAGES"}, denied)
        for path in MICROG.glob("*.xml"):
            self.assertNotIn("FAKE_PACKAGE_SIGNATURE", path.read_text())
        defaults = ET.parse(MICROG / "default-permissions-microg.xml")
        block, = defaults.findall("exception")
        self.assertEqual(block.get("package"), GMS)
        self.assertIn("android.permission.POST_NOTIFICATIONS", {p.get("name") for p in block})
        self.assertTrue(all(p.get("fixed") == "false" for p in block))
        power = ET.parse(MICROG / "sysconfig-microg.xml")
        self.assertEqual([p.get("package") for p in power.findall("allow-in-power-save")], [GMS])

    def test_variant_keeps_every_cuttlefish_guard(self):
        original = (IMAGE / "cuttlefish.patch").read_text().splitlines()
        patch = (MICROG / "cuttlefish-microg.patch").read_text().splitlines()
        guard = "ifneq ($(TARGET_PRODUCT),aosp_player_cf_arm64)"
        count = original.count("+" + guard)
        self.assertGreater(count, 0)
        self.assertEqual(patch.count("-" + guard), count)
        self.assertEqual(patch.count(
            "+ifeq ($(filter aosp_player_cf_arm64 aosp_player_cf_arm64_microg,$(TARGET_PRODUCT)),)"
        ), count)

    @unittest.skipUnless(shutil.which("make"), "requires make")
    def test_repack_matches_the_source_product(self):
        makefile = "vendor/emulatte/Image/microg/aosp_player_cf_arm64_microg.mk"
        default, product = parity.product_settings(), parity.product_settings(derived=makefile)
        manifest = repack.payload.load(repack.remix.HERE / "payload.json")
        words = repack.remix.image_features(manifest["files"], manifest["properties"])
        manifest["properties"].setdefault("system_ext", {})[repack.FEATURES] = words
        repack.mark(manifest)
        added = {name: product[name].removeprefix(default[name]).split()
                 for name in ("PRODUCT_SYSTEM_EXT_PROPERTIES", "PRODUCT_COPY_FILES")}
        self.assertEqual(added["PRODUCT_SYSTEM_EXT_PROPERTIES"], [f"{repack.PROPERTY}=true"])
        self.assertEqual(manifest["properties"]["system_ext"][repack.PROPERTY], "true")
        self.assertEqual(added["PRODUCT_COPY_FILES"], [f"vendor/emulatte/Image/microg/{source}:{path}"
                                                       for source, path in repack.SETTINGS.items()])

        def line(settings):
            path, = settings["TARGET_SYSTEM_EXT_PROP"].split()
            return (parity.ANDROID / path.removeprefix("vendor/emulatte/")).read_text().strip()

        self.assertEqual(line(product), f"{repack.FEATURES}={manifest['properties']['system_ext'][repack.FEATURES]}")
        self.assertEqual(line(default), f"{repack.FEATURES}={words}")
        with tempfile.TemporaryDirectory() as temp:  # The board picks another file without the balloon.
            init = Path(temp) / "init.emulatte.rc"
            init.write_text("on early-init\n")
            self.assertEqual(line(parity.product_settings(init, makefile)),
                             line(parity.product_settings(init)) + " microg")


if __name__ == "__main__":
    unittest.main()
