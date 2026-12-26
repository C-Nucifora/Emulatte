"""Replay representative Android 17 dumps and ImageReader traces without a device."""

from pathlib import Path
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest import mock

with mock.patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from VdmRedaction import mirror

# Sample records in the format of NotificationRecord.dump on android-17.0.0_r2.
DUMP = """Current Notification Manager state:
  Notification List:
    NotificationRecord(0x11809aff: pkg=org.example.other user=UserHandle{0} id=37 tag=null importance=2 key=...)
      mSensitiveContent=true
    NotificationRecord(0xa91f529c: pkg=org.local.emulatte.sensitive user=UserHandle{0} id=37 tag=null importance=2 key=...)
      uid=10178 userId=0
      mSensitiveContent=false
      mHidden==false
  mArchive=Archive (1 notification)
  Enqueued Notification List:
    NotificationRecord(0x01809aff: pkg=org.local.emulatte.sensitive user=UserHandle{0} id=37 tag=null importance=2 key=...)
      mSensitiveContent=true
"""

TRACE = """start_ns,created_ns,width,height
1000000000,1009000000,720,1280
index,image_ns,acquired_ns,left,centre,right
0,8000001,1012000000,00ff00,ffff00,00ff00
1,24666667,1028500000,00ff00,mixed,00ff00
2,41333333,1045250000,00ff00,000000,00ff00
3,58000000,1061000000,00ff00,000000,00ff00
"""


