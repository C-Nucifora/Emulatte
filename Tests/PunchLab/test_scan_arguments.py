"""Exercise the scan with the Linux guest stand-ins."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import punch_lab as lab

GUEST = HERE / "standins/guest"


class ScanArgumentTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.env = dict(MAC=folder.name, PATH=f"{GUEST}:/usr/bin:/bin")

    def test_reject_misgrouped_or_extra_arguments(self):
        subprocess.run([GUEST / "stop"], env=self.env, check=True)
        device = "/dev/block/dm-1"
        for tool, *args in (
            ("stop", ""),
            ("sync", ""),
            ("id", "-u", ""),
            ("reboot", "-p", ""),
            ("getprop", "init.svc.zygote", ""),
            ("toybox", "stat", "-Lc", "%F", "%t:%T", device),
            ("toybox", "stat", "-Lc", "%F", "%t:%T", "/proc/self/fd/0"),
            ("toybox", "stat", "-Lc", "%F", f"%t:%T {device}"),
            ("toybox", "mount", "-o remount,ro", "/data"),
            ("toybox", "realpath", "-e", device, ""),
            ("toybox", "blockdev", "--setro", device),
            ("toybox", "blockdev", "--getro", "/proc/self/fd/0"),
            ("toybox", "blockdev", "--getss", device, ""),
            ("fsck.f2fs", "--dry-run", f"-f {device}"),
            ("fsck.f2fs", "--dry-run", device, ""),
            ("fsck.f2fs", "--dry-run", "-f", device, ""),
            ("awk", "-v", "mode=find", "1", "/proc/self/mountinfo", ""),
        ):
            with self.subTest(tool=tool, args=args):
                done = subprocess.run([GUEST / tool, *args], env=self.env, stdin=subprocess.DEVNULL, capture_output=True)
                self.assertEqual(done.returncode, 2, done.stderr)

    def test_scan_follows_a_different_mapper(self):
        self.env["ALT_MAPPER"] = "1"
        done = subprocess.run(["bash", "-c", "set -e\nstop\nsync\n" + lab.SCAN], env=self.env,
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(lab.judge_scans(done.stdout), "clean")
        self.assertIn(" 254:26 ", (Path(self.env["MAC"]) / "mountinfo").read_text())
        self.assertEqual([line for line in done.stdout.splitlines() if line.startswith("$ ")], [
            "$ fsck.f2fs --dry-run /dev/block/dm-26",
            "$ fsck.f2fs --dry-run -f /dev/block/dm-26"])
