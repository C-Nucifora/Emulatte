"""Offline compatibility runs with real sockets and shared frame rings."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import queue
import re
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

import run
from frames import Layout, Ring
from launch import activity_state, displayed_ms, foreground, has_content, oriented_size
from launch_frames import LaunchFrames
from sim import Screen, Simulator


class ObservationTests(unittest.TestCase):
    def test_displayed_uses_first_matching_package_and_duration(self):
        output = ("Displayed org.example.extra/.Main: +7ms\n"
                  "Displayed org.example/.Main for user 10: +9ms\n"
                  "Displayed org.example/.Main: +482ms\n"
                  "Displayed org.example/.Other: +2s")
        self.assertEqual(displayed_ms(output, "org.example"), 482)
        self.assertIsNone(displayed_ms(output, "org.missing"))
        self.assertEqual(displayed_ms("Displayed p.q/.A: +1m3s4ms", "p.q"), 63004)

    def test_crash_lines_keep_relaunches_and_ignore_details_from_other_packages(self):
        first = "[0,42,org.example.game,0,Error]"
        worker = "[0,43,org.example.game:sync,0,Error]"
        again = "[0,91,org.example.game,0,Error]"
        other = ("[0,44,org.example.game.extra,0,Error,details\n"
                 "[0,45,org.example.game,0,Error],Main.java,7,0]")

        def logcat(args, *command):
            # logcat filters whole events before brief repeats the prefix on each line.
            pattern = command[command.index("-e") + 1] if "-e" in command else ""
            return "\n".join(f"I/am_crash( 13): {line}" for event in (first, other, worker, again)
                             if re.search(pattern, event) for line in event.splitlines())

        with patch.object(run, "adb", logcat):
            lines = run.crash_lines(None, "1234567890.123456789", "org.example.game")
            extra = run.crash_lines(None, "1234567890.123456789", "org.example.game.extra")
        self.assertEqual(lines, [f"I/am_crash( 13): {event}" for event in (first, worker, again)])
        self.assertEqual(extra, ["I/am_crash( 13): " + other.splitlines()[0]])

    def test_manifest_sizes_for_the_other_runners(self):
        self.assertEqual(oriented_size((720, 1280), "org.supertuxkart.stk"), (1280, 720))
        self.assertEqual(oriented_size((1280, 720), "ch.logixisland.anuto"), (720, 1280))
        self.assertEqual(oriented_size((1280, 720), "org.example"), (1280, 720))

    def test_foreground_uses_only_the_requested_display(self):
        local = "Display #3 (activities from top to bottom):\n"
        summary = ("  Resumed activities in task display areas (from top to bottom):\n"
                   "    Resumed: ActivityRecord{a u0 example.other/.Main}\n")
        dump = local + "    topResumedActivity=ActivityRecord{b u0 example.app/.Main}\n" + summary
        self.assertTrue(foreground(dump, 3, "example.app"))
        self.assertFalse(foreground(dump, 3, "example.other"))
        self.assertFalse(foreground(local + "    mResumedActivity: null", 3, "example.app"))
        with self.assertRaisesRegex(ValueError, "resumed"):
            foreground(local + "    Partial dump\n", 3, "example.app")

    def test_permission_dialog_needs_same_display_and_caller_or_task(self):
        dialog = "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
        local = (f"Display #7\n  topResumedActivity=ActivityRecord{{a u0 {dialog} t31}}\n"
                 f"  * Hist #1: ActivityRecord{{a u0 {dialog} t31}}\n")
        other = "Display #0\n  * Hist #0: ActivityRecord{b u0 org.example/.Main t31}\n"
        self.assertEqual(activity_state(local + other, 7, "org.example"), "other")
        caller = "    launchedFromPackage=org.example launchedFromUid=1234\n"
        self.assertEqual(activity_state(local + caller, 7, "org.example"), "permission_prompt")
        spaced = local.replace("Hist #", "Hist  #")
        self.assertEqual(activity_state(spaced + caller, 7, "org.example"), "permission_prompt")
        self.assertEqual(activity_state(spaced + caller.replace("org.example", "org.other") +
                                        "  * Hist  #0: ActivityRecord{b u0 org.example/.Main t31}\n",
                                        7, "org.example"), "other")
        task = "  * Hist #0: ActivityRecord{b u0 org.example/.Main t31}\n"
        self.assertEqual(activity_state(local + task, 7, "org.example"), "permission_prompt")
        self.assertEqual(activity_state(local + task.replace("t31", "t32"), 7, "org.example"), "other")
        self.assertEqual(activity_state(local + caller + task, 7, "org.example.more"), "other")
        self.assertEqual(activity_state(local.replace("GrantPermissionsActivity", "Settings")
                                       + task, 7, "org.example"), "other")

    def test_android_can_request_notification_permission_for_an_older_app(self):
        dialog = "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
        prompt = (f"Display #4\n    topResumedActivity=ActivityRecord{{17 u0 {dialog} t11}}\n"
                  f"    * Hist  #1: ActivityRecord{{17 u0 {dialog} t11}}\n"
                  "      launchedFromUid=1000 launchedFromPackage=android userId=0\n"
                  "      Intent { act=android.content.pm.action.REQUEST_PERMISSIONS_FOR_OTHER "
                  "pkg=com.android.permissioncontroller (has extras) }\n")
        app = "    * Hist  #0: ActivityRecord{18 u0 org.example/.Game t11}\n"
        self.assertEqual(activity_state(prompt + app, 4, "org.example"), "permission_prompt")
        for dump in (prompt, prompt + "Display #0\n" + app, prompt + app.replace("t11", "t110"),
                     prompt + app.replace("org.example", "net.org.example"),
                     prompt.replace("Hist  #1: ActivityRecord{17", "Hist  #1: ActivityRecord{16") + app,
                     prompt.replace("launchedFromPackage=android ", "") + app,
                     prompt.replace("_FOR_OTHER", "") + app,
                     prompt.replace("_FOR_OTHER", "_FOR_OTHER.extra") + app,
                     prompt.replace(dialog, "net." + dialog) + app,
                     prompt.replace("=android user", "=org.other user") + app,
                     prompt.replace("Uid=1000 ", "Uid=10001 ") + app,
                     prompt + app.replace("org.example", "org.other") + app):
            with self.subTest(dump=dump):
                self.assertEqual(activity_state(dump, 4, "org.example"), "other")

    def test_an_old_permission_request_in_the_same_task_is_not_the_resumed_one(self):
        dialog = "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
        history = (f"Display #4\n    topResumedActivity=ActivityRecord{{17 u0 {dialog} t11}}\n"
                   f"    * Hist  #2: ActivityRecord{{16 u0 {dialog} t11}}\n"
                   "      launchedFromPackage=org.example\n"
                   f"    * Hist  #1: ActivityRecord{{17 u0 {dialog} t11}}\n"
                   "      launchedFromPackage=org.other\n")
        self.assertEqual(activity_state(history, 4, "org.example"), "other")
        self.assertEqual(activity_state(history, 4, "org.other"), "permission_prompt")

    def observe(self, events, ring, seconds=run.OBSERVE, *, before=None):
        class Display:
            layout = getattr(ring, "layout", None)

            def event(self, deadline):
                if not events:
                    raise TimeoutError
                when, sequence = events.pop(0)
                if sequence in ("frames", "frames-off"):
                    return when, [sequence, "1"]
                return when, ["frame", "1", str(sequence)]

        display = Display()
        display.ring = ring
        row = {"first_change_ms": None, "observe_s": seconds}
        with patch.object(run.time, "monotonic", return_value=1):
            run.observe(display, 1, before, row)
        return row

    def test_isolated_pixels_cannot_supply_interior_contrast(self):
        layout = Layout(1, 96, 80, 384, 0, "/test")
        for paper, ink in ((0, 255), (255, 0), (128, 152)):
            with self.subTest(paper=paper, ink=ink):
                rgb = bytearray([paper]) * (96 * 80 * 3)
                # The last and first pixels of consecutive cropped rows are far apart.
                for x, y in ((86, 8), (9, 9), (48, 40), (60, 40), (48, 52)):
                    start = (y * 96 + x) * 3
                    rgb[start:start + 3] = bytes([ink]) * 3
                self.assertFalse(has_content(layout, rgb))

    def test_thin_letter_at_the_crop_boundary_needs_24_levels_in_one_channel(self):
        layout = Layout(1, 96, 80, 384, 0, "/test")
        for channel in range(3):
            with self.subTest(channel=channel):
                rgb = bytearray(96 * 80 * 3)
                for x, y in ((8, 8), (8, 9), (9, 7), (10, 7), (87, 8), (87, 9), (9, 72), (10, 72)):
                    rgb[(y * 96 + x) * 3 + channel] = 255
                self.assertFalse(has_content(layout, rgb))
                for ink in (23, 24):
                    for x, y in ((9, 8), (10, 9), (11, 10), (9, 10), (11, 8)):
                        rgb[(y * 96 + x) * 3 + channel] = ink
                    self.assertEqual(has_content(layout, rgb), ink == 24)

    def test_contrast_requires_neighbouring_pixels_at_both_ends(self):
        layout = Layout(1, 8, 1, 32, 0, "/test")
        rgb = bytearray(8 * 3)
        for level in (123, 124):
            # The darkest pair reaches 100 and the brightest pair starts at level.
            rgb[1::3] = bytes((112, 99, 100, 112, level, 132, 112, 255))
            self.assertEqual(has_content(layout, rgb), level == 124)

    def test_tiny_pictures_still_need_two_pairs(self):
        for width in range(1, 5):
            layout = Layout(1, width, 1, width * 4, 0, "/test")
            rgb = (bytes(6) + b"\xff" * 6)[:width * 3]
            self.assertEqual(has_content(layout, rgb), width == 4)

    def test_only_the_last_readable_picture_before_launch_is_the_baseline(self):
        initial = bytes(6) + b"\xff" * 6
        latest = b"\xff" * 6 + bytes(6)

        class Picture:
            layout = Layout(1, 4, 1, 16, 0, "/test")

            def snapshot(self, sequence, *, exact):
                return {1: bytes(12), 2: latest, 3: None, 4: latest, 5: initial}[sequence]

        queued = [(0.6, 1), (0.8, 2), (0.9, 3)]
        none = self.observe(queued.copy(), Picture(), before=initial)
        self.assertIsNone(none["frames"])
        self.assertIsNone(none["first_rgb_change_ms"])
        same = self.observe(queued + [(1.04, 4)], Picture(), before=initial)
        self.assertEqual(same["frames"], "transition")
        self.assertIsNone(same["first_rgb_change_ms"])
        self.assertIsNone(same["frame_draw_ms"])
        back = self.observe(queued + [(1, 5)], Picture(), before=initial)
        self.assertEqual(back["frames"], "stable")
        self.assertEqual(back["first_rgb_change_ms"], 0)
        self.assertEqual(back["frame_draw_ms"], 0)

    def test_retired_layout_cannot_supply_the_prelaunch_picture(self):
        class Picture:
            layout = Layout(1, 4, 1, 16, 0, "/test")

            def snapshot(self, sequence, *, exact):
                return bytes(6) + b"\xff" * 6

        for retirement in ([(0.9, "frames")], [(0.8, "frames-off"), (0.9, "frames")]):
            with self.subTest(retirement=retirement):
                row = self.observe([(0.7, 1)] + retirement + [(1.04, 1)], Picture(),
                                   before=Picture().snapshot(1, exact=True))
                self.assertEqual(row["frame_draw_ms"], 40)

    def test_slow_start_can_go_blank_between_splash_and_content(self):
        class Picture:
            layout = Layout(1, 4, 1, 16, 0, "/test")

            def snapshot(self, sequence, **kwargs):
                return bytes(12) if sequence == 2 else bytes(6) + b"\xff" * 6

        # Launch at 1 s. The splash lasts a second, then the app takes 42 s to draw.
        events = [(1.25, 1), (2.25, 2), (44.25, 3)]
        short = self.observe(events.copy(), Picture())
        long = self.observe(events.copy(), Picture(), 60)
        self.assertEqual(short["frames"], "blank")
        self.assertIsNone(short["visible_since_ms"])
        self.assertEqual(long["frames"], "stable")
        self.assertEqual(long["visible_since_ms"], 43250)
        for row in (short, long):
            self.assertEqual(row["frame_draw_ms"], 250)

    def open_ring(self, generation):
        try:
            screen = Screen(1, generation, 64, 64, 60)
        except run.Unavailable as error:
            self.skipTest(str(error))
        self.addCleanup(screen.close)
        ring = Ring(Layout.parse(screen.layout.split()))
        self.addCleanup(ring.close)
        return screen, ring

    def test_launch_ignores_late_notifications_for_already_published_frames(self):
        screen, ring = self.open_ring(1)
        screen.paint()
        screen.pattern = True
        screen.paint()
        before = run.baseline(SimpleNamespace(events=queue.Queue(), ring=ring))

        # The ring already shows frame 2. Its notification crosses the request.
        for prefix in ([], [(0.90, "frames")], [(0.85, "frames-off"), (0.90, "frames")]):
            with self.subTest(prefix=prefix):
                late = self.observe(prefix + [(0.99, 1), (1.02, 2)], ring, before=before)
                self.assertIsNone(late["first_rgb_change_ms"])
                self.assertIsNone(late["frame_draw_ms"])
                self.assertIsNone(late["visible_since_ms"])

        screen.paint()
        same = self.observe([(0.90, "frames"), (1.02, 3)], ring, before=before)
        self.assertIsNone(same["first_rgb_change_ms"])
        self.assertIsNone(same["frame_draw_ms"])

        screen.touched = True
        screen.paint()
        fresh = self.observe([(1.02, 3), (1.09, 4)], ring, before=before)
        self.assertEqual(fresh["first_rgb_change_ms"], 90)
        self.assertEqual(fresh["frame_draw_ms"], 90)

        replacement, new_ring = self.open_ring(2)
        replacement.pattern = replacement.touched = True
        replacement.paint()
        restarted = self.observe([(1.01, "frames-off"), (1.02, "frames"), (1.08, 1)],
                                 new_ring, before=before)
        self.assertEqual(restarted["frame_draw_ms"], 80)
        self.assertEqual(restarted["visible_since_ms"], 80)

        # A reboot can reuse both the shared memory name and its generation.
        # The newly opened ring has an independent sequence.
        new_ring.layout = ring.layout
        reused = self.observe([(1.01, "frames-off"), (1.02, "frames"), (1.08, 1)],
                              new_ring, before=before)
        self.assertEqual(reused["frame_draw_ms"], 80)

    def test_exactly_150_ms_counts_at_a_blank_frame_or_the_sample_end(self):
        class Picture:
            layout = Layout(1, 4, 1, 16, 0, "/test")

            def snapshot(self, sequence, *, exact):
                return bytes(12) if sequence == 2 else bytes(6) + b"\xff" * 6

        # Adding 0.15 to 1.852 rounds above 2.002. Adding 1.007 to the
        # launch time of 1 rounds below 2.007.
        short = self.observe([(1.852, 1), (2.001999, 2)], Picture())
        self.assertIsNone(short["frame_draw_ms"])
        blank = self.observe([(1.852, 1), (2.002, 2)], Picture())
        self.assertEqual(blank["frame_draw_ms"], 852)
        self.assertIsNone(blank["visible_since_ms"])
        held = self.observe([(1.857, 1)], Picture(), 1.007)
        self.assertEqual(held["frame_draw_ms"], 857)
        self.assertEqual(held["visible_since_ms"], 857)
        self.assertEqual(held["frames"], "stable")

    def test_delayed_event_cannot_backdate_a_new_picture(self):
        screen, ring = self.open_ring(1)
        screen.paint()
        screen.paint()
        screen.pattern = True
        screen.paint()
        row = self.observe([(1.01, 1), (1.02, 2), (1.09, 3)], ring)
        self.assertEqual(row["first_change_ms"], 90)

    def test_two_solid_colours_are_still_blank_without_a_baseline(self):
        class Solid:
            def snapshot(self, sequence, **kwargs):
                return bytes([sequence] * 12)

        row = self.observe([(1.01, 1), (1.02, 2)], Solid())
        self.assertIsNone(row["first_change_ms"])
        self.assertEqual(row["frames"], "blank")

    def test_replacement_layout_needs_its_own_sustained_picture(self):
        class Picture:
            layout = Layout(1, 4, 1, 16, 0, "/test")

            def snapshot(self, sequence, **kwargs):
                return bytes(6) + b"\xff" * 6

        replaced = [(1.01, 1), (1.08, "frames")]
        empty = self.observe(replaced.copy(), Picture())
        self.assertIsNone(empty["frame_draw_ms"])
        self.assertIsNone(empty["frames"])
        same = self.observe(replaced + [(1.12, 1)], Picture())
        self.assertEqual(same["frame_draw_ms"], 120)
        self.assertEqual(same["visible_since_ms"], 120)
        self.assertEqual(same["frames"], "stable")

        late = self.observe([(1.01, 1), (1.3, "frames"), (1 + run.OBSERVE - 0.05, 1)], Picture())
        self.assertEqual(late["frame_draw_ms"], 10)
        self.assertIsNone(late["visible_since_ms"])
        self.assertEqual(late["frames"], "transition")

    def test_overwritten_slot_breaks_visibility_even_if_the_picture_returns(self):
        class Overwritten:
            layout = Layout(1, 4, 1, 16, 0, "/test")

            def snapshot(self, sequence, **kwargs):
                if sequence == 2:
                    return None
                if sequence == 3:
                    return bytes(12)
                return bytes(6) + b"\xff" * 6

        gap = [(1.01, 1), (1.04, 2)]
        blank = self.observe(gap + [(1.20, 3)], Overwritten())
        self.assertIsNone(blank["frame_draw_ms"])
        self.assertEqual(blank["frames"], "blank")
        back = self.observe(gap + [(1.21, 4)], Overwritten())
        self.assertEqual(back["frame_draw_ms"], 210)
        self.assertEqual(back["visible_since_ms"], 210)
        self.assertEqual(back["frames"], "stable")


class RunnerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.output = self.root / "reports"
        self.sim = Simulator(self.root)
        self.sim.__enter__()
        self.addCleanup(self.sim.__exit__)
        self.apps = []
        for target, value in ((run, {"OBSERVE": 0.25, "FINAL_WINDOW": 0.12,
                                    "observe_frames": LaunchFrames(self.sim).observe}),
                              (run.fetch, {"load_manifest": lambda: {"apps": self.apps}})):
            patches = patch.multiple(target, **value)
            patches.start()
            self.addCleanup(patches.stop)

    def need_ring(self):
        try:
            Screen(1, 1, 64, 64, 60).close()
        except run.Unavailable as error:
            self.skipTest(str(error))

    def add(self, name, behaviour="static", parts=None, obb=None):
        package = "org.example." + name
        self.sim.behaviours[package] = behaviour
        fmt = "apks" if parts else "apk"
        path = self.root / f"{name}.{fmt}"
        if parts:
            with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
                for part, data in parts:
                    archive.writestr(part, data)
        else:
            path.write_bytes(name.encode())
        size, digest = run.fetch.compute_size_and_sha256(path)
        entry = dict(id=name, package_name=package, version="1", format=fmt,
                     size=size, sha256=digest, smoke_test=dict(activity=package + ".Main"))
        if obb is not None:
            obb_name, obb_data = obb
            obb_path = self.root / obb_name
            obb_path.write_bytes(obb_data)
            obb_size, obb_digest = run.fetch.compute_size_and_sha256(obb_path)
            entry["obb"] = dict(name=obb_name, url="https://example.invalid/" + obb_name,
                                size=obb_size, sha256=obb_digest)
        self.apps.append(entry)
        return path

    def invoke(self, *options, expected=0):
        text = io.StringIO()
        with redirect_stdout(text), redirect_stderr(text):
            result = run.main(["--runtime", str(self.root), "--cache-dir", str(self.root),
                               "--output", str(self.output), "--size", "96x80", *options])
        self.assertEqual(result, expected, text.getvalue())
        if expected:
            return text.getvalue()
        report = json.loads((self.output / "results.json").read_text())
        self.assertEqual(report["schema_version"], 1)
        records = {row["id"]: row for row in report["results"]}
        self.assertEqual(len(records), len(report["results"]))
        return records

    def test_parallel_measurements_and_resume(self):
        self.need_ring()
        self.add("still")
        self.add("moving", "changing")
        self.add("empty", "blank")
        with self.sim.lock:
            self.sim.command("display 1 96 80 60")
        rows = self.invoke("--all", "--parallel", "2")
        self.assertEqual(rows["still"]["outcome"], "stable")
        self.assertEqual(rows["moving"]["outcome"], "changing")
        for name in ("still", "moving"):
            self.assertLess(rows[name]["first_rgb_change_ms"], rows[name]["frame_draw_ms"])
            self.assertEqual(rows[name]["first_change_ms"], rows[name]["frame_draw_ms"])
            self.assertEqual(rows[name]["draw_ms"], rows[name]["frame_draw_ms"])
        self.assertEqual(rows["empty"]["outcome"], "blank")
        self.assertIsNone(rows["empty"]["first_change_ms"])
        self.assertEqual({rows["still"]["port"], rows["moving"]["port"]}, {2, 3})
        self.assertEqual(set(self.sim.screens), {1})
        for row in rows.values():
            self.assertTrue(row["install"] and row["launch"] and row["closed"])
            self.assertGreater(row["install_ms"], 0)
            self.assertGreater(row["launch_ms"], 0)
            if row["id"] != "empty":
                self.assertGreaterEqual(row["first_change_ms"], 0)
            self.assertIsNone(row["foreground"])
            self.assertIsNone(row["logcat"])
            self.assertEqual(row["removal"], "left_installed")
            self.assertEqual(row["errors"], [])
            self.assertIsNone(row["png"])
        self.assertCountEqual((p.name for p in self.output.iterdir()), ["results.json", "results.md"])
        md = (self.output / "results.md").read_text()
        self.assertNotIn("[PNG]", md)
        self.assertIn("Total apps | 3", md)
        self.assertIn("left_installed | - | 0", md)
        self.assertLess(md.index("blank | empty"), md.index("changing | moving"))
        self.assertEqual(self.invoke("--all"), rows)
        self.assertEqual(len(self.sim.launches), 3)
        self.sim.behaviours["org.example.empty"] = "static"
        updated = self.invoke("--apps", "empty", "--redo")
        self.assertEqual(len(self.sim.launches), 4)
        self.assertEqual(updated["empty"]["outcome"], "stable")
        self.assertEqual(updated["moving"], rows["moving"])

    def test_observation_length_applies_to_each_new_measurement(self):
        self.need_ring()
        self.add("first")
        self.add("slow", "changing")
        first = self.invoke("--all")
        self.assertEqual(first["first"]["observe_s"], run.OBSERVE)
        with patch.object(run, "observe_frames", wraps=run.observe_frames) as observe:
            after = self.invoke("--apps", "slow", "--redo", "--observe", "60")
        self.assertEqual(observe.call_args.args[4], 60)
        self.assertEqual(observe.call_args.kwargs["final_window"], run.FINAL_WINDOW)
        self.assertEqual(after["first"], first["first"])
        self.assertEqual(after["slow"]["observe_s"], 60)
        self.assertEqual(after["slow"]["frames"], "changing")
        self.assertEqual(self.invoke("--all"), after)
        self.assertIn("changing | slow | 96x80 | 60.0 |", (self.output / "results.md").read_text())

    def test_observation_must_fit_the_final_window_and_the_host_clock(self):
        for seconds in ("-1", "0", "0.1", "nan", "inf", "1e100"):
            with self.subTest(seconds=seconds), self.assertRaises(SystemExit) as exc:
                self.invoke("--all", "--observe", seconds)
            self.assertEqual(exc.exception.code, 2)

    def test_resume_and_redo_leave_historical_frame_files_untouched(self):
        self.need_ring()
        self.add("legacy")
        rows = self.invoke("--all")
        frames = self.output / "frames"
        frames.mkdir(exist_ok=True)
        image = frames / "legacy.png"
        temporary = frames / "legacy.png.tmp"
        image.write_bytes(b"old picture")
        temporary.write_bytes(b"old partial picture")
        rows["legacy"]["png"] = "frames/legacy.png"
        del rows["legacy"]["observe_s"], rows["legacy"]["visible_since_ms"]
        run.save(self.output, rows)

        self.assertEqual(self.invoke("--all"), rows)
        report = self.output / "results.md"
        self.assertIn("[PNG](frames/legacy.png)", report.read_text())
        self.assertIn("stable | legacy | 96x80 | - |", report.read_text())
        updated = self.invoke("--all", "--redo")["legacy"]
        self.assertEqual(updated["outcome"], "stable")
        self.assertIsNone(updated["png"])
        self.assertNotIn("[PNG]", report.read_text())
        self.assertEqual(image.read_bytes(), b"old picture")
        self.assertEqual(temporary.read_bytes(), b"old partial picture")

    def test_manifest_orientation_and_transition_only(self):
        self.need_ring()
        self.add("portrait")
        self.apps[-1]["exercises"] = ["portrait_only"]
        self.apps[-1]["orientation"] = "portrait"
        self.add("game", "transition")
        self.apps[-1]["exercises"] = ["landscape_only"]
        self.apps[-1]["orientation"] = "sensorLandscape"
        rows = self.invoke("--all", "--size", "80x96")
        self.assertEqual(rows["portrait"]["size"], [80, 96])
        self.assertEqual(rows["game"]["size"], [96, 80])
        self.assertIn("display 1 96 80 60", self.sim.commands)
        self.assertEqual(rows["game"]["outcome"], "transition")
        self.assertIsNone(rows["game"]["draw_ms"])
        self.assertIsNone(rows["game"]["first_change_ms"])
        self.assertIsNotNone(rows["game"]["first_rgb_change_ms"])

    def test_orientation_field_mismatch_fails_instead_of_picking_one(self):
        self.need_ring()
        self.add("missingtag")
        self.apps[-1]["exercises"] = []
        self.apps[-1]["orientation"] = "sensorLandscape"
        self.add("extratag")
        self.apps[-1]["exercises"] = ["portrait_only"]
        self.apps[-1]["orientation"] = "unspecified"
        rows = self.invoke("--all", "--size", "80x96")
        for app_id in ("missingtag", "extratag"):
            row = rows[app_id]
            self.assertEqual(row["outcome"], "launch_failed")
            self.assertIn("Orientation mismatch", row["errors"][0])
            self.assertIsNone(row["size"])
        self.assertEqual(self.sim.commands, [])

    def test_split_install_bytes_and_order(self):
        self.need_ring()
        parts = [("config.en.apk", b"language"), ("config.x86_64.apk", b"wrong"),
                 ("base.apk", b"base"), ("config.arm64_v8a.apk", b"arm"),
                 ("config.x86.apk", b"wrong"), ("config.armeabi_v7a.apk", b"wrong"),
                 ("config.hdpi.apk", b"density")]
        self.add("bundle", parts=parts)
        row = self.invoke("--apps", "bundle")["bundle"]
        self.assertEqual(row["outcome"], "stable")
        expected = [("base.apk", b"base"), ("split_config.arm64_v8a.apk", b"arm"),
                    ("split_config.en.apk", b"language"), ("split_config.hdpi.apk", b"density")]
        self.assertEqual(self.sim.installed[row["package"]],
                         [(name, hashlib.sha256(data).hexdigest()) for name, data in expected])

    def test_install_failure_does_not_break_later_records(self):
        self.add("corrupt").write_bytes(b"unexpected")
        self.add("broken", parts=[("config.en.apk", b"no base")])
        rows = self.invoke("--all")
        self.assertEqual(rows["corrupt"]["outcome"], "cache_failed")
        self.assertIsNone(rows["corrupt"]["install"])
        self.assertEqual(rows["broken"]["outcome"], "install_failed")
        self.assertFalse(rows["broken"]["install"])
        self.assertIsNone(rows["broken"]["launch"])
        self.assertEqual(rows["broken"]["removal"], "not_attempted")
        self.assertEqual(self.sim.installed, {})
        self.assertEqual(self.sim.commands, [])

    def test_locked_install_never_reaches_launch(self):
        self.add("locked")
        self.sim.locked = True
        row = self.invoke("--all")["locked"]
        self.assertEqual(row["outcome"], "install_failed")
        self.assertIsNone(row["launch"])
        self.assertEqual(self.sim.installed, {})

    def test_locked_launch_releases_port_and_keeps_record(self):
        self.need_ring()
        self.add("locked")
        launch = run.Guest.launch

        def lock_then_launch(guest, **fields):
            self.sim.locked = True
            return launch(guest, **fields)

        with patch.object(run.Guest, "launch", lock_then_launch):
            row = self.invoke("--all")["locked"]
        self.assertTrue(row["install"])
        self.assertEqual(row["outcome"], "launch_failed")
        self.assertFalse(row["launch"])
        self.assertGreater(row["launch_ms"], 0)
        self.assertIn("Unlock", row["errors"][0])
        self.assertTrue(row["closed"])
        self.assertEqual(self.sim.screens, {})
        self.assertEqual(row["removal"], "left_installed")

    def test_no_launch_time_when_connection_fails_before_send(self):
        self.need_ring()
        self.add("offline")
        with patch.object(run.Guest, "launch", side_effect=ConnectionError("offline")):
            row = self.invoke("--all")["offline"]
        self.assertFalse(row["launch"])
        self.assertIsNone(row["launch_ms"])
        self.assertTrue(row["closed"])

    def test_disconnect_and_timeout_without_messages_keep_the_cause(self):
        self.need_ring()
        self.add("offline")
        self.add("late")
        with patch.object(run.Guest, "launch", side_effect=[ConnectionResetError(), TimeoutError()]):
            rows = self.invoke("--all")
        self.assertEqual(rows["offline"]["errors"], ["ConnectionResetError"])
        self.assertEqual(rows["late"]["errors"], ["TimeoutError"])
        for row in rows.values():
            self.assertEqual(row["outcome"], "launch_failed")
            self.assertTrue(row["closed"])

    def test_lost_attach_reply_releases_only_the_new_port(self):
        self.need_ring()
        self.add("timeout")
        with self.sim.lock:
            self.sim.command("display 1 96 80 60")
        send = run.Engine.send

        def lost_reply(engine, line):
            send(engine, line)
            if not line.endswith(" off"):
                engine.control.close()
                raise TimeoutError("lost reply")

        with patch.object(run.Engine, "send", lost_reply):
            row = self.invoke("--all")["timeout"]
        self.assertEqual(row["outcome"], "launch_failed")
        self.assertTrue(row["closed"])
        self.assertEqual(set(self.sim.screens), {1})

    def test_resume_after_interrupted_install(self):
        self.need_ring()
        self.add("first")
        self.add("second")
        original = run.install

        def interrupt(guest, app, path):
            if app["id"] == "second":
                raise KeyboardInterrupt
            original(guest, app, path)

        with patch.object(run, "install", interrupt), self.assertRaises(KeyboardInterrupt):
            self.invoke("--all")
        saved = json.loads((self.output / "results.json").read_text())
        self.assertEqual([row["id"] for row in saved["results"]], ["first"])
        self.assertEqual(set(self.invoke("--all")), {"first", "second"})
        self.assertEqual(len(self.sim.launches), 2)

    def test_interrupt_with_crash_log_leaves_observation_pending(self):
        self.need_ring()
        self.add("first")
        saved = self.invoke("--all")
        self.add("interrupted")
        crash = "I/am_crash( 13): [0,46,org.example.interrupted,0,Error]"

        def device(command, **kwargs):
            args = command[3:]
            output = "1234567890.123456789" if args[:2] == ["shell", "date"] else "Success"
            if args[:3] == ["logcat", "-b", "events"]:
                output = crash
            return subprocess.CompletedProcess(command, 0, output, "")

        with patch.object(subprocess, "run", side_effect=device), \
                patch.object(run, "observe", side_effect=KeyboardInterrupt), \
                self.assertRaises(KeyboardInterrupt):
            self.invoke("--all", "--adb", "test")
        self.assertEqual(self.sim.screens, {})
        self.assertEqual(self.invoke("--apps", "first"), saved)
        self.assertEqual(self.invoke("--all")["interrupted"]["outcome"], "stable")
        self.assertEqual(len(self.sim.launches), 3)

    def test_interrupt_closes_parallel_installs_before_joining(self):
        self.add("first")
        self.add("second")
        waiting = queue.Queue()
        closed = queue.Queue()

        def blocked(guest, app, path):
            # Hold the guest at the last byte of the transfer.
            with guest.request("install", package=app["package_name"],
                               parts=[dict(name="base.apk", size=1)]) as (_, stream):
                waiting.put(app["id"])
                if stream.read(1) == b"":
                    closed.put(app["id"])
                    raise ConnectionError("cancelled")

        def interrupt(*args, **kwargs):
            waiting.get()
            waiting.get()
            raise KeyboardInterrupt

        with patch.object(run, "install", blocked), patch.object(run, "wait", interrupt), \
                self.assertRaises(KeyboardInterrupt):
            self.invoke("--all", "--parallel", "2")
        self.assertEqual({closed.get_nowait(), closed.get_nowait()}, {"first", "second"})
        self.assertEqual(self.sim.installed, {})

    def test_interrupted_redo_does_not_skip_unfinished_apps(self):
        self.need_ring()
        self.add("first")
        self.add("second")
        self.add("keep")
        original = self.invoke("--all")
        install = run.install

        def interrupt(guest, app, path):
            if app["id"] == "second":
                raise KeyboardInterrupt
            install(guest, app, path)

        with patch.object(run, "install", interrupt), self.assertRaises(KeyboardInterrupt):
            self.invoke("--apps", "first,second", "--redo")
        rows = self.invoke("--all")
        self.assertEqual(len(self.sim.launches), 5)
        self.assertEqual(rows["keep"], original["keep"])

    def test_resume_checks_the_pinned_build(self):
        self.need_ring()
        path = self.add("changed")
        self.invoke("--all")
        path.write_bytes(b"replacement")
        app = self.apps[0]
        app["size"], app["sha256"] = run.fetch.compute_size_and_sha256(path)
        self.assertIn("--redo", self.invoke("--all", expected=1))
        self.assertEqual(self.invoke("--all", "--redo")["changed"]["sha256"], app["sha256"])

    def test_missing_frame_is_distinct_from_blank(self):
        self.need_ring()
        self.add("missing")
        with patch("frames.Ring.snapshot", return_value=None):
            row = self.invoke("--all")["missing"]
        self.assertEqual(row["outcome"], "no_frame")
        self.assertIsNone(row["png"])
        self.assertIsNone(row["frames"])
        self.assertTrue(row["closed"])

    def test_one_changed_channel_of_one_pixel_is_not_a_healthy_foreground_app(self):
        self.need_ring()
        self.add("noise")
        self.sim.faults.add("idle")  # No publication before launch.
        noise = bytearray(96 * 80 * 3)
        noise[(40 * 96 + 48) * 3] = 24
        with patch.object(Ring, "snapshot", return_value=noise), \
                patch("launch.adb", return_value=""), patch.object(run, "adb", return_value="Success"), \
                patch.object(run, "activity_state", return_value="app"):
            row = self.invoke("--all", "--adb", "test")["noise"]
        self.assertTrue(row["foreground"])
        self.assertEqual(row["outcome"], "transition")
        self.assertEqual(row["frames"], "transition")
        self.assertIsNotNone(row["first_rgb_change_ms"])
        self.assertIsNone(row["frame_draw_ms"])
        self.assertIsNone(row["visible_since_ms"])

    def test_picture_queued_before_launch_is_not_a_new_draw(self):
        self.need_ring()
        self.add("stale")
        launch = run.RunGuest.launch

        def paint_before_request(guest, **fields):
            with self.sim.lock:
                screen = self.sim.screens[1]
                screen.pattern = True
                self.sim.paint(screen)
            return launch(guest, **fields)

        with patch.object(run.RunGuest, "launch", paint_before_request):
            row = self.invoke("--all")["stale"]
        self.assertEqual(row["outcome"], "transition")
        self.assertIsNotNone(row["first_rgb_change_ms"])
        self.assertIsNone(row["frame_draw_ms"])
        self.assertIsNone(row["visible_since_ms"])

    def test_unplug_during_observation_cannot_pass_on_a_stale_frame(self):
        self.need_ring()
        self.add("lost")

        def unplug_after_content(layout, rgb):
            if not has_content(layout, rgb):
                return False
            with self.sim.lock:
                self.sim.command("display 1 off")
            return True

        with patch("launch.has_content", unplug_after_content):
            row = self.invoke("--all")["lost"]
        self.assertEqual(row["outcome"], "observation_failed")
        self.assertIn("frames-off", row["errors"][0])
        self.assertEqual(row["frames"], "transition")
        self.assertIsNone(row["frame_draw_ms"])
        self.assertIsNone(row["png"])
        self.assertFalse((self.output / "frames").exists())

    def test_unplug_after_layout_replacement_keeps_the_disconnect_error(self):
        self.need_ring()
        self.add("lost")

        def replace_then_unplug(layout, rgb):
            if not has_content(layout, rgb):
                return False
            with self.sim.lock:
                self.sim.command("display 1 80 96 60")
                self.sim.command("display 1 off")
            return True

        with patch("launch.has_content", replace_then_unplug):
            row = self.invoke("--all")["lost"]
        self.assertEqual(row["outcome"], "observation_failed")
        self.assertIn("frames-off", row["errors"][0])
        self.assertIsNone(row["frames"])
        self.assertIsNone(row["frame_draw_ms"])

    def test_adb_foreground_exit_logs_and_removal(self):
        self.need_ring()
        self.add("live")
        self.add("gone", "exit")
        self.add("moving", "changing")
        self.add("unknown")
        anr = "I/am_anr  ( 13): [ 0, 45, org.example.moving:worker, 0, Timeout]"
        crash = "I/am_crash( 13): [0,46,org.example.unknown,0,Error]"
        commands = []

        def device(command, **kwargs):
            self.assertEqual(command[:3], ["adb", "-s", "test"])
            args = command[3:]
            commands.append(args)
            output = ""
            if args[:2] == ["shell", "date"]:
                output = "1234567890.123456789"
            elif args == ["shell", "dumpsys", "activity", "activities"]:
                with self.sim.lock:
                    for screen in self.sim.screens.values():
                        if screen.package == "org.example.unknown":
                            continue
                        output += f"Display #{screen.display} (activities from top to bottom):\n"
                        if screen.package:
                            output += f"    Resumed: ActivityRecord{{a u0 {screen.package}/.Main}}\n"
                        else:
                            output += "    topResumedActivity=null\n"
                output += "Display #0\n    topResumedActivity=ActivityRecord{a u0 org.example.gone/.Main}"
            elif args[:3] == ["logcat", "-b", "system"]:
                self.assertIn("1234567890.123456789", args)
                self.assertEqual(args[3:5], ["-b", "main"])
                output = ("I/ActivityTaskManager: Displayed org.example.live.other/.Main: +19ms\n"
                          "I/ActivityTaskManager: Displayed org.example.live/.Main for user 0: +1s82ms")
            elif args[:3] == ["logcat", "-b", "events"]:
                self.assertEqual(args[3:6], ["-d", "-T", "1234567890.123456789"])
                output = ("I/am_crash( 13): [0,42,org.example.gone,0,Error]\n"
                          "I/am_anr( 13): [0,43,org.example.gone:worker,0,Timeout]\n"
                          "I/am_crash( 13): [0,44,org.example.gone.more,0,[0,42,org.example.live,0]]\n"
                          "I/am_crash( 13): details [0,42,org.example.live,0,Error]\n"
                          "I/am_proc_died( 13): [0,42,org.example.live,0,2]\n"
                          f"{anr}\n{crash}")
            elif args[0] == "uninstall":
                output = "Success"
            return subprocess.CompletedProcess(command, 0, output, "")

        with patch.object(subprocess, "run", side_effect=device):
            rows = self.invoke("--all", "--adb", "test", "--parallel", "2")
        self.assertTrue(rows["live"]["foreground"])
        self.assertEqual(rows["live"]["outcome"], "healthy_stable")
        self.assertEqual(rows["live"]["displayed_ms"], 1082)
        self.assertEqual(rows["live"]["draw_ms"], 1082)
        self.assertIsNotNone(rows["live"]["frame_draw_ms"])
        self.assertIsNone(rows["gone"]["displayed_ms"])
        self.assertEqual(rows["live"]["logcat"], [])
        self.assertFalse(rows["gone"]["foreground"])
        self.assertEqual(rows["gone"]["outcome"], "not_foreground")
        self.assertEqual(len(rows["gone"]["logcat"]), 2)
        self.assertTrue(rows["moving"]["foreground"])
        self.assertEqual(rows["moving"]["frames"], "changing")
        self.assertEqual(rows["moving"]["logcat"], [anr])
        self.assertEqual(rows["moving"]["outcome"], "crash_or_anr")
        self.assertIsNone(rows["unknown"]["foreground"])
        self.assertEqual(rows["unknown"]["frames"], "stable")
        self.assertEqual(rows["unknown"]["logcat"], [crash])
        self.assertEqual(rows["unknown"]["outcome"], "crash_or_anr")
        report = (self.output / "results.md").read_text()
        self.assertIn("crash_or_anr | 2", report)
        self.assertIn("Removal | Crashes or ANRs | Errors", report)
        self.assertRegex(report, r"not_foreground \| gone .+ removed \| 2 \| 0")
        self.assertRegex(report, r"healthy_stable \| live .+ removed \| 0 \| 0")
        self.assertNotIn(anr, report)
        self.assertNotIn(crash, report)
        for row in rows.values():
            self.assertIn(["shell", "am", "force-stop", row["package"]], commands)
            self.assertIn(["uninstall", row["package"]], commands)
            self.assertEqual(row["removal"], "removed")
            if row["id"] == "unknown":
                self.assertIn("foreground:", row["errors"][0])
            else:
                self.assertEqual(row["errors"], [])

    def test_permission_prompt_is_reported_without_answering(self):
        self.need_ring()
        self.add("waiting")
        commands = []

        def device(command, **kwargs):
            args = command[3:]
            commands.append(args)
            output = ""
            if args == ["shell", "dumpsys", "activity", "activities"]:
                display = next(iter(self.sim.screens.values())).display
                output = (f"Display #{display}\n  Resumed: ActivityRecord{{a u0 "
                          "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t37}\n"
                          "  * Hist #0: ActivityRecord{b u0 org.example.waiting/.Main t37}\n")
            elif args[0] == "uninstall":
                output = "Success"
            return subprocess.CompletedProcess(command, 0, output, "")

        with patch.object(subprocess, "run", side_effect=device):
            row = self.invoke("--all", "--adb", "test")["waiting"]
        self.assertTrue(row["foreground"])
        self.assertTrue(row["permission_prompt"])
        self.assertEqual(row["outcome"], "permission_prompt")
        self.assertIn("permission_prompt", (self.output / "results.md").read_text())
        self.assertFalse(any("input" in args or "grant" in args for args in commands))
        self.assertFalse(any(cmd.startswith(("touch ", "key ")) for cmd in self.sim.commands))

    def test_missing_adb_does_not_claim_removal_or_foreground(self):
        self.need_ring()
        self.add("still")
        with patch.object(subprocess, "run", side_effect=FileNotFoundError("adb")):
            row = self.invoke("--all", "--adb", "test")["still"]
        self.assertIsNone(row["foreground"])
        self.assertIsNone(row["logcat"])
        self.assertTrue(row["closed"])
        self.assertEqual(row["removal"], "failed")
        self.assertTrue(row["errors"])

    def test_no_free_port_fails_before_install(self):
        self.add("waiting")
        with patch.object(run, "displays", return_value={p: p for p in range(16)}):
            self.assertIn("found 0", self.invoke("--all", expected=1))
        self.assertEqual(self.sim.installed, {})

    def test_installs_companion_obb_after_apk(self):
        self.need_ring()
        obb_name = "main.9.org.example.withobb.obb"
        obb_data = b"OBB-data-" * 1024
        self.add("withobb", obb=(obb_name, obb_data))
        row = self.invoke("--apps", "withobb")["withobb"]
        self.assertEqual(row["outcome"], "stable")
        self.assertTrue(row["install"])
        expected = ["install", "obb.import", "launch"]
        self.assertEqual([op for op in self.sim.operations if op in expected], expected)
        self.assertEqual(self.sim.obb.get("org.example.withobb"), {obb_name: obb_data})

    def test_missing_or_corrupt_obb_fails_in_cache_stage(self):
        obb_name = "main.9.org.example.missingobb.obb"
        self.add("missingobb", obb=(obb_name, b"expected-obb"))
        (self.root / obb_name).unlink()

        bad_name = "main.9.org.example.corruptobb.obb"
        self.add("corruptobb", obb=(bad_name, b"expected-obb"))
        (self.root / bad_name).write_bytes(b"tampered-obb")

        rows = self.invoke("--all")
        for app_id in ("missingobb", "corruptobb"):
            self.assertEqual(rows[app_id]["outcome"], "cache_failed")
            self.assertIsNone(rows[app_id]["install"])
        self.assertEqual(self.sim.installed, {})
        self.assertEqual(self.sim.obb, {})

    def test_obb_insufficient_free_space_fails_install_and_cleans_up_apk(self):
        obb_name = "main.9.org.example.tightobb.obb"
        obb_data = b"Z" * 2048
        self.add("tightobb", obb=(obb_name, obb_data))

        orig_call = run.RunGuest.call

        def low_space(guest, op, **fields):
            reply = orig_call(guest, op, **fields)
            if op == "obb.list":
                reply["free"] = 512
            return reply

        commands = []

        def device(command, **kwargs):
            args = command[3:]
            commands.append(args)
            output = "1234567890.123456789" if args[:2] == ["shell", "date"] else "Success"
            return subprocess.CompletedProcess(command, 0, output, "")

        with patch.object(run.RunGuest, "call", low_space), patch.object(subprocess, "run", side_effect=device):
            row = self.invoke("--apps", "tightobb", "--adb", "test")["tightobb"]
        self.assertEqual(row["outcome"], "install_failed")
        self.assertFalse(row["install"])
        self.assertIn("Not enough space", row["errors"][0])
        self.assertEqual(row["removal"], "removed")
        self.assertIn(["uninstall", "org.example.tightobb"], commands)
        self.assertEqual(self.sim.obb.get("org.example.tightobb"), {})
