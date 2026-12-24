"""Run with python3 -B Tests/Android/test_preflight.py on Linux. No AOSP checkout needed."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


PREFLIGHT = Path(__file__).resolve().parents[2] / "Android/Image/preflight.sh"


@unittest.skipUnless(sys.platform == "linux", "preflight reads Linux /proc/meminfo")
class PreflightTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for name in ("dirname", "tr"):
            (self.bin / name).symlink_to("/usr/bin/" + name)

        # Use a private PATH so no probe can run the developer's Git or repo.
        self.tool("uname", '[ "$1" = -s ] && echo Linux || echo x86_64')
        self.tool("getconf", '[ "$1" = GNU_LIBC_VERSION ] && echo glibc 2.17 || echo 1')
        self.tool("sed", ":")  # No distribution-specific checks.
        self.tool("cat", ":")  # No host namespace policy.
        self.tool("git", '[ "$1" = --version ] && echo git version 1.7.9')
        self.tool("python3", "echo Python 3.10")
        self.tool("repo", ': > "$HOME/repo-invoked"')
        self.tool("df", "echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'\n"
                        'echo "disk - - ${FREE_KB:-0} - /"')
        self.tool("awk", 'if [ "$2" = /proc/meminfo ]; then echo 1024; '
                         'else exec /usr/bin/awk "$@"; fi')

    def tool(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def snapshot(self):
        # Directory timestamps also catch probe files removed before the script exits.
        return {p: p.lstat().st_ctime_ns for p in (self.root, *self.root.rglob("*"))}

    def preflight(self, status, *args, **env):
        before = self.snapshot()
        # Keep spaces and PATH separators in TMPDIR out of the simulated checkout.
        env.update(PATH="./bin", PWD="/proc/self/cwd", HOME=str(self.root), TMPDIR=str(self.root))
        result = subprocess.run(["/bin/bash", PREFLIGHT, *args], cwd=self.root, env=env,
                                capture_output=True, text=True)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        if status == 2:
            self.assertEqual(result.stdout, "")
            return result.stderr
        self.assertEqual(result.stderr, "")
        report = result.stdout
        failures = report.count("FAIL  ")
        warnings = report.count("WARN  ")
        self.assertEqual(failures > 0, status == 1, report)
        self.assertTrue(report.endswith(f"{failures} failed, {warnings} warnings\n"), report)
        return report

    def test_usage(self):
        for args in (("--unknown",), ("one", "two")):
            self.assertIn("usage: preflight.sh [AOSP_DIR]", self.preflight(2, *args))
        self.assertIn("not a directory", self.preflight(2, self.bin / "repo"))

    def test_low_capacity_does_not_block_a_new_checkout(self):
        report = self.preflight(0, "new/aosp", OUT_DIR="out")
        self.assertIn(f"source tree is writable at {self.root}", report)
        self.assertIn("OUT_DIR path has no spaces: /proc/self/cwd/new/aosp/out", report)
        self.assertIn("WARN  source tree has 0 GB free", report)
        self.assertIn("to check out and build", report)
        self.assertIn("WARN  OUT_DIR has 0 GB free", report)
        self.assertIn("WARN  0 GB RAM", report)

    def test_existing_checkout_needs_less_disk_space(self):
        # At AOSP's estimated checkout size, only an existing tree has room to build.
        free_kb = str(250 * 10**9 // 1024)
        space = "source tree has 250 GB free"
        self.assertIn(f"WARN  {space}", self.preflight(0, FREE_KB=free_kb))
        (self.root / ".repo").mkdir()
        (self.root / ".repo/manifest.xml").write_text("<manifest/>")
        report = self.preflight(0, FREE_KB=free_kb)
        self.assertIn(f"PASS  {space}", report)
        self.assertIn("to build an existing checkout", report)
        self.assertIn("WARN  no global git", report)
        self.assertIn("WARN  missing host tools", report)

    def test_missing_repo_blocks_build_but_still_reports_capacity(self):
        (self.bin / "repo").unlink()
        report = self.preflight(1)
        self.assertIn("FAIL  repo launcher", report)
        self.assertIn("WARN  source tree has 0 GB free", report)
        self.assertIn("WARN  0 GB RAM", report)
        self.assertIn("1 failed,", report)

    def test_file_or_broken_link_blocks_directory_creation(self):
        (self.root / "file").touch()
        (self.root / "broken").symlink_to("absent")
        for name in ("file", "broken"):
            with self.subTest(name=name):
                report = self.preflight(1, f"{name}/aosp", OUT_DIR=f"/proc/self/cwd/{name}/")
                for label in ("source tree", "OUT_DIR"):
                    self.assertIn(f"FAIL  {label} cannot use", report)
                    self.assertNotIn(f"PASS  {label} is writable", report)
                    self.assertNotIn(f"{label} has 0 GB free", report)
                self.assertIn("2 failed,", report)

    def test_symlink_to_directory_allows_new_checkout(self):
        (self.root / "real").mkdir()
        (self.root / "link").symlink_to("real", target_is_directory=True)
        report = self.preflight(0, "link/aosp", OUT_DIR="out")
        self.assertIn(f"source tree is writable at {self.root}/real", report)
        self.assertIn(f"OUT_DIR is writable at {self.root}/real", report)

    def test_spaces_in_build_paths(self):
        report = self.preflight(1, "source tree", OUT_DIR=self.root / "build out",
                                DIST_DIR="dist files")
        for label in ("source tree", "OUT_DIR", "DIST_DIR"):
            self.assertIn(f"FAIL  {label}", report)
        self.assertIn("3 failed,", report)

    def test_unsupported_host_and_old_tools(self):
        self.tool("uname", '[ "$1" = -s ] && echo Darwin || echo arm64')
        self.tool("getconf", "echo glibc 2.9")
        self.tool("git", "echo git version 1.7.8")
        self.tool("python3", "echo Python 3.5")
        report = self.preflight(1)
        for reason in ("host OS", "host CPU", "glibc 2.9", "git 1.7.8", "python3 3.5"):
            self.assertIn(f"FAIL  {reason}", report)


if __name__ == "__main__":
    unittest.main()
