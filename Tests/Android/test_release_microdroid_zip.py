"""Check the Microdroid ZIP credits without downloading the image or crates."""

import hashlib
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
NOTICE = ROOT / "ThirdParty/Android/Microdroid/Rust/zip/NOTICE"


class MicrodroidZipTests(unittest.TestCase):
    def test_source_texts_match_the_pinned_crates(self):
        # zip's LICENSE has no final newline. zlib-rs has a space at the end of line one.
        data = NOTICE.read_bytes()
        for source, size, digest in (
            (b"crates/flate2/src/bufreader.rs", 493, "163fbee5116a2725fdba8faa47a9fbf8006e0a7cbdb14ae5ecf62c8f9ccc00af"),
            (b"crates/zip/LICENSE", 1084, "6ac8711fb340c62ce0a4ecd463342d3fa0e8e70de697c863a2e1c0c53006003c"),
            (b"crates/zlib-rs/LICENSE", 856, "e72111c52b7d96ebe25348dee19f0744f444d3c95ae6b1ecb6ccaecc5bce05ba"),
        ):
            with self.subTest(source=source):
                marker = b"\n" + source + b"\n\n"
                self.assertEqual(data.count(marker), 1)
                text = data.split(marker, 1)[1][:size]
                self.assertEqual(hashlib.sha256(text).hexdigest(), digest)

    def test_build_ids_and_soong_features_match_the_arm64_build(self):
        lines = {" ".join(line.split()) for line in NOTICE.read_text(encoding="utf-8").splitlines()}
        for entry in (
            "Android CI build 17174557, aosp_cf_arm64_only_phone-userdebug, arm64",
            "system/bin/zipfuse 276d202a62bf773771154a399240d364",
            "system/bin/microdroid_manager d25be167f09b4465cc96035ec72dac28",
            "platform/packages/modules/Virtualization 52a278e3355aeffb1bd87e355a17a76a75d228a6",
            "platform/external/rust/android-crates-io c364c9c79ebd6ab6a82de3af4175ee0a1528649f",
            "libzip -> libflate2 -> libzlib_rs",
            "libzip zip 0.6.6 deflate-zlib, flate2",
            "libflate2 flate2 1.1.9 any_impl, any_zlib, zlib-rs",
            "libzlib_rs zlib-rs 0.6.6 __internal-api, c-allocator, default, rust-allocator, std",
        ):
            with self.subTest(entry=entry):
                self.assertIn(entry, lines)


if __name__ == "__main__":
    unittest.main()
