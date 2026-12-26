"""Check that work branches only restore the caches populated by main.

Tests/CI has no YAML dependency. These checks expect the current indentation,
one restore and save per job, and a single-line if in the order shown below.
Wrapping the condition in ${{ }} or swapping operands also requires a test edit.
"""

from pathlib import Path
import re
import unittest

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"


class CacheWorkflowTests(unittest.TestCase):
    def cache_path(self, step):
        paths = re.findall(r"^          path: (.+)$", step, re.MULTILINE)
        self.assertEqual(len(paths), 1, step)
        return paths[0]

    def test_only_main_saves_cache_misses(self):
        for workflow, job, restore_id in (
            ("ci", "macos", "swift_cache"),
            ("ci", "linux-swift", "toolchain_cache"),
            ("guest", "guest", "guest_cache"),
        ):
            with self.subTest(workflow=workflow, job=job):
                source = (WORKFLOWS / f"{workflow}.yml").read_text()
                source = re.sub(r"[ \t]+#.*", "", source)
                self.assertNotRegex(source, r"uses:\s*['\"]?actions/cache@")
                body = source.split(f"\n  {job}:\n", 1)[1]
                body = re.split(r"\n  \S", body, maxsplit=1)[0]
                self.assertNotRegex(body, r"(?m)^ *(?:- )?continue-on-error:")
                steps = ["        " + step for step in body.split("\n      - ")[1:]]
                caches = [step for step in steps if re.search(r"uses:\s*['\"]?actions/cache/", step)]
                self.assertEqual(len(caches), 2)
                restore, save = caches
                self.assertIn("actions/cache/restore@", restore)
                self.assertIn(f"        id: {restore_id}", restore.splitlines())
                self.assertIn("actions/cache/save@", save)
                self.assertEqual(save, steps[-1], "Save the cache after every build and test step")
                self.assertEqual(self.cache_path(save), self.cache_path(restore))
                outputs = f"steps.{restore_id}.outputs"
                condition = f"github.ref == 'refs/heads/main' && {outputs}.cache-hit != 'true'"
                self.assertIn(f"        if: {condition}", save.splitlines())
                self.assertIn("          key: ${{ " + outputs + ".cache-primary-key }}", save.splitlines())
