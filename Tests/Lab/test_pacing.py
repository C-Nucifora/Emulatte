"""Replay pacing through the lab sockets with synthetic Android and engine counters."""

from argparse import Namespace
from contextlib import ExitStack, redirect_stdout
import io
import itertools
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

import pacing
from sim import Simulator


class Pacing(unittest.TestCase):
    def setUp(self):
        stack = self.stack = ExitStack()
        self.addCleanup(stack.close)
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.args = Namespace(runtime=root, adb="fixture", timeout=10, dry_run=False)
        self.sim = stack.enter_context(Simulator(root, primary=True))
        self.sim.command("display 1 320 480 60")  # Someone else's panel.
        self.original = self.sim.command
        self.commands = []
        self.frames = 0
        self.fps = None
        self.output = io.StringIO()
        stack.enter_context(patch.object(self.sim, "command", self.command))
        stack.enter_context(patch("lab.adb", self.adb))
        stack.enter_context(patch("pacing.adb", self.adb))
        stack.enter_context(patch("pacing.subprocess.Popen", self.logcat))
        stack.enter_context(patch("pacing.time.monotonic_ns", side_effect=itertools.count(0, 10**9)))

    def command(self, line):
        if line.startswith("display 2 ") and line != "display 2 off" and 2 in self.sim.screens:
            # This guest keeps the display ID through a mode change.
            self.sim.screens[2].hz = int(line.split()[-1])
            return
        if line == "stats":
            self.frames += self.fps or self.sim.screens[2].hz
            return f"display1.published=1 display2.published={self.frames} display2.read={self.frames}"
        return self.original(line)

    def adb(self, args, *cmd):
        self.commands.append(cmd)
        if cmd[1] == "getprop":
            return {"ro.debuggable": "1", "ro.build.type": "userdebug", "ro.build.fingerprint": "lab"}[cmd[2]]
        if cmd[2] == "get-current-user":
            return "0"
        if cmd[2] == "start":
            self.session = cmd[cmd.index("session") + 1]
            self.game = cmd[cmd.index("-n") + 1].startswith(pacing.GAME + "/")
            return "Status: ok"
        if cmd[2:4] == ("game", "set"):
            if cmd[-1] == pacing.PACKAGE:
                raise ValueError(f"Package {pacing.PACKAGE} is not of game type, ...")
            self.fps = int(cmd[-2])
            return f"fps-override: {self.fps}`"
        if cmd[2:4] == ("game", "reset"):
            self.fps = None
        return ""

    def logcat(self, command, stdout):
        self.assertEqual(tuple(command[3:]), pacing.LOG)
        screen = self.sim.screens[2]
        control = self.sim.screens[3]
        r, w = os.pipe()
        with os.fdopen(w, "w") as pipe:
            print("oldsession 1", file=pipe)
            for tick in range(7):
                # The replay and the following live report can both predate the new mode.
                hz = 120 if tick < 2 else screen.hz
                count = (self.fps or 120) * tick
                print(self.session, tick, tick * 10**9, count, count, screen.display,
                      str(self.game).lower(), hz, self.fps or hz, control.hz, file=pipe)
        reader = MagicMock(stdout=os.fdopen(r, "rb"))
        reader.__enter__.return_value = reader
        reader.terminate.side_effect = reader.stdout.close
        return reader

    def test_all_routes(self):
        with redirect_stdout(self.output):
            pacing.run(self.args)
        rows = list(map(json.loads, self.output.getvalue().splitlines()))
        steps = [r for r in rows if r.get("event") == "step"]
        self.assertEqual([r["target"] for r in steps], list(pacing.STEPS) * 4)
        self.assertEqual([r["engine_frames"] for r in steps[:4]], [480, 120, 240, 480])
        self.assertEqual([r["override"] for r in steps[-4:]], [None, "refused", "refused", None])
        self.assertEqual([r["verdict"] for r in rows if r.get("event") == "verdict"],
                         ["drops frames after rendering", "caps rendering",
                          "drops frames after rendering", "no effect"])
        self.assertEqual(rows[-1]["event"], "complete")
        self.assertEqual(list(self.sim.screens), [1])
        self.assert_cleaned()

    def assert_cleaned(self):
        self.assertIsNone(self.fps)
        self.assertEqual(self.commands[-3:], [
            ("shell", "cmd", "game", "reset", pacing.GAME),
            ("shell", "pm", "uninstall", pacing.GAME),
            ("shell", "pm", "uninstall", pacing.PACKAGE),
        ])

    def test_lost_reply_resets_game_and_removes_own_panels(self):
        def lost(args, *cmd):
            result = self.adb(args, *cmd)
            if self.fps:
                raise ValueError("adb lost")
            return result

        with patch("pacing.adb", lost), redirect_stdout(self.output):
            with self.assertRaisesRegex(ValueError, "adb lost"):
                pacing.run(self.args)
        self.assertEqual(list(self.sim.screens), [1])
        self.assert_cleaned()

    def test_interrupted_creation_cancels_a_pending_display(self):
        send = pacing.Lab.send
        for port, failure in ((2, KeyboardInterrupt), (3, TimeoutError)):
            def interrupted(lab, line):
                result = send(lab, line)
                if line == f"display {port} 320 480 120":
                    raise failure
                return result

            with self.subTest(port=port), patch.object(pacing.Lab, "send", interrupted), \
                    redirect_stdout(self.output), self.assertRaises(failure):
                pacing.run(self.args)
            self.assertEqual(list(self.sim.screens), [1])
            self.assert_cleaned()

    def test_missing_display_event_cancels_engine_request(self):
        self.args.timeout = 0.5
        with patch.object(self.sim, "display_event"), redirect_stdout(self.output):
            with self.assertRaisesRegex(TimeoutError, "Waiting for Android on port 2$"):
                pacing.run(self.args)
        self.assertEqual(list(self.sim.screens), [1])
        self.assert_cleaned()

    def test_replaced_panel_is_left_alone(self):
        with redirect_stdout(self.output), self.assertRaisesRegex(ValueError, "Display ID"):
            with ExitStack() as panels:
                lab = pacing.Lab(panels, self.args)
                pacing.create_panel(panels, lab, self.args, 2)
                lab.send("display 2 off")
                lab.send("display 2 640 960 120")
        self.assertEqual(self.sim.screens[2].width, 640)

    def test_failed_reset_still_uninstalls_both_packages(self):
        def failed(args, *cmd):
            result = self.adb(args, *cmd)
            if cmd[2:4] == ("game", "reset"):
                raise ValueError("reset failed")
            return result

        with patch("pacing.adb", failed), redirect_stdout(self.output):
            with self.assertRaisesRegex(ValueError, "reset failed"):
                pacing.run(self.args)
        self.assertEqual(list(self.sim.screens), [1])
        self.assert_cleaned()

    def test_no_claim_without_headroom_or_recovery(self):
        def step(target, actual):
            return dict(target=target, callbacks_s=actual, posts_s=actual, engine_fps=actual,
                        override=None, panel_hz=target)

        rows = [step(120, 60), step(30, 30), step(60, 60), step(120, 60)]
        self.assertEqual(pacing.verdict(rows)["by_fps"][60], "insufficient headroom")
        rows[-1] = step(120, 40)
        self.assertIsNone(pacing.verdict(rows)["verdict"])

    def test_stuck_panel_and_stalled_engine_cannot_confirm_a_cap(self):
        rows = [dict(target=target, panel_hz=120, callbacks_s=120, posts_s=120,
                     engine_fps=120, override=None) for target in pacing.STEPS]
        self.assertEqual(pacing.verdict(rows)["verdict"], "panel didn't change")
        for row in rows[1:3]:
            row.update(panel_hz=row["target"], callbacks_s=row["target"],
                       posts_s=row["target"], engine_fps=1)
        self.assertIsNone(pacing.verdict(rows)["verdict"])
        for row in rows[1:3]:
            row.update(panel_hz=120, override="accepted", engine_fps=row["target"])
        self.assertEqual(pacing.verdict(rows)["verdict"], "caps rendering")

    def test_wrong_category_and_inactive_control_abort_the_run(self):
        for wrong_category in (True, False):
            def invalid(*args, **kwargs):
                if wrong_category:
                    self.game = False
                else:
                    self.sim.screens[3].hz = 60
                return self.logcat(*args, **kwargs)

            with patch("pacing.subprocess.Popen", invalid), redirect_stdout(self.output):
                message = "wrong category" if wrong_category else "active panels"
                with self.assertRaisesRegex(ValueError, message):
                    pacing.run(self.args)
            self.assertEqual(list(self.sim.screens), [1])

    def test_dry_run_never_opens_sockets(self):
        self.args.dry_run = True
        with patch("pacing.Lab", side_effect=AssertionError), redirect_stdout(self.output):
            pacing.run(self.args)
        self.assertEqual(self.output.getvalue().count("logcat -b main"), 16)
        self.assertEqual(self.output.getvalue().count("pm uninstall"), 2)
        self.assertEqual(self.commands, [])
