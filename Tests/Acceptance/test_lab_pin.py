"""Run the exact guest script against a local stand-in for locksettings."""

from argparse import Namespace
from pathlib import Path
import signal
import subprocess
import tempfile
import traceback
import unittest
from unittest.mock import patch

import lab_pin

# A separate process holds the credential, so the tests observe cleanup on EOF and HUP.
COMMANDS = """
am() { echo 0; }
locksettings() {
    case "$1" in
    verify)
        [ "$(cat credential)" = "${5:-}" ] || return 1
        echo 'Lock credential verified successfully' ;;
    set-pin)
        echo "$4" > credential
        [ ! -f fail ] ;;
    clear)
        [ "$(cat credential)" = "$5" ] || return 1
        : > credential ;;
    esac
}
input() { echo "$*" >> events; }
wm() { echo "$*" >> events; }
"""


class PinTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name)
        self.pin = self.path / "credential"
        self.pin.touch()
        self.args = Namespace(adb="disposable", timeout=10)
        command = lab_pin.pin_command(self.args)
        self.assertEqual(command[:-1], ["adb", "-s", "disposable", "shell", "-T"])
        self.local = ["sh", "-c", 'cd "$1" || exit 1\n' + COMMANDS + command[-1], "sh", self.path]
        shim = patch.object(lab_pin, "pin_command", return_value=self.local)
        shim.start()
        self.addCleanup(shim.stop)

    def test_normal_and_interrupted_run(self):
        for error in (KeyboardInterrupt, ValueError):
            with self.assertRaises(error), lab_pin.temporary_pin(self.args):
                self.assertTrue(self.pin.read_text().strip().isdigit())
                raise error()
            self.assertEqual(self.pin.read_text(), "")
        with lab_pin.temporary_pin(self.args):
            self.assertTrue(self.pin.read_text())
        self.assertEqual(self.pin.read_text(), "")
        self.assertEqual((self.path / "events").read_text().splitlines(),
                         ["keyevent KEYCODE_WAKEUP", "dismiss-keyguard"] * 3)

    def test_adb_disconnect_runs_guest_cleanup(self):
        with subprocess.Popen(self.local, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            proc.stdin.write(b"84792650\n")
            proc.stdin.flush()
            self.assertEqual(proc.stdout.readline(), b"ready\n")
            proc.send_signal(signal.SIGHUP)
            self.assertEqual(proc.wait(timeout=self.args.timeout), 1)
        self.assertEqual(self.pin.read_text(), "")

    def test_existing_credential_untouched(self):
        self.pin.write_text("existing")
        with self.assertRaisesRegex(ValueError, "status 1.*existing credential"), \
                lab_pin.temporary_pin(self.args):
            self.fail("Must refuse an existing credential")
        self.assertEqual(self.pin.read_text(), "existing")
        self.assertFalse((self.path / "events").exists())

    def test_refusal_before_host_writes(self):
        self.pin.write_text("existing")
        start = subprocess.Popen

        def refused(*args, **kwargs):
            proc = start(*args, **kwargs)
            # The real guest script must refuse before it ever reads stdin.
            self.assertEqual(proc.wait(timeout=self.args.timeout), 1)
            return proc

        with patch("subprocess.Popen", refused), patch("secrets.randbelow", return_value=12345678), \
                self.assertRaisesRegex(ValueError, "status 1.*existing credential"):
            try:
                with lab_pin.temporary_pin(self.args):
                    self.fail("Shell already exited")
            except ValueError as error:
                self.assertNotIn("22345678", repr(error.args))
                self.assertNotIn("22345678", traceback.format_exc())
                raise

    def test_other_input_errors_still_surface(self):
        for method in ("write", "flush", "close"):
            with self.subTest(method=method), patch("subprocess.Popen") as start, \
                    patch("lab_pin.select.select", return_value=([1], [], [])):
                proc = start.return_value.__enter__.return_value
                proc.stdout.readline.return_value = b""
                getattr(proc.stdin, method).side_effect = OSError(5, b"input bytes")
                proc.wait.return_value = 1
                with self.assertRaises(OSError) as caught, lab_pin.temporary_pin(self.args):
                    self.fail("Input failed")
                self.assertEqual(caught.exception.errno, 5)
                self.assertNotIn("input bytes", repr(caught.exception.args))
                self.assertIsNone(caught.exception.__context__)
                proc.wait.assert_called_once_with(timeout=self.args.timeout)

    def test_setup_error_after_setting_still_clears(self):
        (self.path / "fail").touch()
        with self.assertRaises(ValueError), lab_pin.temporary_pin(self.args):
            self.fail("Expected setup failure")
        self.assertEqual(self.pin.read_text(), "")
