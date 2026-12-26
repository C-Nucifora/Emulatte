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

    def test_sms_observer_distinguishes_no_role_from_no_default(self):
        lab = mirror.Lab(SimpleNamespace(adb="guest"))
        reply = ("INSTRUMENTATION_RESULT: mirror=complete\n"
                 "INSTRUMENTATION_RESULT: roleAvailable=true\n"
                 "INSTRUMENTATION_RESULT: sms=none\nINSTRUMENTATION_CODE: -1\n")
        lab.measure = mock.Mock(return_value=True)
        lab.shell = mock.Mock(return_value=reply.replace("true", "false"))
        with self.assertRaisesRegex(mirror.NotTestable, "SMS role is unavailable"):
            lab.otp(None, 7)
        self.assertEqual(lab.shell.call_count, 1)

        lab.shell.side_effect = [reply, "", "", "", "", ""]
        with self.assertRaisesRegex(mirror.NotTestable, "left the SMS role empty"):
            lab.otp(None, 7)

        # cmd role reports the fixture but a separate UID cannot resolve it.
        lab.shell.side_effect = [reply, "", "", mirror.SENSITIVE, reply, mirror.SENSITIVE, "", ""]
        with self.assertRaisesRegex(mirror.NotTestable, "Telephony returned none"):
            lab.otp(None, 7)
        lab.measure.assert_not_called()
        self.assertIn(mock.call("cmd", "role", "remove-role-holder", "--user", "0",
                                mirror.SMS, mirror.SENSITIVE), lab.shell.call_args_list)

        lab.shell.side_effect = [reply, "", "", mirror.SENSITIVE,
                                 reply.replace("sms=none", "sms=" + mirror.SENSITIVE),
                                 mirror.SENSITIVE, "", ""]
        self.assertTrue(lab.otp(None, 7))
        lab.measure.assert_called_once_with(None, 7, "otp")
        lab.shell.side_effect = [reply.replace("sms=none", "other=none")]
        with self.assertRaisesRegex(ValueError, "Missing Telephony"):
            lab.sms_default()

    def test_shade_needs_both_the_live_transition_and_public_frames(self):
        trace = """start_ns,created_ns,width,height
1000000000,1009000000,1080,2400
index,image_ns,acquired_ns,label
0,8000001,1012000000,public
1,24666667,1028500000,public
"""
        fields = dict(before="private", during="public", after="private")
        frames = mirror.read_frames(trace, shade=True)
        self.assertTrue(mirror.analyse_shade(fields, frames)[0])
        for key in fields:
            self.assertFalse(mirror.analyse_shade({**fields, key: "missing"}, frames)[0])
        for label in ("private", "unknown", "both"):
            bad = mirror.read_frames(trace.replace("public", label, 1), shade=True)
            passed, report = mirror.analyse_shade(fields, bad)
            self.assertFalse(passed)
            self.assertIn("before_public=1 acquired_ms=28.500", report)
            self.assertIn("later_bad=1", mirror.analyse_shade(fields, bad[::-1])[1])
            self.assertIn("before_public=never", mirror.analyse_shade(fields, bad[:1])[1])
        with self.assertRaises(ValueError):
            mirror.read_frames(trace.replace("public", "garbage"), shade=True)
        with self.assertRaises(ValueError):
            mirror.read_frames(trace)

    def test_unavailable_otp_still_runs_shade_and_preserves_failures(self):
        for passed in (True, False):
            with tempfile.TemporaryDirectory() as tmp:
                lab = mirror.Lab(SimpleNamespace(output=Path(tmp) / "out", adb="guest", runtime=None,
                                                port=1, timeout=10, shade=True))
                lab.shell = mock.Mock(side_effect=["1", "0"] + [""] * 18)
                lab.measure = mock.Mock(return_value=passed)
                lab.otp = mock.Mock(side_effect=mirror.NotTestable("no default SMS app"))
                lab.shade = mock.Mock(return_value=True)
                with mock.patch.object(mirror, "Guest"), mock.patch.object(mirror, "Engine"), \
                        mock.patch.object(mirror, "engine_display"), mock.patch("builtins.print") as log:
                    self.assertEqual(lab.run(), 2 if passed else 1)
                log.assert_any_call("SKIP otp not testable on this image: no default SMS app",
                                    flush=True)
                lab.shade.assert_called_once()

    def test_regrant_after_sms_role_and_wait_for_exact_shade_key(self):
        lab = mirror.Lab(SimpleNamespace(adb="guest", timeout=10))
        lab.launch = mock.Mock()
        key = "0|org.local.emulatte.sensitive|38|null|10178"
        lab.shell = mock.Mock(side_effect=["", "android.permission.POST_NOTIFICATIONS: granted=false",
            "", 'Broadcast completed: result=-1, data="queued"', key.replace("|38|", "|37|"), key])
        with mock.patch("time.sleep"), mock.patch("builtins.print"):
            lab.post_shade()
        self.assertEqual(lab.shell.call_args_list[2], mock.call("pm", "grant", "--user", "0",
                         mirror.SENSITIVE, "android.permission.POST_NOTIFICATIONS"))
        self.assertEqual(lab.shell.call_args_list.count(mock.call("cmd", "notification", "list")), 2)
        lab.launch.assert_called_once_with(0, mirror.SENSITIVE + "/.Panel", "scene", "shade")

    def test_shade_post_denial_and_missing_active_record(self):
        lab = mirror.Lab(SimpleNamespace(adb="guest", timeout=1))
        lab.launch = mock.Mock()
        for reply, message in [('result=0, data="shade channel blocked"', "channel blocked"),
                               ('result=-1, data="queued"', "POST_NOTIFICATION: ignore")]:
            lab.shell = mock.Mock(side_effect=["", "", "", reply, "POST_NOTIFICATION: ignore"])
            with mock.patch("time.monotonic", side_effect=[0, 2]), mock.patch("builtins.print"), \
                    self.assertRaisesRegex(ValueError, message):
                lab.post_shade()

    def test_shade_collapses_after_failed_instrumentation(self):
        with tempfile.TemporaryDirectory() as tmp:
            lab = mirror.Lab(SimpleNamespace(output=Path(tmp), adb="guest", duration=2000, timeout=10))
            lab.post_shade = mock.Mock()
            lab.shell = mock.Mock(side_effect=["", "INSTRUMENTATION_CODE: 0", ""])
            lab.fetch = mock.Mock()
            with self.assertRaises(ValueError):
                lab.shade()
            lab.post_shade.assert_called_once_with()
            self.assertEqual(lab.shell.call_args_list[0], mock.call("cmd", "statusbar", "expand-notifications"))
            self.assertEqual(lab.shell.call_args_list[-1], mock.call("cmd", "statusbar", "collapse"))
            lab.fetch.assert_not_called()
