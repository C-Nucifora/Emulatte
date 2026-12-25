"""Run the Gate 2 setup script against a simulated adb and a simulated guest."""

import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from vdm_guest import ROLE, SERVICE, Guest

SCRIPT = Path(__file__).resolve().parents[2] / "Android/GuestService/vdm/gate2.sh"
OPTIONS = f"cmd companiondevice associate 0 {SERVICE} --profile {ROLE} --self-managed true"
POSITIONS = f"cmd companiondevice associate 0 {SERVICE} 02:00:00:00:57:01 {ROLE} true"


class SetupTest(unittest.TestCase):
    def setup(self, installed=False, associated=False, image=False, **faults):
        """Run the script with the probe as its driver mode. Returns the result and adb calls."""
        runtime = tempfile.TemporaryDirectory()
        self.addCleanup(runtime.cleanup)
        guest = Guest(runtime.name, **faults)
        self.addCleanup(guest.close)
        apk = Path(runtime.name) / "update.apk"
        apk.write_bytes(b"signed update")
        guest.update = hashlib.sha256(apk.read_bytes()).hexdigest()
        guest.installed, guest.associated = guest.update if installed else "stock", associated
        self.guest = guest
        environment = dict(os.environ, FAKE_ADB=str(Path(runtime.name) / "adb.sock"),
                           PATH=runtime.name + os.pathsep + os.environ["PATH"])
        done = subprocess.run(["sh", SCRIPT, "--image" if image else apk, runtime.name, "--probe"], capture_output=True,
                              text=True, timeout=120, env=environment)
        return done, [" ".join(call[1:]) for call in guest.commands if call[0] == "shell"]

    def test_integrated_guest_never_calls_adb_for_setup(self):
        done, calls = self.setup(image=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(calls)
        self.assertFalse(self.guest.commands)

    def test_fresh_guest_reboots_immediately_after_install(self):
        done, calls = self.setup(old=True)
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertEqual(calls[-1], "-T pm install -r --allow-persistent -S 13")
        self.assertEqual(self.guest.commands[-1], ["reboot"])
        self.assertFalse(any("kill" in call for call in calls))
        self.assertIn("unlock display 0", done.stderr)
        self.assertIn("new runtime folder", done.stderr)
        self.assertEqual(self.guest.installed, self.guest.update)
        self.assertFalse(self.guest.faults["old"])

    def test_install_and_reboot_failures_stop_setup(self):
        failed, _ = self.setup(install_failed=True)
        self.assertIn("pm install failed", failed.stderr)
        self.assertNotIn(["reboot"], self.guest.commands)
        failed, _ = self.setup(reboot_failed=True)
        self.assertEqual(failed.returncode, 2)
        self.assertIn("adb reboot failed", failed.stderr)

    def test_after_reboot_sets_up_association_and_checks_service(self):
        done, calls = self.setup(installed=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(OPTIONS, calls)
        self.assertNotIn(POSITIONS, calls)
        self.assertIn("Build type is userdebug", done.stdout)
        self.assertIn("holds the nearby streaming role", done.stdout)
        self.assertEqual(done.stdout.count("\ngranted "), 5)
        self.assertTrue(done.stdout.rstrip().endswith("has the virtual window streams"))

    def test_stale_process_without_new_install_does_not_reboot_in_a_loop(self):
        done, calls = self.setup(installed=True, old=True)
        self.assertEqual(done.returncode, 2)
        self.assertIn("adb reboot", done.stderr)
        self.assertNotIn(["reboot"], self.guest.commands)
        self.assertFalse(any("kill" in call for call in calls))

    def test_prepared_guest_is_left_alone(self):
        done, calls = self.setup(installed=True, associated=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("already installed", done.stdout)
        self.assertNotIn(["reboot"], self.guest.commands)
        for call in calls:
            self.assertNotIn("pm install", call)
            self.assertNotIn("associate", call)
            self.assertNotIn("kill", call)

    def test_positional_build_gets_the_positional_command(self):
        done, calls = self.setup(installed=True, positional=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertLess(calls.index(OPTIONS), calls.index(POSITIONS))
        self.assertIn("positional arguments", done.stdout)

    def test_wrong_build_stops_with_a_reason(self):
        done, calls = self.setup(build="user")
        self.assertEqual(done.returncode, 2)
        self.assertIn("Build type is 'user'. Gate 2 needs 'userdebug'.", done.stderr)
        self.assertEqual(calls, ["getprop ro.build.type"])


if __name__ == "__main__":
    unittest.main()
