"""Reconstruct both Microdroid Rust protobuf licences offline."""

import hashlib
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import notices

NOTICE = ROOT / "ThirdParty/Android/Microdroid/Rust/protobuf/NOTICE"
GOOGLE = "ThirdParty/Android/Protobuf/LICENSE"


class MicrodroidProtobufTests(unittest.TestCase):
    def test_build_and_source_revisions(self):
        text = NOTICE.read_text(encoding="utf-8")
        build = f"Android CI build {notices.remix.DEFAULT_BUILD}, {notices.remix.DEFAULT_TARGET}"
        self.assertIn(build, text)
        self.assertIn("protobuf 3.7.2 and protobuf-support 3.7.2", text)
        self.assertIn("52a278e3355aeffb1bd87e355a17a76a75d228a6", text)
        self.assertIn("c364c9c79ebd6ab6a82de3af4175ee0a1528649f", text)

    def test_licences_match_both_android_sources_without_duplicate_text(self):
        data = NOTICE.read_bytes()
        google = (ROOT / GOOGLE).read_bytes()
        self.assertEqual(hashlib.sha256(google).hexdigest(), notices.SUPPLEMENTS[GOOGLE])
        self.assertTrue(google.endswith(b"\n"))

        # Android adds a scope line and Google's terms without the last LF.
        start = b"crates/protobuf/LICENSE.txt\ncrates/protobuf-support/LICENSE.txt\n\n"
        _, body = data.split(start)
        prefix, _ = body.split(b"See " + GOOGLE.encode())
        mit, _ = prefix.split(b"\n-----\n\n")
        support = prefix + google[:-1]
        self.assertEqual(hashlib.sha256(mit).hexdigest(),
                         "7f2fa80a60e84f8dc0747abb0e42342f83bded04a20461a636b47c0331b92ddf")
        self.assertEqual(hashlib.sha256(support).hexdigest(),
                         "c94134aab5c49076c82abf4fdfdefad7b6a7f0e4a05ce457bf3d7a0f155abeb7")
        self.assertEqual(data.count(mit), 1)
        self.assertNotIn(google[:-1], data)


if __name__ == "__main__":
    unittest.main()
