"""Drive the development lab through both simulator sockets."""

from contextlib import ExitStack, redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

import lab
from sim import Simulator


class LabTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.sim = stack.enter_context(Simulator(self.root, primary=True))
        self.props = {"ro.debuggable": "1", "ro.build.type": "userdebug",
                      "ro.build.fingerprint": "lab"}
        stack.enter_context(patch("lab.adb", side_effect=lambda *args: self.props[args[-1]]))

    def run_lab(self, *args):
        output = io.StringIO()
        with redirect_stdout(output), redirect_stderr(io.StringIO()):
            lab.main(["--runtime", str(self.root), *map(str, args)])
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def test_display_launch_and_cleanup(self):
        screen = self.run_lab("create", 1, 720, 1280, 60)[0]["display"]
        self.assertIn(screen, self.run_lab("displays")[0]["displays"])
        display = screen["id"]
        self.assertNotEqual(display, 1)
        app = self.sim.app
        self.run_lab("launch", display, app["package"])
        self.run_lab("launch", display, app["package"], app["activity"])
        self.assertEqual(self.sim.launches, [display, display])
        with self.assertRaises(ValueError):
            self.run_lab("launch", display, app["package"], "unknown")
        with self.assertRaises(ValueError):
            self.run_lab("create", 1, 720, 1280, 60)
        with self.assertRaises(ValueError):
            self.run_lab("remove", 1, display + 1)
        self.run_lab("remove", 1, display)
        self.assertFalse(self.sim.screens)

    def test_refuses_release_and_unknown_engines_before_guest_access(self):
        for answer in ("stats subscribe-displays verified-boot", "stats", ""):
            with patch.object(self.sim, "command", return_value=answer):
                with self.assertRaisesRegex(ValueError, "developer engine"):
                    self.run_lab("displays")
        self.assertFalse(self.sim.operations)

    def test_every_command_refuses_a_release_instance(self):
        original = self.sim.request

        def release(op, req):
            reply = original(op, req)
            if op == "image.info":
                reply["image"]["type"] = "user"
            return reply

        with patch.object(self.sim, "request", side_effect=release):
            for args in (("displays",), ("create", 1, 720, 1280, 60), ("remove", 1, 8),
                         ("launch", 0, "app"), ("log",), ("watch", 0, "--allow-accessibility"),
                         ("field", 0, "--allow-accessibility")):
                with self.subTest(args=args), self.assertRaisesRegex(ValueError, "development"):
                    self.run_lab(*args)
        self.assertEqual(set(self.sim.operations), {"image.info"})
        self.assertEqual(set(self.sim.commands), {"features"})

    def test_log_requires_the_final_success_frame(self):
        self.assertGreater(self.run_lab("log")[0]["bytes"], 0)
        self.sim.faults.add("log_no_final")
        with self.assertRaises(ConnectionError):
            self.run_lab("log")

    def test_log_checks_both_sides_of_each_deadline(self):
        self.sim.faults.add("log_cooldown")
        self.sim.log_clock = lambda: self.now
        for mode, seconds in (("completed", 60), ("interrupted", 360)):
            self.now = 1000
            self.sim.next_log = 0
            if mode == "interrupted":
                self.sim.faults.add("log_interrupted")
            with patch.object(lab, "time", wraps=lab.time) as clock:
                clock.monotonic.side_effect = self.sim.log_clock
                clock.sleep.side_effect = self.advance
                rows = self.run_lab("log", "--check", mode)
            self.assertEqual([row["elapsed"] for row in rows if "code" in row], [0, seconds - 1])
            self.assertEqual(rows[-1]["checked"], seconds)
            self.assertEqual(rows[-1]["elapsed"], seconds + 1)
            self.assertGreater(rows[-1]["bytes"], 0)

    def advance(self, seconds):
        self.now += seconds

    def test_watch_and_action_share_the_live_grant(self):
        with patch("sys.stdin", io.StringIO('{"node":2,"action":"focus"}\n')):
            rows = self.run_lab("watch", 0, "--interactive", "--allow-accessibility")
        self.assertEqual([r["event"] for r in rows], ["snapshot", "action"])
        self.assertIn("received_ns", rows[0])
        self.assertEqual(self.sim.operations[-4:],
                         ["a11y.status", "a11y.connect", "a11y.watch", "a11y.action"])

    def test_watch_needs_permission_and_refuses_revoked_grants(self):
        with self.assertRaisesRegex(ValueError, "permission"):
            self.run_lab("watch", 0, "--once")
        self.assertNotIn("a11y.status", self.sim.operations)
        self.sim.faults.add("revoked")
        with self.assertRaises(lab.Unavailable):
            self.run_lab("watch", 0, "--once", "--allow-accessibility")
        self.assertNotIn("a11y.connect", self.sim.operations)

    def test_samples_use_the_current_editor_and_only_the_selected_field(self):
        screen = self.run_lab("create", 1, 720, 1280, 60)[0]["display"]
        self.sim.screens[1].editor = True
        self.sim.screens[1].text = "synthetic"
        dump = ("history: inputType=0x81\n  mInputStarted=true mInputViewStarted=true\n"
                "  mInputEditorInfo:\n    inputType=0x91 imeOptions=0\n  hintText=private")
        with patch("lab_watch.adb", return_value=dump), patch("sys.stdin", io.StringIO(
                '{"phase":"revealed-focused","node":2}\n')):
            rows = self.run_lab("--adb", "test", "field", screen["id"], "--allow-accessibility")
        self.assertNotIn("synthetic", str(rows[0]))
        self.assertEqual(rows[1]["node"]["value"], "synthetic")
        self.assertEqual(rows[1]["inputType"], "0x91")
        self.assertTrue(rows[1]["same_id"])
        self.assertNotIn("private", str(rows))

    def test_watch_keeps_sequence_across_lock_and_drops_old_nodes(self):
        def commands():
            self.sim.emit("a11y.watch", event="locked")
            with self.sim.lock:
                peer, = self.sim.watchers["a11y.watch"]
                self.sim.tree(peer)
            if not received.wait(2):
                self.fail("No second snapshot")
            yield '{"node":2,"action":"focus"}'

        received = threading.Event()
        emit = lab.emit

        def observe(**row):
            emit(**row)
            if row.get("seq") == 2:
                received.set()

        with patch("sys.stdin", commands()), patch.object(lab, "emit", observe):
            rows = self.run_lab("watch", 0, "--interactive", "--allow-accessibility")
        self.assertEqual([r["seq"] for r in rows if "seq" in r], [1, 2])
        self.assertIn("locked", [r["event"] for r in rows])

    def test_no_adb_observation_from_a_release_or_mismatched_build(self):
        for key in self.props:
            with patch.dict(self.props, {key: "other"}):
                with self.assertRaisesRegex(ValueError, "same debuggable"):
                    self.run_lab("--adb", "test", "field", 0, "--allow-accessibility")
        self.assertNotIn("a11y.connect", self.sim.operations)