class Mirror(unittest.TestCase):
    def test_only_our_active_notification(self):
        self.assertEqual(mirror.notification(DUMP), "false")
        self.assertEqual(mirror.notification(DUMP.replace("Content=false", "Content=true")), "true")
        self.assertEqual(mirror.notification(DUMP.replace("Content=false", "Flag=false")), "unknown")
        for field in ("user=UserHandle{0}", "id=37", "tag=null", "emulatte.sensitive"):
            self.assertEqual(mirror.notification(DUMP.replace(field, field + "1")), "absent")
        self.assertEqual(mirror.notification(DUMP[DUMP.index("  mArchive"):]), "absent")

    def test_role_restored_even_after_exception(self):
        for original in ("org.example.sms", ""):
            holder = original

            def shell(cmd, role, operation, option, user, name, *packages):
                nonlocal holder
                self.assertEqual((cmd, role, option, user, name),
                                 ("cmd", "role", "--user", "0", "android.app.role.SMS"))
                if operation == "add-role-holder":
                    holder, = packages
                elif operation == "remove-role-holder":
                    self.assertEqual(packages, (mirror.SENSITIVE,))
                    holder = ""
                else:
                    self.assertEqual(operation, "get-role-holders")
                return holder + "\n"

            with self.assertRaises(TimeoutError):
                with mirror.sms_role(shell):
                    self.assertEqual(holder, mirror.SENSITIVE)
                    raise TimeoutError()
            self.assertEqual(holder, original)

    def test_delay_uses_acquisition_clock_and_counts_all_frames(self):
        passed, report = mirror.analyse("otp", mirror.read_frames(TRACE))
        self.assertFalse(passed)
        self.assertIn("frames=4 before_black=2 acquired_ms=45.250 later_bad=0", report)

    def test_visible_again_after_black_fails(self):
        frames = mirror.read_frames(TRACE)
        passed, report = mirror.analyse("password", [frames[2], frames[0], frames[3]])
        self.assertFalse(passed)
        self.assertIn("before_black=0", report)
        self.assertIn("later_bad=1", report)

    def test_correct_centre_needs_both_background_strips(self):
        frame = mirror.read_frames(TRACE)[2]
        self.assertTrue(mirror.analyse("window", [frame])[0])
        for left, right in (("000000", "000000"), ("mixed", "00ff00"), ("00ff00", "000000")):
            passed, report = mirror.analyse("window", [(1, 2, left, "000000", right)])
            self.assertFalse(passed)
            self.assertIn("before_black=never", report)
        self.assertFalse(mirror.analyse("child", [frame])[0])
        self.assertTrue(mirror.analyse("child", [(1, 2, "00ffff", "000000", "00ffff")])[0])
        self.assertFalse(mirror.analyse("control", [frame])[0])
        self.assertTrue(mirror.analyse("control", [(1, 2, "00ff00", "0000ff", "00ff00")])[0])

    def test_incomplete_or_invalid_samples(self):
        for bad in ("", TRACE.split("0,8000001")[0], TRACE.replace("720", "721"),
                    TRACE.replace("1,246", "2,246"), TRACE.replace("102850", "100850")):
            with self.assertRaises(ValueError):
                mirror.read_frames(bad)

    def test_live_password_needs_dots_and_background(self):
        green = bytes.fromhex("00ff00")
        yellow = bytes.fromhex("ffff00")
        image = bytearray((green * 4 + yellow * 8 + green * 4) * 32)
        self.assertEqual(mirror.live_regions(image, 16, 32, "otp"), "00ff00/ffff00/00ff00")
        i = (16 * 16 + 8) * 3
        image[i:i + 3] = bytes(3)
        self.assertEqual(mirror.live_regions(image, 16, 32, "password"), "00ff00/ffff00+field/00ff00")
        self.assertEqual(mirror.live_regions(image, 16, 32, "window"), "00ff00/mixed/00ff00")

    def test_failed_helper_cannot_reuse_previous_trace(self):
        with tempfile.TemporaryDirectory() as tmp:
            lab = mirror.Lab(SimpleNamespace(output=Path(tmp), adb="guest", duration=2000, timeout=10))
            lab.launch = mock.Mock()
            lab.fetch = mock.Mock()
            lab.shell = mock.Mock(return_value="INSTRUMENTATION_RESULT: error=NoSuchMethodException\n"
                                               "INSTRUMENTATION_CODE: 0\n")
            engine = mock.Mock()
            engine.event.side_effect = TimeoutError()
            with mock.patch.object(mirror, "live", return_value="00ff00/ff0000/00ff00"):
                with self.assertRaisesRegex(ValueError, "NoSuchMethodException"):
                    lab.measure(engine, 7, "window")
            lab.shell.assert_called_once_with("am", "instrument", "-w", "-r", "--user", "0",
                                              "-e", "display", "7", "-e", "duration", "2000",
                                              mirror.HELPER + "/.Capture")
            lab.fetch.assert_not_called()

    def test_disconnect_unplugs_only_the_new_display(self):
        engine = mock.Mock(port=1, timeout=10)
        guest = mock.Mock()
        display = {"displays": [{"id": 12, "port": 1}]}
        guest.call.side_effect = [{"displays": []}, display, display]
        with self.assertRaises(ConnectionError):
            with mirror.engine_display(engine, guest) as source:
                self.assertEqual(source, 12)
                raise ConnectionError()
        self.assertEqual(engine.send.call_args_list,
                         [mock.call("display 1 720 1280 60"), mock.call("display 1 off")])
        engine.reset_mock()
        with self.assertRaisesRegex(ValueError, "in use"):
            with mirror.engine_display(engine, guest):
                self.fail()
        engine.send.assert_not_called()

    def test_tagged_code_with_immediate_block(self):
        with tempfile.TemporaryDirectory() as tmp:
            lab = mirror.Lab(SimpleNamespace(output=Path(tmp), adb="guest", duration=2000, timeout=10))
            lab.launch = mock.Mock()
            ready = threading.Event()

            def shell(*args):
                if args[:2] == ("am", "instrument"):
                    self.assertTrue(ready.wait(timeout=10))
                    return "INSTRUMENTATION_RESULT: mirror=complete\nINSTRUMENTATION_CODE: -1\n"
                self.assertEqual(args, ("dumpsys", "notification", "--package", mirror.SENSITIVE))
                return DUMP.replace("Content=false", "Content=true")

            def event(deadline):
                ready.set()
                return deadline, ["frame", "1", "12"]

            engine = mock.Mock()
            engine.event.side_effect = event
            engine.layout = SimpleNamespace(width=720, height=1280)
            lab.shell = shell
            trace = TRACE.replace("ffff00", "000000").replace("mixed", "000000")
            lab.fetch = mock.Mock(side_effect=[trace.encode(), b"first", b"last", b"black"])
            picture = "00ff00/ffff00/00ff00"
            with mock.patch.object(mirror, "live", return_value=picture), \
                    mock.patch.object(mirror, "live_regions", return_value=picture):
                self.assertTrue(lab.measure(engine, 7, "otp"))
            self.assertEqual([args[0][1] for args in lab.fetch.call_args_list],
                             ["frames.csv", "first.png", "last.png", "black.png"])
