"""Run the documented Android patch commands against small local source trees."""

from pathlib import Path
import subprocess
import tempfile
import unittest

IMAGE = Path(__file__).resolve().parents[2] / "Android/Image"
README = (IMAGE / "README.md").read_text()
HELPER = "player_patches() (" + README.split("player_patches() (", 1)[1].split("\nplayer_patches apply\n", 1)[0]

# Use real git apply, substituting only the revision lookup and an optional late error.
GIT = r"""
git() {
  if [[ $3 == rev-parse ]]; then
    cat "$2/revision"
  elif [[ $* != *--check* && ( $2 == "$fail_project" ||
          ( $fail_project == rollback && ( $2 == device/generic/goldfish || $* == *--reverse* ) ) ) ]]; then
    return 1
  else
    command git "$@"
  fi
}
if player_patches "$@"; then exit 0; else exit 1; fi
"""


class SourcePatchTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.first = self.root / "device/google/cuttlefish"
        self.second = self.root / "device/generic/goldfish"
        self.patches = self.root / "vendor/emulatte/Image"
        self.patches.mkdir(parents=True)
        for project in (self.first, self.second):
            project.mkdir(parents=True)
            revision = HELPER.split(f"'{project.relative_to(self.root)} ", 1)[1].split()[0]
            (project / "revision").write_text(revision + "\n")
            (project / "config").write_text("original\n")
        (self.first / "virt").write_text("original\n")
        for name, path in (("cuttlefish", "config"), ("goldfish-hwc3", "config"),
                           ("cuttlefish-reduced-virt", "virt")):
            (self.patches / f"{name}.patch").write_text(
                f"--- a/{path}\n+++ b/{path}\n@@ -1 +1 @@\n-original\n+changed\n")

    def run_helper(self, *args, fail_project="", success=True):
        command = 'set -eu\nfail_project="$1"; shift\n' + HELPER + "\n" + GIT
        result = subprocess.run(["bash", "-c", command, "test", fail_project, *args],
                                cwd=self.root, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        return result.stderr

    def check_files(self, first, second):
        self.assertEqual((self.first / "config").read_text(), first + "\n")
        self.assertEqual((self.second / "config").read_text(), second + "\n")

    def test_repeat_apply_and_remove_and_keep_optional_comparison_separate(self):
        for mode, expected in (("apply", "changed"), ("remove", "original")):
            for _ in range(2):
                self.run_helper(mode)
                self.check_files(expected, expected)
            if mode == "apply":
                self.run_helper("apply", "reduced-virt")
                self.assertIn("reduced-virt", self.run_helper("remove", success=False))
                self.check_files("changed", "changed")
                self.run_helper("remove", "reduced-virt")

    def test_second_revision_mismatch_leaves_first_tree_untouched(self):
        (self.second / "revision").write_text("other\n")
        self.assertIn("Unexpected revision", self.run_helper("apply", success=False))
        self.check_files("original", "original")

    def test_incompatible_second_patch_fails_even_inside_a_conditional(self):
        (self.second / "config").write_text("user edit\n")
        self.run_helper("apply", success=False)
        self.check_files("original", "user edit")

    def test_late_failure_reverts_only_this_calls_changes_in_either_direction(self):
        for mode, expected in (("apply", "original"), ("remove", "changed")):
            self.run_helper(mode, fail_project="device/generic/goldfish", success=False)
            self.check_files(expected, expected)
            self.run_helper(mode)

        (self.first / "config").write_text("changed\n")
        self.run_helper("apply", fail_project="device/generic/goldfish", success=False)
        self.check_files("changed", "original")

    def test_failed_rollback_names_the_checkout_to_inspect(self):
        error = self.run_helper("apply", fail_project="rollback", success=False)
        self.assertIn("Rollback failed for cuttlefish in device/google/cuttlefish", error)
        self.check_files("changed", "original")

    def test_refuse_unknown_mode_or_variant(self):
        for args in ((), ("update",), ("apply", ""), ("apply", "typo"), ("apply", "reduced-virt", "more")):
            with self.subTest(args=args):
                self.run_helper(*args, success=False)
                self.check_files("original", "original")
