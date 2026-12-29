"""Replay the test game's MotionEvents without an Android device."""

from contextlib import redirect_stdout
import io
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import lab
import lab_controls
from lab_controls import observed


def gestures():
    # Android can reorder the pointer array. Follow the IDs and the action index.
    centre = "7 158.4 1100"
    stick = "7 158.4 1013.6"
    skill = "3 525.6 1100"
    both = [
        f"0 0 1 {centre}",
        "2 0 1 7 158.4 1060",
        f"2 0 1 {stick}",
        f"5 0 2 {skill} {stick}",
        f"2 0 2 {stick} {skill}",
    ]
    rows = both + [f"6 1 2 {stick} {skill}", f"1 0 1 {stick}"]
    rows += both + [f"6 0 2 {stick} {skill}", f"1 0 1 {skill}"]
    rows += [f"0 0 1 {centre}", f"2 0 1 {stick}", f"1 0 1 {stick}"]
    return ["ready 42 720 1280"] + [
        f"touch {i} 42 {100 + i} {row}" for i, row in enumerate(rows, 1)]


class GameControlsTests(unittest.TestCase):
    def test_mac_keeps_the_joystick_down_until_lift_or_focus_loss(self):
        centre = "contacts 2 0.22 0.859375"
        forward = "contacts 2 0.22 0.791875"
        both = forward + " 3 0.73 0.859375"
        steps = [centre, forward, both, forward, "contacts", centre, forward, both, "contacts",
                 (centre, forward), "contacts"]
        stick = None
        for step, frame in zip(lab_controls.STEPS, steps, strict=True):
            if step == "instant":
                stick = lab_controls.host_contacts(frame[0], "down", stick)
                step, frame = "move", frame[1]
            stick = lab_controls.host_contacts(frame, step, stick)
            self.assertEqual(stick, None if frame == "contacts" else 2)
        for step, frame in [
            ("release", "contacts"), ("release", both), ("press", forward), ("lift", forward),
            ("focus-lost", forward), ("press", both.replace("3 ", "2 ")),
            ("press", both.replace("0.73", "0.3")), ("move", forward.replace(" 2 ", " 3 ")),
            ("down", forward), ("down", centre.replace(" 2 ", " 1 ")),
        ]:
            with self.subTest(step=step, frame=frame), self.assertRaises(ValueError):
                lab_controls.host_contacts(frame, step, 2)

    def test_neither_down_can_move_before_the_mac_command(self):
        rows = gestures()
        for count, expected in [(3, 1), (10, 6)]:
            with self.assertRaisesRegex(ValueError, "moved before"):
                observed(rows[:count], 42, expected)
            self.assertEqual(observed(rows[:count], 42, expected + 1), expected)

    def test_time_limit_covers_the_whole_reply(self):
        probe = SimpleNamespace(stdout=io.BytesIO(b"down\n"))
        with patch("lab_controls.select.select", return_value=([probe.stdout], [], [])), \
                patch("lab_controls.time.monotonic", side_effect=[1, 1.05, 1.11]):
            with self.assertRaisesRegex(ValueError, "Incomplete reply"):
                lab_controls.receive(probe, 0.1)
        self.assertEqual(probe.stdout.read(), b"own\n")

    def test_relative_runtime_reaches_the_probe_as_an_absolute_path(self):
        with patch("lab.Lab") as session, patch("lab_controls.run") as run:
            lab.main(["--runtime", "run", "--adb", "private", "cases", "controls",
                      "--controls-probe", "probe"])
        self.assertEqual(session.call_args.args[1].runtime, Path.cwd() / "run")
        self.assertEqual(run.call_args.args[1].runtime, Path.cwd() / "run")

    def test_waits_for_the_last_finger(self):
        rows = gestures()
        self.assertEqual([observed(rows[:n], 42) for n in range(len(rows) + 1)],
                         [-1, 0, 1, 1, 2, 3, 3, 4, 5, 6, 6, 7, 8, 8, 9, 10, 11, 12, 13])

    def test_rejects_misrouted_missing_or_changed_input(self):
        for row, old, new in [
            (0, "720", "640"), (1, "42", "43"), (2, "102", "99"), (3, "touch 3", "touch 4"),
            (3, "158.4", "190"), (4, "5 0 2", "5 1 2"), (4, "525.6", "226"),
            (4, "3 525", "7 525"), (5, "7 158", "8 158"), (5, "2 0 2", "2 1 2"),
            (6, "6 1 2", "6 0 2"),
            (7, "1 0 1", "3 0 1"), (13, "6 0 2", "3 0 2"), (14, "3 525", "7 525"),
            (15, "1100", "1013.6"), (16, "7 158", "9 158"), (17, "1 0 1", "3 0 1"),
        ]:
            with self.subTest(row=row, change=new):
                rows = gestures()
                self.assertIn(old, rows[row])
                rows[row] = rows[row].replace(old, new)
                with self.assertRaises(ValueError):
                    observed(rows, 42)

    def test_leaves_running_game_alone(self):
        args = SimpleNamespace(controls_probe=Path(sys.executable))
        fixture = Mock()
        fixture.screens.return_value = {0: {}}
        with patch("lab_controls.adb", side_effect=["0", "458"]) as adb:
            with self.assertRaisesRegex(ValueError, "already running"):
                lab_controls.run(fixture, args, self.fail)
        fixture.panel.assert_not_called()
        self.assertEqual(adb.call_count, 2)

    def test_cleans_up_when_game_reports_the_wrong_display(self):
        args = SimpleNamespace(controls_probe=Path(sys.executable), timeout=1)
        fixture = Mock()
        cleanup = []

        def panel(stack, port):
            stack.callback(cleanup.append, ("remove", port))
            return 42

        def adb(args, *command):
            if command[0] == "logcat":
                return "other ready 42 720 1280\ntrial ready 43 720 1280"
            if command[1:3] == ("am", "force-stop"):
                cleanup.append(command)
            if command[1:3] == ("am", "start"):
                return "Status: ok"
            return "0" if command[-1] == "get-current-user" else ""

        fixture.panel.side_effect = panel
        fixture.screens.side_effect = [{0: {}}, {0: {}, 1: {"id": 42, "rotation": 0}}]
        with patch("lab_controls.adb", side_effect=adb), patch("lab_controls.uuid.uuid4") as uuid:
            uuid.return_value.hex = "trial"
            with self.assertRaisesRegex(ValueError, "Unexpected game display"):
                lab_controls.run(fixture, args, self.fail)
        self.assertEqual(cleanup, [
            ("shell", "am", "force-stop", "--user", "0", lab_controls.GAME), ("remove", 1)])

    def test_preview_needs_no_device(self):
        with redirect_stdout(io.StringIO()) as out:
            lab.main(["cases", "controls", "--dry-run"])
        self.assertIn("ControlsActivity", out.getvalue())
        self.assertIn("focus loss", out.getvalue())
        self.assertIn("travel time to zero", out.getvalue())
