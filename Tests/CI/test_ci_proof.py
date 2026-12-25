"""Check the proof workflow against old code and real test runner output."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Tools"))
import ci_proof


class CheckoutTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Path(folder.name)
        self.git("init", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.org")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / "value.py").write_text("answer = 0\n")
        self.git("add", ".")
        self.git("commit", "-m", "old code")
        self.base = self.git("rev-parse", "HEAD")
        self.git("switch", "-c", "work/fix")
        (self.repo / "value.py").write_text("answer = 1\n")
        (self.repo / "Tests/CI").mkdir(parents=True)
        (self.repo / "Tests/CI/test_value.py").write_text(
            "import unittest, value\n"
            "class Answer(unittest.TestCase):\n"
            "    def test_answer(self): self.assertEqual(value.answer, 1)\n"
            "    def test_other(self): self.fail('unrelated')\n"
        )
        (self.repo / "Tests/CI/test_link.py").symlink_to("../../value.py")
        self.git("add", ".")
        self.git("commit", "-m", "fix and test")
        self.fix = self.git("rev-parse", "HEAD")
        self.git("switch", "main")

    def git(self, *args):
        result = subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True, text=True)
        return result.stdout.strip()

    def proof(self, **changes):
        inputs = dict(BASE_REF=self.base, TEST_REF=self.fix, TEST_FILE="Tests/CI/test_value.py",
                      SUITE="python", FILTER="Answer.test_answer", EXPECTED="0 != 1")
        inputs.update(changes)
        return subprocess.run(
            [sys.executable, "-B", ci_proof.__file__], cwd=self.repo,
            env=dict(os.environ, **inputs), text=True, capture_output=True,
        )

    def test_only_the_selected_test_runs_on_the_old_sources(self):
        result = self.proof()
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("Ran 1 test", result.stdout)
        self.assertNotIn("unrelated", result.stdout)
        self.assertEqual((self.repo / "value.py").read_text(), "answer = 0\n")

    def test_rejects_an_unexpected_failure(self):
        self.assertNotEqual(self.proof(EXPECTED="unexpected").returncode, 0)

    def test_rejects_a_passing_test(self):
        self.assertNotEqual(self.proof(BASE_REF=self.fix).returncode, 0)

    def test_rejects_an_import_error(self):
        self.assertNotEqual(self.proof(FILTER="Missing.test_answer").returncode, 0)

    def test_requires_exact_commits(self):
        for ref in ("HEAD", "work/fix", "--help", self.fix[:7], self.fix + "^", "f" * 40,
                    self.git("rev-parse", "HEAD:value.py"), self.git("rev-parse", "HEAD^{tree}")):
            with self.subTest(ref=ref):
                self.assertNotEqual(self.proof(TEST_REF=ref).returncode, 0)
        self.assertNotEqual(self.proof(BASE_REF="main").returncode, 0)

    def test_rejects_missing_files_and_links(self):
        for path in ("Tests/CI/test_link.py", "Tests/CI/test_missing.py"):
            with self.subTest(path=path):
                self.assertNotEqual(self.proof(TEST_FILE=path).returncode, 0)

    def test_refuses_to_follow_a_link_in_the_base(self):
        (self.repo / "Tests").symlink_to(".")
        self.git("add", "Tests")
        self.git("commit", "-m", "link tests to the root")
        result = self.proof(BASE_REF=self.git("rev-parse", "HEAD"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertFalse((self.repo / "CI").exists())

    def test_preserves_local_edits(self):
        (self.repo / "value.py").write_text("answer = 2\n")
        self.assertNotEqual(self.proof().returncode, 0)
        self.assertEqual((self.repo / "value.py").read_text(), "answer = 2\n")


class TestPaths(unittest.TestCase):
    def test_suite_paths(self):
        for suite, name in (("swift-macos", "Tests/PlayerCoreTests/Packages/PackageArchiveTests.swift"),
                            ("swift-linux", "Tests/WindowTests/DisplayRotationTests.swift"),
                            ("python", "Tests/Android/test_guest_contract.py")):
            self.assertEqual(ci_proof.test_path(suite, name), Path(name))

    def test_rejects_scripts_traversal_and_other_suites(self):
        for name in ("Tests/CI/../CI/test_ok.py", "Tests//CI/test_ok.py", "/Tests/CI/test_ok.py",
                     "Tests/CI/test_*.py", "Tests/CI/test_value.py/.", "Tests/UISmoke/run.py",
                     "Tests/CI/test_value.extra.py", "Tests/Fixtures/test_x.py", "value.py",
                     "Tests/WindowTests/DisplayRotationTests.swift"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                ci_proof.test_path("python", name)
        for name in ("Tests/UISmoke/main.swift", "Tests/WindowTests/../../Package.swift",
                     "Tests/CI/test_ci_gate.py", "Tests/SurfaceProbe/main.swift",
                     "Tests/LauncherTests/LauncherSupport.swift"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                ci_proof.test_path("swift-macos", name)


class SwiftTests(unittest.TestCase):
    path = Path("Tests/SampleTests/CaseTests.swift")
    issue = "✘ Test checkAnswer() recorded an issue at CaseTests.swift:5:5: Expectation failed: answer == 1\n"
    summary = "✘ Test run with 1 test in 1 suite failed after 0.001 seconds with 1 issue.\n"

    def check(self, output, expected="answer", code=1):
        result = subprocess.CompletedProcess([], code, stdout=output)
        return ci_proof.proved(result, self.path, expected)

    def test_filter_is_one_argument(self):
        for suite in ("swift-macos", "swift-linux"):
            cmd = ci_proof.command(suite, self.path, "Case/checkAnswer")
            self.assertEqual(cmd[-2:], ["--filter", "Case/checkAnswer"])
        for value in ("", " ", "--help"):
            with self.assertRaises(ValueError):
                ci_proof.command("swift-linux", self.path, value)

    def test_matches_only_the_expected_issue_in_the_selected_file(self):
        self.assertTrue(self.check(self.issue + self.summary))
        self.assertFalse(self.check(self.issue + self.summary, "different"))
        self.assertFalse(self.check(self.issue.replace("CaseTests.swift", "Other.swift") + self.summary))
        issue = self.issue.split("Expectation failed:")[0] + "Issue recorded\n↳ wrong answer\n"
        self.assertTrue(self.check(issue + self.summary))

    def test_rejects_compile_errors_crashes_and_empty_runs(self):
        for output in ("error: build failed", self.issue, self.summary, "No matching test cases were run",
                       self.issue + self.summary + "helper exited with unexpected signal code 6"):
            self.assertFalse(self.check(output))
        for code in (0, 2, -6):
            self.assertFalse(self.check(self.issue + self.summary, code=code))
