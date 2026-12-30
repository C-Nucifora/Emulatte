"""Check the Microdroid strace credits without Android sources or images."""

import hashlib
from pathlib import Path
import unittest

STRACE = Path(__file__).resolve().parents[2] / "ThirdParty/Android/Microdroid/strace"


class MicrodroidStraceTests(unittest.TestCase):
    def test_project_files_match_android_ci_17174557(self):
        for name, digest in (
            ("COPYING", "df862ba273812c589fd69acc74197a25d38c5295baccab00a62d39d1894c0253"),
            ("CREDITS", "3d0ef1157c7407a2cd744c20887d127cda8f556359d87eb6dd31bf26e82b3c74"),
        ):
            with self.subTest(name=name):
                self.assertEqual(hashlib.sha256((STRACE / name).read_bytes()).hexdigest(), digest)

    def test_credits_and_shared_terms_reproduce_the_source_headers(self):
        terms = (STRACE / "COPYING").read_bytes().split(b"\n\n", 1)[1]
        lines = [b" * " + line if line else b" *" for line in terms.splitlines()]
        suffix = b"\n *\n" + b"\n".join(lines) + b"\n"
        rows = []
        for block in (STRACE / "NOTICE").read_bytes().rstrip(b"\n").split(b"\n\n"):
            paths, marker, credits = block.partition(b"\n * ")
            if not marker:
                continue
            for path in paths.splitlines():
                # pathtrace.c has one more blank comment line before the closing delimiter.
                blank = b" *\n" if path == b"pathtrace.c" else b""
                header = b"/*" + marker + credits + suffix + blank + b" */\n"
                rows.append(path + b"\n" + header)
        self.assertEqual(len(rows), 229)
        self.assertEqual(hashlib.sha256(b"".join(sorted(rows))).hexdigest(),
                         "d3f6528d141fbe909b14caff49ccb2ebd710b5348e50bd87ab7821160e014274")


if __name__ == "__main__":
    unittest.main()
