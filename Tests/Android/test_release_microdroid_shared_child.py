"""Check the Microdroid shared_child notice without downloading Android or the crate."""

import hashlib
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
NOTICE = ROOT / "ThirdParty/Android/Microdroid/Rust/shared_child/NOTICE"


class SharedChildNoticeTests(unittest.TestCase):
    def test_microdroid_binary_and_source_pins(self):
        notice = NOTICE.read_text(encoding="utf-8")
        self.assertIn("Android CI build 17174557, aosp_cf_arm64_only_phone-userdebug", notice)
        self.assertIn("libshared_child.rlib-std", notice)
        self.assertIn("assets/NOTICE.html.gz under ID 782062f483381c1f7f16b83733cf63a9", notice)
        for source, pin in (
            ("etc/fs/microdroid.img!/system/bin/authfs_service\nELF SHA-256",
             "4311b1dada6651396588a4020e6c8eb83d2c2b2064e4c19c768e85b54f74a759"),
            ("platform/packages/modules/Virtualization at", "52a278e3355aeffb1bd87e355a17a76a75d228a6"),
            ("platform/external/rust/android-crates-io at", "c364c9c79ebd6ab6a82de3af4175ee0a1528649f"),
            ("crates/shared_child/.cargo_vcs_info.json", "b05e69fabfe0a04deb7db5313bb5a627a0cb65f2"),
            ("crates/shared_child/.cargo-checksum.json",
             "1e362d9935bc50f019969e2f9ecd66786612daae13e8f277be7bfb66e8bed3f7"),
        ):
            with self.subTest(source=source):
                self.assertIn(f"{source}\n{pin}\n", notice)

    def test_manifest_excerpt_and_licence_match_shared_child_1_1_1(self):
        # The published MIT text has no copyright line. Keep the author in the manifest excerpt.
        _, texts = NOTICE.read_bytes().split(b"crates/shared_child/Cargo.toml.orig (lines 1-6)\n\n")
        package, licence = texts.split(b"\ncrates/shared_child/LICENSE\n\n")
        self.assertEqual(hashlib.sha256(package).hexdigest(),
                         "9c4c1638bef626108be2e8a9c7303e39485a7fde6804aadd6b09b0adff66c2fb")
        self.assertEqual(hashlib.sha256(licence).hexdigest(),
                         "8f71659370c5268d9a1dc962a46232540e8fca63462586d8efaa95aab492a208")


if __name__ == "__main__":
    unittest.main()
