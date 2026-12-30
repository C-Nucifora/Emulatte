"""Check the crosvm FUSE source credits without an Android image or network."""

import hashlib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NOTICE = ROOT / "ThirdParty/Android/Microdroid/FUSE/NOTICE"


class MicrodroidFuseNoticeTests(unittest.TestCase):
    def test_headers_match_the_pinned_crosvm_sources(self):
        # Each group of source paths shares the next three-line header.
        blocks = NOTICE.read_bytes().split(b"\n\n")
        headers = {}
        for paths, header in zip(blocks, blocks[1:]):
            if paths.startswith(b"fuse/src/"):
                for path in paths.splitlines():
                    self.assertNotIn(path, headers)
                    headers[path] = hashlib.sha256(header + b"\n").hexdigest()

        # SHA-256 of lines 1 to 3, including the final newline.
        credit_2019 = "8fe094dca960e18b6c416e63767aade6541b80ce3d375f78509959d07a3b8f59"
        credit_2020 = "303f9fd96e29079357d4b5a416325c01e749a437120532146c1a45363bae76c6"
        self.assertEqual(headers, {
            b"fuse/src/filesystem.rs": credit_2019,
            b"fuse/src/fuzzing.rs": credit_2019,
            b"fuse/src/lib.rs": credit_2020,
            b"fuse/src/mount.rs": credit_2020,
            b"fuse/src/server.rs": credit_2019,
            b"fuse/src/sys.rs": credit_2019,
            b"fuse/src/worker.rs": credit_2020,
        })

    def test_notice_identifies_the_existing_licence_in_the_stock_apex(self):
        notice = NOTICE.read_bytes()
        for reference in (
            b"authfs", b"zipfuse", b"libfuse_rust", b"com.android.virt.apex",
            b"4777ca8ce9fd4f089e88af15fce91131",
            b"bf4364a7e23ef770fa980db2ba75d2fbb813414d/LICENSE\n"
            b"SHA-256 c1d1dea1a52ff09809c990efd95cbcd0dd98f9bd52a58d5c09cfbac218e32511",
            b"assets/NOTICE.html.gz\n"
            b"SHA-256 2ce19f8fbad62f85112f5a1a956126c9ed0b25257e1d33ca6de7754f2ce605ae",
        ):
            self.assertIn(reference, notice)


if __name__ == "__main__":
    unittest.main()
