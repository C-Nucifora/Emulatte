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
    def setup(self, installed=False, associated=False, **faults):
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
        done = subprocess.run(["sh", SCRIPT, apk, runtime.name, "--probe"], capture_output=True,
                              text=True, timeout=120, env=environment)
        return done, [" ".join(call[1:]) for call in guest.commands if call[0] == "shell"]

    def test_fresh_guest_is_updated_associated_and_restarted(self):
        done, calls = self.setup(old=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        install = next(call for call in calls if call.startswith("-T pm install"))
        self.assertEqual(install, "-T pm install -r --allow-persistent -S 13")
        self.assertIn(OPTIONS, calls)
        self.assertNotIn(POSITIONS, calls)
        self.assertIn("su 0 kill 4242", calls)
        self.assertEqual(self.guest.installed, self.guest.update)
        self.assertLess(calls.index("input keyevent 224"), calls.index("su 0 kill 4242"))
        self.assertIn("Build type is userdebug", done.stdout)
        self.assertIn("holds the nearby streaming role", done.stdout)
        self.assertEqual(done.stdout.count("\ngranted "), 5)
        self.assertIn("lacks the virtual window streams", done.stdout)
        # The port is silent once while the service restarts. The script must wait it out.
        self.assertIn("probe: no answer from the guest service", done.stdout)
        self.assertTrue(done.stdout.rstrip().endswith("has the virtual window streams"))

    def test_prepared_guest_is_left_alone(self):
        done, calls = self.setup(installed=True, associated=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("already installed", done.stdout)
        for call in calls:
            self.assertNotIn("pm install", call)
            self.assertNotIn("associate", call)
            self.assertNotIn("kill", call)

    def test_positional_build_gets_the_positional_command(self):
        done, calls = self.setup(positional=True)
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
