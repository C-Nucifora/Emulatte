"""Run the scripted Gate 2 mode against a simulated guest and a simulated adb."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from vdm_guest import Guest, SETTINGS

DRIVER = Path(__file__).resolve().parents[2] / "Android/GuestService/vdm/gate2.py"
with mock.patch.object(sys, "path", [str(DRIVER.parent), *sys.path]):
    import gate2

NEEDS_ADB = {"routing.displays", "routing.devices", "blocked.event", "replay.open.43",
             "replay.open.43.stream", "replay.43", "top.43", "frame.43", "pixels.43",
             "replay.source", "disconnect.displays", "disconnect.devices", "lock.session",
             "lock.streams", "lock.displays", "unlock.session", "policy.node", "policy.denials"}

REPORTS = {"report.txt", "messages.jsonl"}
ADB_REPORTS = {"getprop.txt", "dumpsys-display.txt", "dumpsys-input.txt",
               "dumpsys-virtualdevice.txt", "dumpsys-window-displays.txt", "dumpsys-package.txt",
               "associations.txt", "am-start.txt", "dumpsys-display-after.txt",
               "dumpsys-input-after.txt", "dumpsys-power.txt", "dumpsys-display-locked.txt",
               "logcat.txt", "logcat-vdm.txt"}


class PixelTest(unittest.TestCase):
    def frame(self, rgba):
        pixels = bytes.fromhex(rgba)
        return gate2.Frame(dict(width=len(pixels) // 4, height=1, sequence=1, resource=0), pixels)

    def test_alpha_variants_count_as_one_colour(self):
        frame = self.frame("12345600 12345680 123456ff")
        self.assertEqual(gate2.colours(frame.pixels), 1)
        self.assertEqual(gate2.describe(frame), "3x1 sequence 1, 1 colours")

    def test_identical_and_alpha_only_redraws_are_unchanged(self):
        before = self.frame("123456ff abcdef00")
        self.assertEqual(gate2.changed(before, before), 0)
        self.assertEqual(gate2.changed(before, self.frame("12345600 abcdef80")), 0)

    def test_each_rgb_channel_counts_even_with_zero_alpha(self):
        before = self.frame("00000000 " * 5)
        after = self.frame("01000000 00010000 00000100 010101ff 000000ff")
        self.assertEqual(gate2.colours(after.pixels), 5)
        self.assertEqual(gate2.changed(before, after), 4)

    def test_cannot_compare_missing_gpu_or_mismatched_frames(self):
        cpu = self.frame("123456ff")
        gpu = gate2.Frame(dict(width=1, height=1, sequence=1, resource=7), None)
        for other in (None, gpu, self.frame("123456ff " * 2)):
            self.assertIsNone(gate2.changed(cpu, other))
            self.assertIsNone(gate2.changed(other, cpu))
        row = self.frame("123456ff " * 2)
        column = gate2.Frame(dict(width=1, height=2, sequence=2, resource=0), row.pixels)
        self.assertIsNone(gate2.changed(row, column))


class ScriptTest(unittest.TestCase):
    def gate(self, *options, adb=True, **faults):
        """Run the driver. Returns its exit status, check rows and evidence folder."""
        runtime = tempfile.TemporaryDirectory()
        self.addCleanup(runtime.cleanup)
        guest = Guest(runtime.name, **faults)
        self.addCleanup(guest.close)
        self.guest, self.folder = guest, Path(runtime.name) / "evidence"
        command = ["sh", DRIVER.with_suffix(".sh"), "--image", runtime.name, *options]
        if "--probe" not in options:
            command += ["--script", self.folder, "--timeout", "3", "--settle", "0.2"]
            command += ["--adb", guest.adb] if adb else ["--no-adb"]
        done = subprocess.run(command, capture_output=True, text=True, timeout=180,
                              env=dict(os.environ, FAKE_ADB=str(Path(runtime.name) / "adb.sock")))
        if "--script" in command:
            allowed = REPORTS | ADB_REPORTS if adb else REPORTS
            files = {path.name for path in self.folder.iterdir()}
            self.assertLessEqual(files, allowed)
            self.assertGreaterEqual(files, REPORTS)
            for name in files:
                self.assertNotIn(".png", (self.folder / name).read_text(), name)
        rows = {}
        for line in done.stdout.splitlines():
            status, _, rest = line.partition(" ")
            if status in ("PASS", "FAIL", "SKIP"):
                name, _, evidence = rest.partition(": ")
                self.assertNotIn(name, rows, "one line per check")
                rows[name] = (status, evidence)
        return done, rows

    def named(self, rows, status):
        return {name for name, (found, _) in rows.items() if found == status}

    def test_every_scripted_row_passes(self):
        done, rows = self.gate()
        self.assertEqual(self.named(rows, "FAIL") | self.named(rows, "SKIP"), set(), done.stdout)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertGreaterEqual(set(rows), NEEDS_ADB | {
            "apps", "session", "open.17", "open.17.stream", "open.42", "open.42.stream",
            "open.displays", "launch.17", "top.17", "frame.17", "pixels.17", "launch.42",
            "top.42", "frame.42", "pixels.42", "touch.17", "touch.42", "keys.42",
            "keys.isolated", "ime.local", "ime.hide", "back.key", "back.empty", "close.42",
            "close.42.stream", "resize.17", "resize.17.stream", "resize.17.frame",
            "resize.17.touch", "disconnect.streams", "session.again", "session.association",
            "gpu.open.17", "gpu.open.17.stream", "gpu.launch.17", "gpu.frame.17",
            "unlock.association"})
        self.assertEqual(self.guest.drags, [(17, SETTINGS), (42, SETTINGS)])
        for window in (17, 42):
            self.assertEqual(rows[f"scroll.close.{window}.stream"][0], "PASS")
            self.assertIn("486000 of 486000 pixels changed", rows[f"touch.{window}"][1])
        self.assertIn("display 101", rows["open.displays"][1])
        self.assertIn("display 102", rows["open.displays"][1])
        self.assertIn("association 12 then 12", rows["session.association"][1])
        self.assertRegex(rows["gpu.frame.17"][1], "resource 700[12]")
        # An empty first frame is valid. The synthetic apps draw all 256 x 256 colour pairs.
        self.assertRegex(rows["frame.17"][1], r"540x900 sequence [1-9]\d*")
        for name in ("pixels.17", "pixels.42", "touch.17", "touch.42", "keys.42", "ime.local",
                     "ime.hide", "back.key", "pixels.43"):
            self.assertRegex(rows[name][1], r"540x900 sequence [1-9]\d*, 65536 colours", name)
        self.assertRegex(rows["resize.17.frame"][1], r"720x1000 sequence [1-9]\d*, 65536 colours")
        report = (self.folder / "report.txt").read_text()
        self.assertEqual(report.count("PASS "), len(rows))
        self.assertIn("0 failed, 0 skipped", report)
        messages = (self.folder / "messages.jsonl").read_text()
        self.assertIn('"event": "blocked"', messages)
        frames = [entry["message"] for entry in map(json.loads, messages.splitlines())
                  if entry["kind"] == "frame" and entry["message"]["event"] == "FRAME"]
        self.assertTrue(frames)
        for header in frames:
            self.assertEqual(set(header), {"v", "ok", "event", "window", "generation", "sequence",
                                           "width", "height", "format", "resource", "bytes"})
        self.assertIn("EmulatteVDM", (self.folder / "logcat-vdm.txt").read_text())
        self.assertIn("CREATE_VIRTUAL_DEVICE: granted=true",
                      (self.folder / "dumpsys-package.txt").read_text())
        self.assertIn("mSelfManaged=true", (self.folder / "associations.txt").read_text())
        for name in ("dumpsys-virtualdevice.txt", "dumpsys-window-displays.txt",
                     "dumpsys-display.txt", "dumpsys-input.txt", "getprop.txt"):
            self.assertTrue((self.folder / name).exists(), name)
        shell = [c[1] for c in self.guest.commands if c[0] == "shell"]
        self.assertIn("am start --display 101 -a android.intent.action.VIEW "
                      "-d https://example.org/ -p org.cromite.cromite", shell)
        self.assertIn("date '+%m-%d %H:%M:%S.000'", shell)
        self.assertIn(["logcat", "-b", "all", "-d", "-t", "12-24 10:00:00.000"],
                      self.guest.commands)

    def test_rows_that_need_adb_are_skipped_without_it(self):
        done, rows = self.gate(adb=False)
        self.assertEqual(self.named(rows, "FAIL"), set(), done.stdout)
        self.assertEqual(self.named(rows, "SKIP"), NEEDS_ADB)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(rows["disconnect.streams"][0], "PASS")
        self.assertEqual(rows["gpu.frame.17"][0], "PASS")

    def test_motionless_settings_fails_both_drags(self):
        done, rows = self.gate(no_scroll=True)
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertEqual(self.named(rows, "FAIL"), {"touch.17", "touch.42"})
        self.assertIn("0 of 486000 pixels changed", rows["touch.17"][1])
        self.assertEqual(rows["gpu.frame.17"][0], "PASS")

    def test_alpha_only_redraws_do_not_prove_typing_or_scrolling(self):
        def picture(guest, version, width, height):
            # Draw two colours on launch. Input changes only the alpha bytes.
            if version == 0:
                return bytes(width * height * 4)
            return bytes((1, 2, 3, version, 4, 5, 6, version)) * (width * height // 2)

        with mock.patch.object(Guest, "picture", picture):
            done, rows = self.gate(adb=False)
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertEqual(self.named(rows, "FAIL"), {"keys.42", "touch.17", "touch.42"})
        self.assertEqual(rows["keys.isolated"][0], "PASS")
        for name in ("keys.42", "touch.17", "touch.42"):
            self.assertIn("0 of 486000 pixels changed", rows[name][1])

    def test_missing_settings_skips_only_drags(self):
        done, rows = self.gate(no_settings=True)
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertEqual(self.named(rows, "SKIP"), {"touch.17", "touch.42"})
        self.assertEqual(self.guest.drags, [])

    def test_faults_fail_their_own_rows_only(self):
        done, rows = self.gate(blank=True, stuck=True, no_lock=True, denial=True, gpu_fail=True)
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertEqual(self.named(rows, "FAIL"), {
            "pixels.17", "pixels.42", "pixels.43", "touch.17", "touch.42", "keys.42",
            "back.key", "back.empty", "resize.17.frame", "gpu.frame.17", "lock.session",
            "policy.denials"}, done.stdout)
        self.assertEqual(self.named(rows, "SKIP"), {"lock.streams", "lock.displays"})
        self.assertIn("1 colours", rows["pixels.17"][1])
        self.assertIn("no empty event after 8 presses", rows["back.empty"][1])
        self.assertIn('"code": -4', rows["gpu.frame.17"][1])
        self.assertIn("stayed open after KEYCODE_SLEEP, mWakefulness=Asleep",
                      rows["lock.session"][1])
        self.assertIn("1 denials for player_guest_app", rows["policy.denials"][1])
        # Rows that do not depend on the picture still pass.
        for name in ("top.17", "top.42", "routing.devices", "close.42", "close.42.stream",
                     "blocked.event", "top.43", "resize.17", "session.association",
                     "lock.cleanup", "unlock.session"):
            self.assertEqual(rows[name][0], "PASS", name)

    def test_image_route_asks_once_without_shell_setup(self):
        done, rows = self.gate(adb=False, first_use=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("consent on display 0", rows["session"][1])
        self.assertEqual(done.stdout.count("Confirm streaming to Emulatte Mac"), 1)
        self.assertEqual(rows["session.association"][0], "PASS")
        self.assertEqual(self.guest.commands, [])

    def test_old_service_and_refused_device_are_explained(self):
        done, rows = self.gate(old=True)
        self.assertEqual(done.returncode, 1)
        self.assertEqual(self.named(rows, "FAIL"), {"session"})
        self.assertIn("process from before the update", rows["session"][1])
        # Nothing that needs a session can pass. The policy rows only need adb.
        self.assertEqual(self.named(rows, "PASS"), {"apps", "policy.node", "policy.denials"})
        done, rows = self.gate(denied=True)
        self.assertEqual(done.returncode, 1)
        self.assertIn("Requires CREATE_VIRTUAL_DEVICE permission", rows["session"][1])

    def test_probe_tells_a_new_service_from_an_old_or_locked_one(self):
        done, _ = self.gate("--probe")
        self.assertEqual((done.returncode, "has the virtual window streams" in done.stdout),
                         (0, True), done.stdout + done.stderr)
        done, _ = self.gate("--probe", old=True)
        self.assertEqual((done.returncode, "lacks the virtual window streams" in done.stdout),
                         (3, True), done.stdout + done.stderr)
        done, _ = self.gate("--probe")
        self.guest.asleep = True
        done = subprocess.run([sys.executable, "-B", DRIVER, self.guest.folder, "--probe"],
                              capture_output=True, text=True, timeout=30)
        self.assertEqual((done.returncode, "Android is locked" in done.stdout), (4, True))
        with tempfile.TemporaryDirectory() as empty:
            done = subprocess.run([sys.executable, "-B", DRIVER, empty, "--probe"],
                                  capture_output=True, text=True, timeout=30)
        self.assertEqual((done.returncode, "no answer" in done.stdout), (2, True))


if __name__ == "__main__":
    unittest.main()
