"""Check launcher messages and frame streams without a window server."""

import fcntl
import io
import json
from pathlib import Path
import runpy
import socketserver
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from UISmoke.run import display_ready, full_screen_ready, matches_window, observations


class WindowHealthTests(unittest.TestCase):
    def test_waits_and_errors_block_display_readiness(self):
        for message in (
            "Waiting for the first frame…",
            "Waiting for Android…\nClick again when the window is ready.",
            "Opening Lime…\nCheck Android System for prompts.",
            "Unlock Android System to open Lime.\nChoose Window > Show Android System to return to it.",
            "Android is paused",
            "Android hasn’t opened a display for Lime yet.\n"
            "If this stays, close the window and open the app again.",
            "This window lost its connection to Android.",
            "Emulatte is trying again.",
        ):
            with self.subTest(message=message):
                self.assertFalse(display_ready(["Lime", message]))

    def test_a_picture_can_have_a_keyboard_hint_or_no_text(self):
        self.assertTrue(display_ready([]))
        self.assertTrue(display_ready(["Lime", "Click inside this window to type"]))

    def test_resizing_or_leaving_full_screen_needs_the_same_single_window(self):
        original = dict(title="Plum", bundle="org.example.plum", window=372, count=1)

        def visible(row):
            return matches_window(row, "Plum", "org.example.plum", original)

        self.assertTrue(visible(dict(original, frame=[1024, 768])))
        for changed in (dict(count=0), dict(count=2), dict(window=390, frame=[1024, 44]),
                        dict(window=393), dict(title="Lime"), dict(bundle="org.example.lime")):
            with self.subTest(changed=changed):
                self.assertFalse(visible(dict(original, **changed)))

    def test_full_screen_title_bar_cannot_replace_the_app_window(self):
        window = dict(pid=19300, title="Plum", window=372)
        replies = {("window-ids", 19300): "[390, 372]",
                   ("full-screen-state", 19300): "on",
                   ("window-texts", 19300, "Plum"): '["Plum"]'}

        def tool(*args):
            return replies[args]

        self.assertTrue(full_screen_ready(tool, window))
        for command, reply in (
            (("window-ids", 19300), "[390]"),
            (("full-screen-state", 19300), "off"),
            (("window-texts", 19300, "Plum"), '["Waiting for Android…"]'),
        ):
            with self.subTest(command=command), patch.dict(replies, {command: reply}):
                self.assertFalse(full_screen_ready(tool, window))


class WindowTransitionTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.trace = root / "engine.jsonl"
        script = Path(__file__).resolve().parents[1] / "UISmoke" / "avo-vmm"
        with patch.object(sys, "path", sys.path.copy()), \
                patch.object(socketserver.ThreadingUnixStreamServer, "daemon_threads", True):
            fixture = runpy.run_path(str(script))
        self.engine = fixture["WindowSimulator"](root)
        self.unavailable = fixture["sim"].Unavailable
        self.engine.trace = self.trace.open("w")
        self.addCleanup(self.engine.trace.close)
        self.addCleanup(self.engine.__exit__, None, None, None)
        self.engine.dropped = True

    def events(self):
        return [json.loads(line) for line in self.trace.read_text().splitlines()]

    def subscribe(self, port):
        stream = io.BytesIO()
        self.assertTrue(self.engine.subscribe(stream, f"subscribe {port}"))
        return stream

    def mode(self, port, size):
        command = f"display {port} {size}"
        self.engine.received(command, port)
        try:
            self.engine.command(command)
        except self.unavailable as error:
            self.skipTest(str(error))

    def test_a_held_pause_leaves_other_connections_running_until_release(self):
        held = threading.Event()

        def pause():
            with self.engine.lock:
                self.engine.command("pause")

        gate = Path(f"{self.trace}.hold-pause")
        with patch.object(self.engine, "log", side_effect=lambda **event: held.set()):
            with gate.open("x") as driver:
                fcntl.flock(driver, fcntl.LOCK_EX)
                worker = threading.Thread(target=pause)
                worker.start()
                self.addCleanup(worker.join)
                self.assertTrue(held.wait(5))
                self.assertTrue(self.engine.lock.acquire(timeout=5))
                try:
                    self.assertIsNone(self.engine.paused)
                    self.assertIn("stats", self.engine.command("features"))
                finally:
                    self.engine.lock.release()
            worker.join()
        self.assertIsNotNone(self.engine.paused)
        self.engine.command("resume")
        self.assertIsNone(self.engine.paused)

    def test_a_dropped_subscription_never_counts_as_an_open_or_a_release(self):
        self.engine.dropped = False
        stream = io.BytesIO()
        self.assertFalse(self.engine.subscribe(stream, "subscribe 1"))
        self.engine.unsubscribe(stream)
        self.assertFalse(observations.subscription(self.events(), 1))
        self.assertFalse(observations.subscription(self.events(), 1, active=False))

    def test_a_late_close_cannot_retire_the_replacement_stream(self):
        old = self.subscribe(1)
        cursor = len(self.events())
        new = self.subscribe(1)
        self.engine.unsubscribe(old)
        self.assertTrue(observations.subscription(self.events(), 1, cursor))
        self.assertFalse(observations.subscription(self.events(), 1, cursor, active=False))
        self.engine.unsubscribe(new)
        self.assertFalse(observations.subscription(self.events(), 1, cursor))
        self.assertTrue(observations.subscription(self.events(), 1, cursor, active=False))

    def test_a_refused_reopen_leaves_the_same_display_for_a_manual_retry(self):
        self.subscribe(2)
        self.mode(2, "520 710 60")
        screen = self.engine.screens[2]
        request = dict(self.engine.apps[1], display=screen.display)
        gate = Path(f"{self.trace}.refuse-launch")
        gate.touch()
        self.assertFalse(self.engine.request("launch", request)["ok"])
        refused, = (e["refusedLaunch"] for e in self.events() if "refusedLaunch" in e)
        self.assertEqual(refused, {key: request[key] for key in ("package", "activity", "display")})
        self.assertFalse(any("launched" in event for event in self.events()))
        self.assertIs(self.engine.screens[2], screen)
        gate.unlink()
        self.engine.request("launch", request)
        launched, = (event for event in self.events() if "launched" in event)
        self.assertEqual((launched["launched"], launched["port"], launched["id"]),
                         ("Plum", 2, screen.display))

    def test_reopening_needs_one_live_display_for_each_app(self):
        lime = dict(launched="Lime", port=2, id=41)
        plum = dict(launched="Plum", port=1, id=35)
        self.subscribe(1)
        self.assertIsNone(observations.reopened_windows([plum, lime, *self.events()]))
        self.subscribe(2)
        trace = [plum, lime, *self.events()]
        self.assertEqual(observations.reopened_windows(trace), dict(Lime=lime, Plum=plum))
        for wrong in (dict(plum, port=2), dict(plum, id=41), lime):
            with self.subTest(wrong=wrong), self.assertRaises(RuntimeError):
                observations.reopened_windows([lime, wrong, *self.events()])

    def test_full_screen_waits_for_the_current_display_and_lime_to_leave(self):
        lime = self.subscribe(1)
        self.subscribe(2)
        self.mode(1, "360 640 60")
        self.mode(2, "520 710 60")
        for port, app in enumerate(self.engine.apps, 1):
            self.engine.request("launch", dict(app, display=self.engine.screens[port].display))
        launches = observations.reopened_windows(self.events())
        cursor = len(self.events())

        def changed(entering, *late):
            displays = self.engine.request("displays", {})["displays"]
            return observations.space_transition([*self.events(), *late], cursor, launches,
                                                 displays, entering=entering)

        self.engine.unsubscribe(lime)
        self.engine.request("test.hold", dict(port=2, firstFrame=True))
        self.mode(2, "1440 900 60")
        self.assertFalse(changed(True))  # Still showing the original display.
        self.engine.request("test.resize", {})
        self.assertFalse(changed(True))  # The replacement ring has no frame.
        self.assertFalse(changed(True, dict(port=2, firstFrame=launches["Plum"]["id"])))
        self.assertFalse(changed(True, dict(port=1, firstFrame=self.engine.screens[2].display)))
        self.engine.request("test.present", dict(port=2))
        self.assertTrue(changed(True))
        # Android's display list can still show the preceding mode on this poll.
        self.assertFalse(changed(True, dict(command="display 2 off")))
        self.assertFalse(changed(True, dict(command="display 2 1440 900 60")))
        self.assertTrue(changed(True, dict(command="display 12 520 710 60")))
        lime = self.subscribe(1)
        self.assertFalse(changed(True))
        self.engine.unsubscribe(lime)
        self.mode(2, "520 710 60")
        self.assertFalse(changed(True))  # A late command superseded full screen.
        self.mode(2, "520 710 120")
        self.assertFalse(changed(True))
        self.mode(2, "1440 900 60")
        self.assertTrue(changed(True))

        cursor = len(self.events())
        self.mode(2, "520 710 60")
        self.assertFalse(changed(False))
        self.subscribe(1)
        self.assertTrue(changed(False))
        self.mode(2, "1440 900 60")
        self.assertFalse(changed(False))
        self.mode(2, "off")
        self.assertFalse(changed(False))
