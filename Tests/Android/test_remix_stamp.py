"""Check development image identity without a Git repository or Android tools."""

import contextlib
import hashlib
import io
import sys
import tempfile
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

    def composer_stamp(self, apex):
        data = {"properties": {}}
        with contextlib.redirect_stdout(io.StringIO()):
            remix.stamp_composer(data, apex)
        return data["properties"]["system_ext"]

    def test_composer_is_named_by_its_bytes(self):
        key = "ro.emulatte.composer_sha256"
        self.assertEqual(self.composer_stamp(None), {key: "stock"})
        with tempfile.TemporaryDirectory() as tmp:
            apex = Path(tmp) / "composer.apex"
            for data in (b"one", b"two"):
                apex.write_bytes(data)
                self.assertEqual(self.composer_stamp(apex), {key: hashlib.sha256(data).hexdigest()})
        with self.assertRaisesRegex(ValueError, "reserved"):
            remix.stamp_composer({"properties": {"vendor": {key: "other"}}}, None)

    def test_unpinned_composer_makes_the_revision_dirty(self):
        with tempfile.TemporaryDirectory() as tmp:
            apex = Path(tmp) / "composer.apex"
            apex.write_bytes(b"built")
            built = hashlib.sha256(b"built").hexdigest()
            for pins, suffix in (({"patches": (built, "service")}, ""), ({"patches": ("other", built)}, "-dirty")):
                data = {"properties": {}, "files": []}
                with patch("subprocess.check_output", side_effect=["", "a" * 40, ""]), \
                        patch("inputs.load", return_value={"patched": pins}), \
                        contextlib.redirect_stdout(io.StringIO()):
                    remix.stamp(data, "123", TOOL / "payload.json", apex)
                self.assertEqual(data["properties"]["system_ext"]["ro.emulatte.revision"], "a" * 40 + suffix)

    def test_reject_shadowed_stamp(self):
        data = {"properties": {"product": {"ro.emulatte.features": "other"}}, "files": []}
        with patch("subprocess.check_output", side_effect=["", "a" * 40, ""]):
            with self.assertRaisesRegex(ValueError, "reserved"):
                remix.stamp(data, "123", TOOL / "payload.json")


if __name__ == "__main__":
    unittest.main()
