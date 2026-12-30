"""Check the offline Quit walk with real simulator processes and no Mac UI."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

SMOKE = Path(__file__).resolve().parents[1] / "UISmoke"
sys.path.insert(0, str(SMOKE))
import quit_walk


class QuitWalkTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.trace = Path(work.name) / "engine.jsonl"
        self.instance = self.trace.with_name(str(uuid4()).upper())
        self.instance.mkdir(mode=0o700)

    def start(self, instance, trace=None):
        child = subprocess.Popen([sys.executable, "-B", SMOKE / "avo-vmm", "state", "--instance", instance],
                                 env=dict(os.environ, SMOKE_TRACE=str(trace or self.trace), SMOKE_CLONE="yes"),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(child.communicate, timeout=5)
        return child

    def wait(self, description, ready):
        deadline = time.monotonic() + 5
        while not ready():
            if time.monotonic() > deadline:
                self.fail(description)
            time.sleep(0.01)

    def test_quit_must_cancel_every_helper_for_the_selected_instance(self):
        other = self.instance.with_name("other")
        other.mkdir(mode=0o700)
        with quit_walk.hold(self.trace, self.instance) as check_quit:
            self.assertEqual(self.start(other).communicate(timeout=5), (b"state=none clone=yes\n", b""))
            children = [self.start(self.instance) for _ in range(2)]

            def both_ready():
                path = Path(f"{self.trace}.quit")
                return path.exists() and path.read_text().count("\n") == 2

            self.wait("both helpers ready", both_ready)

            def quit_manager():
                for child in children:
                    child.terminate()
                    self.assertEqual(child.wait(timeout=5), 0)

            check_quit(os.getpid(), self.wait, quit_manager)
        self.assertFalse(self.trace.exists())
        self.assertFalse(Path(f"{self.trace}.hold-quit").exists())
        events = [json.loads(line) for line in Path(f"{self.trace}.quit").read_text().splitlines()]
        self.assertCountEqual([e["pid"] for e in events if e["event"] == "cancelled"], [c.pid for c in children])

    def test_a_set_aside_copy_is_a_separate_instance(self):
        other = self.instance.with_name(f"{self.instance.name} set aside {uuid4()}")
        other.mkdir(mode=0o700)
        trace = self.trace.with_name("other.jsonl")

        def stop(helper):
            helper.terminate()
            self.assertEqual(helper.wait(timeout=5), 0)

        with quit_walk.hold(trace, other) as check_other:
            sibling = self.start(other, trace)
            self.wait("set-aside helper ready", lambda: Path(f"{trace}.quit").exists())
            with quit_walk.hold(self.trace, self.instance) as check_quit:
                selected = self.start(self.instance)
                check_quit(os.getpid(), self.wait, lambda: stop(selected))
                self.assertIsNone(sibling.poll())
            check_other(os.getpid(), self.wait, lambda: stop(sibling))

    def test_the_state_timeout_cannot_pass_for_cancellation(self):
        with quit_walk.hold(self.trace, self.instance) as check_quit:
            child = self.start(self.instance)

            def timeout():
                child.kill()
                child.wait(timeout=5)

            with self.assertRaisesRegex(RuntimeError, "did not cancel"):
                check_quit(os.getpid(), self.wait, timeout)

    def test_a_failed_walk_releases_the_waiting_helper(self):
        with self.assertRaisesRegex(RuntimeError, "did not cancel"):
            with quit_walk.hold(self.trace, self.instance) as check_quit:
                child = self.start(self.instance)
                check_quit(os.getpid(), self.wait, lambda: None)
        self.assertIn(b"released the state check", child.communicate(timeout=5)[1])
        self.assertFalse(Path(f"{self.trace}.hold-quit").exists())

    def test_a_late_helper_without_a_receipt_also_fails(self):
        with quit_walk.hold(self.trace, self.instance) as check_quit:
            child = self.start(self.instance)

            def quit_manager():
                child.terminate()
                self.assertEqual(child.wait(timeout=5), 0)

            with patch("quit_walk.subprocess.run", return_value=subprocess.CompletedProcess([], 0, "123", "")):
                with self.assertRaisesRegex(RuntimeError, "Unexpected state helpers after Quit"):
                    check_quit(os.getpid(), self.wait, quit_manager)


if __name__ == "__main__":
    unittest.main()
