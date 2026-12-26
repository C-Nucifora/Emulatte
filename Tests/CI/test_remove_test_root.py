"""Tests Tools/Engine/remove-test-root.sh with stand-ins for mount and hdiutil."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Tools/Engine/remove-test-root.sh"


class RemoveTestRootTests(unittest.TestCase):
    def setUp(self):
        self.root = Path("/tmp/avo." + os.urandom(4).hex())
        self.volume = self.root / "avo-punch exfat/volume"
        self.volume.mkdir(parents=True)
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        (self.volume / "data").write_text("on the volume")
        tools = tempfile.TemporaryDirectory()
        self.addCleanup(tools.cleanup)
        self.tools = Path(tools.name)
        self.table = self.tools / "table"
        self.table.write_text("/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)\n")
        self.tool("mount", f'cat "{self.table}"')
        self.tool("hdiutil", 'echo "$*" >> "$0.log"; exit 1')

    def tool(self, name, body):
        path = self.tools / name
        path.write_text(f"#!/bin/bash\n{body}\n")
        path.chmod(0o755)

    def mounted(self, *paths):
        with open(self.table, "a") as table:
            for number, path in enumerate(paths, 4):
                table.write(f"/dev/disk{number}s1 on {path} (exfat, asynchronous, local, nodev)\n")

    def run_script(self, *paths, **more):
        return subprocess.run([SCRIPT, *(paths or [self.root])], capture_output=True, text=True, timeout=50,
                              env={**os.environ, "PATH": f"{self.tools}:{os.environ['PATH']}", **more})

    def test_a_folder_without_volumes_goes(self):
        # A neighbour whose name begins the same way is not in it.
        self.mounted(f"{self.root}0/volume")
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(self.root.exists())
        self.assertFalse((self.tools / "hdiutil.log").exists())

    def test_removal_stays_on_one_file_system_after_the_last_check(self):
        self.tool("rm", 'printf "%s\\n" "$@" > "$0.log"')
        for system, option in (("darwin", "-x"), ("linux-gnu", "--one-file-system")):
            with self.subTest(system=system):
                done = self.run_script(OSTYPE=system)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual((self.tools / "rm.log").read_text().splitlines(),
                                 ["-rf", option, str(self.root.resolve())])

    def test_a_volume_is_detached_first(self):
        # macOS normally lists the physical path. Also exercise the /tmp
        # spelling in the failure cases below.
        volume = self.volume.resolve()
        self.mounted(volume, volume / "inner")
        self.tool("hdiutil", f'echo "$*" >> "$0.log"; [ -e "{self.volume}/data" ] || exit 9; '
                             f'grep -vF " on $3 (" "{self.table}" > "$0.new"; mv "$0.new" "{self.table}"')
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.tools / "hdiutil.log").read_text().splitlines(),
                         [f"detach -force {volume}/inner", f"detach -force {volume}"])
        self.assertFalse(self.root.exists())

    def test_nothing_is_deleted_if_the_detach_fails(self):
        self.mounted(self.volume)
        for body in ("exit 1", "exit 0"):  # also one that only claims to have worked
            self.tool("hdiutil", body)
            done = self.run_script()
            self.assertEqual(done.returncode, 1)
            self.assertIn(f"::error::Still mounted, so {self.root.resolve()} stays: {self.volume.resolve()}",
                          done.stderr)
            self.assertEqual((self.volume / "data").read_text(), "on the volume")

    def test_a_detach_that_hangs_is_ended_with_all_it_started(self):
        self.mounted(self.volume)
        # The one that hangs is a child, and it holds the output of the step open.
        self.tool("hdiutil", f'(sleep 3; touch "{self.tools}/late"; sleep 100) & wait')
        began = time.monotonic()
        done = self.run_script(DETACH_LIMIT="1")
        self.assertLess(time.monotonic() - began, 30)
        self.assertEqual(done.returncode, 1)
        self.assertIn(f"hdiutil did not detach {self.volume.resolve()} in 1 seconds", done.stderr)
        self.assertIn("::error::Still mounted", done.stderr)
        self.assertEqual((self.volume / "data").read_text(), "on the volume")
        time.sleep(3)
        self.assertFalse((self.tools / "late").exists(), "what it started went on")

    def test_a_detach_gets_60_seconds(self):
        self.assertIn("limit=${DETACH_LIMIT:-60}", SCRIPT.read_text())
        self.assertNotIn("DETACH_LIMIT", (ROOT / ".github/workflows/engine.yml").read_text())

    def test_nothing_is_deleted_if_nobody_knows_the_mounts(self):
        self.tool("mount", "exit 1")
        self.assertNotEqual(self.run_script().returncode, 0)
        self.assertTrue((self.volume / "data").exists())

    def test_other_folders_are_refused(self):
        with tempfile.TemporaryDirectory() as other:
            self.assertEqual(self.run_script(other).returncode, 2)
            self.assertTrue(Path(other).exists())

    def test_the_workflow_uses_it(self):
        workflow = (ROOT / ".github/workflows/engine.yml").read_text()
        self.assertIn("""trap '"$GITHUB_WORKSPACE/Tools/Engine/remove-test-root.sh" "$TMPDIR"' EXIT""", workflow)
        self.assertIn("TMPDIR=$(mktemp -d /tmp/avo.XXXXXXXX)", workflow)
        self.assertNotIn('rm -rf "$TMPDIR"', workflow)


if __name__ == "__main__":
    unittest.main()
