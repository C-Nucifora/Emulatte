"""Run the exact guest script against a local stand-in for locksettings."""

from argparse import Namespace
from pathlib import Path
import signal
import subprocess
import tempfile
import time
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
        # Hold setup before ready until the host gives up and closes stdin.
        [ ! -f slow ] || cat > /dev/null <&3
        [ ! -f fail ] ;;
    clear)
        [ ! -f stuck ] || return 1
        [ "$(cat credential)" = "$5" ] || return 1
        : > credential ;;
    esac
}
input() { echo "$*" >> events; }
wm() { echo "$*" >> events; }
"""


def formatted(error):
    return "".join(traceback.format_exception(type(error), error, error.__traceback__))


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
        self.local = ["sh", "-c", 'cd "$1" || exit 1\nexec 3<&0\n' + COMMANDS + command[-1], "sh", self.path]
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
                expected = OSError if method == "close" else ValueError
                with self.assertRaises(expected) as caught, lab_pin.temporary_pin(self.args):
                    self.fail("Input failed")
                failure = caught.exception if method == "close" else caught.exception.__cause__
                self.assertEqual(failure.errno, 5)
                self.assertIsNone(failure.__context__)
                self.assertIn("PIN shell input failed", str(caught.exception))
                self.assertIn("Discard this instance", str(caught.exception))
                self.assertNotIn("input bytes", formatted(caught.exception))
                proc.wait.assert_called_once_with(timeout=self.args.timeout)

    def assert_warned(self, problem):
        for name in ("slow", "stuck"):
            (self.path / name).touch()
        # Catch a bare interrupt too, so a regression cannot stop the test run.
        with self.assertRaises((ValueError, KeyboardInterrupt)) as caught, \
                lab_pin.temporary_pin(self.args):
            self.fail("Setup did not finish")
        self.assertEqual(str(caught.exception), f"{problem}. PIN shell exited with status 1. "
                         "Could not confirm PIN cleanup. Android may still have the lab PIN. "
                         "Discard this instance.")
        pin = self.pin.read_text().strip()
        self.assertTrue(pin.isdigit())
        self.assertNotIn(pin, formatted(caught.exception))

    def during_setup(self, result):
        """Replace the wait for ready once the held setup has set the PIN."""
        def wait(*args):
            deadline = time.monotonic() + self.args.timeout
            while not self.pin.read_text().endswith("\n"):
                self.assertLess(time.monotonic(), deadline, "Setup never set the PIN")
                time.sleep(0.01)
            if result is KeyboardInterrupt:
                raise result
            return result

        return patch("lab_pin.select.select", wait)

    def test_slow_setup_with_failed_cleanup_warns(self):
        with self.during_setup(([], [], [])):
            self.assert_warned("PIN shell did not report ready before the deadline")

    def test_interrupted_setup_with_failed_cleanup_warns(self):
        with self.during_setup(KeyboardInterrupt):
            self.assert_warned("KeyboardInterrupt")

    def test_interrupted_setup_with_confirmed_cleanup_stays_an_interrupt(self):
        (self.path / "slow").touch()
        with self.during_setup(KeyboardInterrupt), \
                self.assertRaises(KeyboardInterrupt), lab_pin.temporary_pin(self.args):
            self.fail("Setup did not finish")
        self.assertEqual(self.pin.read_text(), "")

    def test_shell_that_never_finishes_says_what_to_do(self):
        for stopped in (subprocess.TimeoutExpired("adb", 10), KeyboardInterrupt()):
            with self.subTest(stopped=stopped), patch("subprocess.Popen") as start:
                proc = start.return_value.__enter__.return_value
                proc.stdin.flush.side_effect = BrokenPipeError
                proc.wait.side_effect = stopped
                with self.assertRaises((ValueError, TimeoutError, KeyboardInterrupt)) as caught, \
                        lab_pin.temporary_pin(self.args):
                    self.fail("Setup did not finish")
                self.assertEqual(str(caught.exception),
                                 "PIN shell did not finish. Could not confirm PIN cleanup. "
                                 "Android may still have the lab PIN. Discard this instance.")
                proc.kill.assert_called_once_with()

    def test_setup_error_after_setting_still_clears(self):
        (self.path / "fail").touch()
        with self.assertRaises(ValueError), lab_pin.temporary_pin(self.args):
            self.fail("Expected setup failure")
        self.assertEqual(self.pin.read_text(), "")
