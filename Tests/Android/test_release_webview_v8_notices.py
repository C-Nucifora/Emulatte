"""Check the V8 notices offline without an APK or a Chromium checkout."""

import hashlib
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
V8 = ROOT / "ThirdParty/Android/WebView/V8"
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import webview_credits


class WebViewV8NoticeTests(unittest.TestCase):
    def test_licences_match_v8_third_party_files(self):
        notice = (V8 / "NOTICE").read_text(encoding="utf-8")
        for path, digest in (
            ("utf8-decoder/LICENSE", "3f712e5fbdfdbd5ee7d9b8c8152580220df55de47f4eba2f26c95c4de19ad096"),
            ("glibc/LICENSE", "b634ab5640e258563c536e658cad87080553df6f34f62269a21d554844e58bfe"),
        ):
            with self.subTest(path=path):
                self.assertIn(path, notice)
                self.assertEqual(hashlib.sha256((V8 / path).read_bytes()).hexdigest(), digest)

    def test_glibc_tables_keep_the_original_licence_grant(self):
        # The first 17 lines of branred.h and sincostab.c are identical.
        notice = (V8 / "NOTICE").read_bytes()
        start = notice.index(b"/*\n")
        header = notice[start:notice.index(b" */\n", start) + 4]
        self.assertEqual(hashlib.sha256(header).hexdigest(),
                         "1564cadfebba6136cba4c4c711f5cab48e38631b7b313544efe0c11559c6b07e")

    def test_table_locations_match_the_pinned_prebuilt(self):
        notice = (V8 / "NOTICE").read_text(encoding="utf-8")
        self.assertIn("d623e7b66d22b878a13763e88c9b154bab22438f/149.0.7827.5/arm64/webview.apk", notice)
        self.assertIn("SHA-256 " + webview_credits.PREBUILT_SHA256, notice)
        self.assertIn("e11828fd7b797af0ed52d4c775057d590240f2d5/DEPS", notice)
        self.assertIn("5a0cd8bf1802ad5130b3e21808a947bfe595c254/third_party/", notice)
        # Each complete initializer matched once in each libwebviewchromium.so.
        rows = [line.split() for line in notice.splitlines()
                if line.startswith(("Source ", "utf8-decoder/", "glibc/"))]
        self.assertEqual(rows, [
            ["Source", "Array", "Bytes", "arm64-v8a", "armeabi-v7a"],
            ["utf8-decoder/utf8-decoder.h", "transitions", "256", "7668220", "8788072"],
            ["utf8-decoder/utf8-decoder.h", "states", "108", "7668476", "8788328"],
            ["utf8-decoder/generalized-utf8-decoder.h", "transitions", "256", "4630680", "7165883"],
            ["utf8-decoder/generalized-utf8-decoder.h", "states", "88", "4630936", "7166139"],
            ["glibc/src/sysdeps/ieee754/dbl-64/sincostab.c", "__sincostab", "3520", "7307264", "8594824"],
            ["glibc/src/sysdeps/ieee754/dbl-64/branred.h", "toverp", "600", "7306664", "8594224"],
        ])


if __name__ == "__main__":
    unittest.main()
