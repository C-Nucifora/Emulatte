"""Run with python3 -B Tests/Android/test_preflight.py. No AOSP checkout needed."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


PREFLIGHT = Path(__file__).resolve().parents[2] / "Android/Image/preflight.sh"


class PreflightFixture(unittest.TestCase):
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
        # Read simulated kernel files. Ignore the host's namespace policy.
        (self.root / "proc/self").mkdir(parents=True)
        self.meminfo = self.root / "proc/meminfo"
        self.meminfo.write_text("MemTotal: 1024 kB\nSwapTotal: 1024 kB\n")
        self.tool("cat", 'case "$1" in /sys/fs/cgroup/*) exec /bin/cat "$HOME$1";; esac')
        self.tool("awk", 'case "$2" in /proc/*) exec /usr/bin/awk "$1" "$HOME$2";; esac\n'
                         'exec /usr/bin/awk "$@"')
        self.tool("git", '[ "$1" = --version ] && echo git version 1.7.9')
        self.tool("python3", "echo Python 3.10")
        self.tool("repo", ': > "$HOME/repo-invoked"')
        self.tool("df", "echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'\n"
                        'echo "disk - - ${FREE_KB:-0} - /"')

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


class MemoryTests(PreflightFixture):
    def setUp(self):
        super().setUp()
        # Simulate a case-sensitive checkout even on a case-insensitive host.
        (self.bin / "tr").unlink()
        self.tool("tr", '[ "$1" = -d ] || echo swapped')
        self.meminfo.write_text(f"MemTotal: {96 * 10**9 // 1024} kB\n"
                                f"SwapTotal: {8 * 10**9 // 1024} kB\n")
        self.membership = self.root / "proc/self/cgroup"
        self.membership.write_text("3:cpu:/legacy\n0::/jobs/build/worker\n")

    def limit(self, group, value):
        directory = self.root / "sys/fs/cgroup" / group
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "memory.max").write_text(f"{value}\n")

    def test_tighter_ancestor_triggers_soong_warning(self):
        self.limit("jobs/build/worker", 80 * 10**9)
        self.limit("jobs/build", "max")
        self.limit("jobs", 16 * 1024**3)
        self.limit("", 64 * 10**9)
        report = self.preflight(0)
        self.assertIn("WARN  17 GB RAM for the build", report)
        self.assertIn("96 GB physical RAM", report)
        self.assertIn("cgroup v2 memory.max", report)
        self.assertIn("Soong warns at 16 GiB or less", report)
        self.assertIn("INFO  swap: 8 GB", report)

    def test_leaf_limit_with_missing_parent_files(self):
        self.limit("jobs/build/worker", 64 * 10**9 - 1)
        report = self.preflight(0)
        self.assertIn("WARN  63 GB RAM for the build", report)
        self.assertNotIn("Soong warns", report)

    def test_missing_leaf_still_checks_ancestors(self):
        self.limit("jobs", 16 * 1024**3 + 1)
        report = self.preflight(0)
        self.assertIn("WARN  17 GB RAM for the build", report)
        self.assertNotIn("Soong warns", report)

    def test_namespace_root_limit_can_meet_the_minimum(self):
        self.membership.write_text("0::/\n")
        self.limit("", 64 * 10**9)
        self.assertIn("PASS  64 GB RAM for the build", self.preflight(0))

    def test_missing_unlimited_or_larger_limits_leave_physical_ram(self):
        for value in (None, "max", "invalid", 128 * 10**9, 2**64 - 1):
            with self.subTest(value=value):
                if value is not None:
                    self.limit("jobs/build/worker", value)
                self.assertIn("PASS  96 GB RAM; AOSP", self.preflight(0))

    def test_missing_or_unusable_membership_ignores_unrelated_root_limit(self):
        self.limit("", 8 * 10**9)
        self.membership.unlink()
        for entry in (None, "3:memory:/legacy", "0::", "0::/../outside"):
            with self.subTest(entry=entry):
                if entry is not None:
                    self.membership.write_text(f"{entry}\n")
                self.assertIn("PASS  96 GB RAM; AOSP", self.preflight(0))


@unittest.skipUnless(sys.platform == "linux", "checkout tests use /proc/self/cwd")
class PreflightTests(PreflightFixture):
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
