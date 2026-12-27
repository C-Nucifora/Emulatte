"""Drive the removal simulator and the sheet checks without a Mac."""

import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SMOKE = Path(__file__).resolve().parents[1] / "UISmoke"
sys.path.insert(0, str(SMOKE))
import removal_walk as removal

ENGINE = [sys.executable, "-B", str(SMOKE / "avo-vmm")]


class RemovalWalkTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.instance = root / "instance"
        self.instance.mkdir(mode=0o700)
        self.record = self.instance / "Instance.json"
        self.record.write_text('{"name":"Removal test"}')
        # Read each trace line from a pipe as the real simulator emits it.
        self.trace = root / "engine.jsonl"
        self.trace.symlink_to("/dev/stderr")
        self.gate = root / "engine.jsonl.hold-removal"
        self.env = dict(os.environ, SMOKE_TRACE=str(self.trace), SMOKE_CLONE="yes")
        self.sheet = removal.REMOVE
        self.actions = []
        self.history = [dict(removalState="unreadable", instance=str(self.instance))]
        self.engine = None
        self.progress_button = "disabled"
        self.remaining_button = ""
        self.acknowledge = True
        self.change_record = False

    def state(self, instance):
        return subprocess.run([*ENGINE, "state", "--instance", instance], env=self.env,
                              text=True, capture_output=True, check=True).stdout.strip()

    def test_only_one_state_request_for_the_named_instance_is_held(self):
        other = self.instance.with_name("other")
        other.mkdir(mode=0o700)
        self.gate.write_text(str(self.instance))
        self.assertEqual(self.state(other), "state=none clone=yes")
        self.assertEqual(self.state(self.instance), "unreadable")
        self.assertFalse(self.gate.exists())
        self.assertEqual(self.state(self.instance), "state=none clone=yes")

    def events(self):
        if self.engine and self.sheet == removal.PROGRESS:
            try:
                fcntl.flock(self.held, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return self.history
            reply = json.loads(self.engine.stderr.readline())
            if self.acknowledge:
                self.history.append(reply)
            self.sheet = removal.KEEP
        return self.history

    def tool(self, command, pid, *args):
        if command == "texts":
            if self.sheet == removal.KEEP:
                reason = "Emulatte couldn’t check whether Android is using this folder"
                return json.dumps([self.sheet, f"{self.instance}\n{reason}"])
            return json.dumps([self.sheet] if self.sheet else [])
        if command == "sheets":
            if self.sheet == removal.PROGRESS:
                return '[["Please Wait"]]'
            return '[["Remove Data", "Cancel"]]' if self.sheet else "[]"
        if command == "button-state":
            self.assertEqual(args, ("Please Wait",))
            if self.sheet == removal.PROGRESS:
                self.assertIsNone(self.engine.poll())
                return self.progress_button
            return self.remaining_button if self.sheet == removal.KEEP else ""
        if command == "command-state":
            return "enabled off" if not self.sheet else "disabled off"

        self.actions.append((command, *args))
        if args == ("Remove Data", removal.REMOVE):
            self.assertIsNone(self.engine)
            self.held = self.gate.open()
            self.addCleanup(self.held.close)
            self.engine = subprocess.Popen([*ENGINE, "state", "--instance", self.instance], env=self.env,
                                           text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.addCleanup(self.check_exit)
            self.history.append(json.loads(self.engine.stderr.readline()))
            self.sheet = removal.PROGRESS
        elif args == ("Cancel", removal.KEEP):
            if self.change_record:
                self.record.write_text("{}")
            self.sheet = None
        elif args == ("Emulatte", removal.COMMAND):
            self.sheet = removal.REMOVE
        else:
            self.fail(self.actions)
        # A press may take effect even when Accessibility reports an error.
        raise subprocess.CalledProcessError(2, command, output="AXPress uncertain")

    def check_exit(self):
        output, errors = self.engine.communicate()
        self.assertEqual(self.engine.returncode, 0, errors)
        self.assertEqual(output, "unreadable\n")

    def walk(self):
        def wait(description, read):
            if not read():
                raise RuntimeError(description)

        removal.walk(1, self.tool, wait, self.trace, self.events, self.instance)

    def test_ambiguous_presses_are_confirmed_once_then_removal_is_ready_again(self):
        self.walk()
        self.assertEqual(self.actions, [("click", "Remove Data", removal.REMOVE),
                                        ("click", "Cancel", removal.KEEP),
                                        ("command", "Emulatte", removal.COMMAND)])
        self.assertEqual(self.sheet, removal.REMOVE)
        self.assertEqual(self.state(self.instance), "state=none clone=yes")

    def test_failed_progress_check_releases_the_engine(self):
        self.progress_button = "enabled"
        with self.assertRaisesRegex(RuntimeError, "effect unconfirmed.*disabled Please Wait"):
            self.walk()
        self.assertEqual(len(self.actions), 1)
        self.assertFalse(self.gate.exists())

    def test_keep_question_cannot_hide_a_stuck_progress_button(self):
        self.remaining_button = "disabled"
        with self.assertRaisesRegex(RuntimeError, "progress still visible"):
            self.walk()
        self.assertEqual(len(self.actions), 1)

    def test_keep_question_without_a_fresh_engine_reply_does_not_pass(self):
        self.acknowledge = False
        with self.assertRaisesRegex(RuntimeError, "Engine returned unreadable state"):
            self.walk()
        self.assertEqual(len(self.actions), 1)

    def test_reopening_is_not_enough_if_the_record_changed(self):
        self.change_record = True
        with self.assertRaisesRegex(RuntimeError, "changed the test instance"):
            self.walk()


if __name__ == "__main__":
    unittest.main()
