"""Check development image identity without a Git repository or Android tools."""

import contextlib
import hashlib
import io
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

TOOL = Path(__file__).resolve().parents[2] / "Android/Image/remix"
sys.path.insert(0, str(TOOL))
import remix


class ImageStamp(unittest.TestCase):
    def test_revision_payload_and_stock_build(self):
        path = TOOL / "payload.json"
        for status, suffix in (("", ""), (" M Android/Image/input/input.mk", "-dirty"),
                               ("?? untracked", "-dirty")):
            with self.subTest(status=status), contextlib.redirect_stdout(io.StringIO()):
                data = {"properties": {}, "files": []}
                with patch("subprocess.check_output", side_effect=["", "a" * 40, status]):
                    remix.stamp(data, "123", path)
                self.assertEqual(data["properties"], {"system_ext": {
                    "ro.emulatte.revision": "a" * 40 + suffix,
                    "ro.emulatte.payload_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                    "ro.emulatte.stock_build": "123",
                    "ro.emulatte.features": "",
                }})

    def test_reject_shadowed_stamp(self):
        data = {"properties": {"product": {"ro.emulatte.features": "other"}}, "files": []}
        with patch("subprocess.check_output", side_effect=["", "a" * 40, ""]):
            with self.assertRaisesRegex(ValueError, "reserved"):
                remix.stamp(data, "123", TOOL / "payload.json")


if __name__ == "__main__":
    unittest.main()
