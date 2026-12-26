"""Check that work branches only restore the caches populated by main."""

from pathlib import Path
import re
import unittest

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"


class CacheWorkflowTests(unittest.TestCase):
    def test_only_main_saves_cache_misses(self):
        for workflow, job, restore_id in (
            ("ci", "macos", "swift_cache"),
            ("ci", "linux-swift", "toolchain_cache"),
            ("guest", "guest", "guest_cache"),
        ):
            with self.subTest(workflow=workflow, job=job):
                source = (WORKFLOWS / f"{workflow}.yml").read_text()
                self.assertNotRegex(source, r"uses:\s*['\"]?actions/cache@")
                body = source.split(f"\n  {job}:\n", 1)[1]
                body = re.split(r"\n  \S", body, maxsplit=1)[0]
                steps = [step for step in body.split("\n      - ") if "uses: actions/cache/" in step]
                self.assertEqual(len(steps), 2)
                restore, save = steps
                self.assertIn("uses: actions/cache/restore@", restore)
                self.assertIn(f"        id: {restore_id}", restore.splitlines())
                self.assertIn("uses: actions/cache/save@", save)
                outputs = f"steps.{restore_id}.outputs"
                condition = f"github.ref == 'refs/heads/main' && {outputs}.cache-hit != 'true'"
                self.assertIn(f"        if: {condition}", save.splitlines())
                self.assertIn("          key: ${{ " + outputs + ".cache-primary-key }}", save.splitlines())
