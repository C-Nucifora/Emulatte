"""Run the headless tap case against isolated fixtures and a fake clock."""

from argparse import Namespace
from contextlib import redirect_stdout
import io
from pathlib import Path
import unittest
from unittest.mock import call, Mock, patch

import lab
import lab_taps as taps


class TapRuns(unittest.TestCase):
    def setUp(self):
        self.args = Namespace(adb="private", runtime=Path("lab"), timeout=2)
        self.panels = {0: {}}
        self.session = Mock(spec=["screens", "panel", "send"])
        self.session.screens.side_effect = lambda: self.panels.copy()
        self.session.panel.side_effect = self.create
        self.adb = self.replace("adb", side_effect=self.command)
        self.frames = self.replace("TapFrames")
        self.probe = self.frames.return_value.__enter__.return_value
        self.probe.finish.side_effect = lambda sent: dict(prefix_ms=[7.5] * len(sent))
        self.clock = self.replace("time")
        self.now = 0
        self.clock.monotonic_ns.side_effect = lambda: self.now
        self.clock.sleep.side_effect = self.advance
        self.session.send.side_effect = lambda line: self.advance(0.001)

    def replace(self, name, **options):
        change = patch.object(taps, name, **options)
        self.addCleanup(change.stop)
        return change.start()

    def advance(self, seconds):
        self.now += round(seconds * 1e9)

    def create(self, stack, port, *, report):
        self.assertFalse(report)
        self.panels[port] = dict(id=port + 40, rotation=0, width=720, height=1280)
        stack.callback(self.panels.pop, port)
        return port + 40

    def command(self, args, *cmd):
        self.assertIs(args, self.args)
        if cmd == ("shell", "am", "get-current-user"):
            return "0"
        if cmd == ("shell", "cmd", "activity", "get-started-user-state", "0"):
            return "RUNNING_UNLOCKED"
        if len(cmd) == 2 and cmd[1] in (f"pidof {taps.GAME} || true", f"pidof {taps.PACKAGE} || true"):
            return ""
        if cmd[:3] == ("shell", "am", "start"):
            return "Status: ok"
        self.assertEqual(cmd[:5], ("shell", "am", "force-stop", "--user", "0"))
        self.assertIn(cmd[5], (taps.GAME, taps.PACKAGE))

    def stopped(self):
        return [c.args[-1] for c in self.adb.call_args_list if "force-stop" in c.args]

    def test_dry_run_and_missing_adb_do_not_connect(self):
        with patch("lab.Lab") as session, redirect_stdout(io.StringIO()) as out:
            lab.main(["cases", "tap-frames", "--dry-run"])
            self.assertIn("ten centre taps", out.getvalue())
            with self.assertRaisesRegex(ValueError, "--adb"):
                lab.main(["--runtime", "run", "cases", "tap-frames"])
            session.assert_not_called()
            self.adb.assert_not_called()
            with patch("lab_taps.run") as run:
                lab.main(["--runtime", "run", "--adb", "private", "cases", "tap-frames"])
            self.assertEqual(run.call_args.args[1].runtime, Path.cwd() / "run")

    def test_two_trials_use_only_engine_input_and_their_own_panels(self):
        rows = []
        taps.run(self.session, self.args, lambda **row: rows.append(row))
        self.assertEqual([r.get("windows") for r in rows], [1, 15, None])
        self.assertEqual(rows[-1], dict(event="complete", case="tap-frames"))
        for row in rows[:2]:
            self.assertEqual(row["event"], "tap-frames")
            self.assertEqual(row["press_gap_ms"], [200.] * 9)
            self.assertEqual(row["down_to_up_ms"], [1.] * 10)
            self.assertEqual(row["up_to_frame_ms"], [7.5] * 10)
        self.assertEqual(self.session.send.call_args_list, [call("touch 1 1:16384:16384"), call("touch 1")] * 20)
        self.assertEqual(self.probe.arm.call_args_list, [call(i) for i in range(1, 11)] * 2)
        for index, finish in enumerate(self.probe.finish.call_args_list):
            waits = self.probe.wait.call_args_list[index * 10:(index + 1) * 10]
            self.assertEqual(waits, [call(n, up) for n, up in enumerate(finish.args[0], 1)])
        self.assertEqual(self.probe.finish.call_count, 2)
        self.assertEqual(self.panels, {0: {}})
        self.assertEqual(self.stopped(), [taps.GAME, taps.GAME, taps.PACKAGE])
        starts = [c.args for c in self.adb.call_args_list if "start" in c.args]
        self.assertEqual([c[c.index("--display") + 1] for c in starts],
                         ["41"] + list(map(str, range(55, 40, -1))))
        for c in starts[1:-1]:
            self.assertEqual(c[c.index("animated") + 1], "true")
            self.assertIn("0x18000000", c)
        for run, start, count in zip(self.frames.call_args_list, (starts[0], starts[-1]), (1, 15)):
            target, token, background = run.args
            self.assertEqual((target.port, target.display), (1, 41))
            self.assertIn(token, range(1, 1 << 24))
            self.assertEqual(str(token), start[start.index("tapToken") + 1])
            self.assertEqual(list(background), list(range(2, count + 1)))

    def test_refuses_busy_guest_before_creating_panels(self):
        for answers in (["10"], ["0", "RUNNING_LOCKED"], ["0", "RUNNING_UNLOCKED", "1"],
                        ["0", "RUNNING_UNLOCKED", "", "1"]):
            self.adb.side_effect = answers
            with self.assertRaises(ValueError):
                taps.trial(self.session, self.args, 1)
        self.adb.side_effect = self.command
        self.panels[2] = {}
        with self.assertRaises(ValueError):
            taps.trial(self.session, self.args, 1)
        self.session.panel.assert_not_called()
        self.session.send.assert_not_called()
        self.assertEqual(self.stopped(), [])

    def test_launch_failure_stops_only_started_fixtures(self):
        for count, package in ((1, taps.GAME), (15, taps.PACKAGE)):
            self.adb.reset_mock()
            self.adb.side_effect = ["0", "RUNNING_UNLOCKED", "", "", "Error", ""]
            with self.assertRaises(ValueError):
                taps.trial(self.session, self.args, count)
            self.assertEqual(self.stopped(), [package])
            self.assertEqual(self.panels, {0: {}})
        self.frames.assert_not_called()

    def test_lifts_even_after_a_rejected_press_or_failed_arm(self):
        for step in ("down", "arm", "wait"):
            self.session.send.reset_mock()
            self.adb.reset_mock()
            self.session.send.side_effect = [ValueError(step) if step == "down" else None, None]
            self.probe.arm.side_effect = ValueError(step) if step == "arm" else None
            self.probe.wait.side_effect = ValueError(step) if step == "wait" else None
            with self.assertRaisesRegex(ValueError, step):
                taps.trial(self.session, self.args, 15)
            self.assertEqual(self.session.send.call_args_list, [call("touch 1 1:16384:16384"), call("touch 1")])
            self.assertEqual(self.stopped(), [taps.GAME, taps.PACKAGE])
            self.assertEqual(self.panels, {0: {}})

    def test_changed_panel_invalidates_result(self):
        for key, value in (("id", 110), ("rotation", 90), ("width", 1280), ("height", 720)):
            self.probe.wait.side_effect = lambda *_: self.panels[2].update({key: value})
            with self.assertRaisesRegex(ValueError, "panel changed"):
                taps.trial(self.session, self.args, 15)
            self.assertEqual(self.panels, {0: {}})


if __name__ == "__main__":
    unittest.main()
