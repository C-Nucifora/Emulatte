"""Run the exact guest script against a local stand-in for locksettings."""

from argparse import Namespace
from pathlib import Path
import signal
import subprocess
import tempfile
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
            proc.wait(timeout=10)
        self.assertEqual(self.pin.read_text(), "")

    def test_existing_credential_untouched(self):
        self.pin.write_text("existing")
        with self.assertRaises(ValueError), lab_pin.temporary_pin(self.args):
            self.fail("Must refuse an existing credential")
        self.assertEqual(self.pin.read_text(), "existing")
        self.assertFalse((self.path / "events").exists())

    def test_setup_error_after_setting_still_clears(self):
        (self.path / "fail").touch()
        with self.assertRaises(ValueError), lab_pin.temporary_pin(self.args):
            self.fail("Expected setup failure")
        self.assertEqual(self.pin.read_text(), "")
