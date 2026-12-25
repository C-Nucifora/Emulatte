"""Check that Android verifies system_other in a release, or that nothing of it is left."""

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Android/Image/release"), str(ROOT / "Android/Image/remix")]
import release
import system_other

FSTAB = """# comment
system                    /postinstall ext4   ro,nosuid,nodev,noexec  slotselect_other,logical
system                    /postinstall erofs  ro,nosuid,nodev,noexec  slotselect_other,logical
/dev/block/by-name/system /postinstall erofs  ro,nosuid,nodev,noexec  slotselect_other
"""
MISC = """ab_update=true
avb_system_other_add_hashtree_footer_args=--rollback_index 5
avb_system_other_key_path=/k/avb.pem
avb_vbmeta_system=system
building_system_other_image=true
building_system_image=true
system_other_disable_sparse=true
"""


class SystemOther(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.tree = self.root / "tree"
        for name, text in {
                system_other.FSTAB: FSTAB, system_other.KEY: "key", "META/misc_info.txt": MISC,
                "META/system_other_filesystem_config.txt": "", "SYSTEM_OTHER/system-other-odex-marker": "",
                "SYSTEM/build.prop": "ro.a=1\nro.cp_system_other_odex=1\nro.b=2\n"}.items():
            (self.tree / name).parent.mkdir(parents=True, exist_ok=True)
            (self.tree / name).write_text(text)

    def image(self):
        """The two files as they are in the unpacked image."""
        fs = self.root / "fs"
        for name, place in ((system_other.FSTAB, "system/system/etc/fstab.postinstall"),
                            (system_other.KEY, "product/etc/security/avb/system_other.avbpubkey")):
            (fs / place).parent.mkdir(parents=True, exist_ok=True)
            (fs / place).unlink(missing_ok=True)
            if (self.tree / name).exists():
                (fs / place).write_bytes((self.tree / name).read_bytes())
        return fs

    def test_only_the_line_with_the_key_is_left(self):
        with self.assertRaisesRegex(ValueError, "without checking"):
            system_other.verify(self.image(), b"key", True)
        system_other.require_check(self.tree)
        lines = system_other.entries((self.tree / system_other.FSTAB).read_text())
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].endswith("logical,avb_keys=/product/etc/security/avb/system_other.avbpubkey"))
        system_other.verify(self.image(), b"key", True)
        with self.assertRaisesRegex(ValueError, "without checking"):
            system_other.verify(self.image(), b"another key", True)

    def test_a_changed_build_stops_the_flow(self):
        (self.tree / system_other.KEY).unlink()
        with self.assertRaisesRegex(ValueError, "no longer"):
            system_other.require_check(self.tree)

    def test_leaving_it_out(self):
        system_other.leave_out(self.tree, [self.tree / "SYSTEM/build.prop"])
        self.assertEqual((self.tree / "META/misc_info.txt").read_text(),
                         "ab_update=true\navb_vbmeta_system=system\nbuilding_system_image=true\n")
        self.assertEqual((self.tree / "SYSTEM/build.prop").read_text(), "ro.a=1\nro.b=2\n")
        self.assertFalse((self.tree / "SYSTEM_OTHER").exists())
        system_other.verify(self.image(), b"key", False)

    def test_the_signer_gets_no_key_for_a_missing_partition(self):
        for other in (True, False):
            command = release.sign_command(Path("in"), Path("out"), Path("/k"), {}, {}, {}, other)
            self.assertEqual("--avb_system_other_key" in command, other)
            self.assertIn("--avb_vbmeta_system_key", command)

    def test_a_release_has_it_unless_a_test_asks(self):
        base = ["/tmp/release-work", "--keys", "/tmp/k", "--version", "1"]
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertTrue(release.arguments(base).other)
            self.assertFalse(release.arguments(base + ["--without-system-other"]).other)


if __name__ == "__main__":
    unittest.main()
