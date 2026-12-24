"""Exercise the player's ADB checks without an AOSP checkout."""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


BOARD = Path(__file__).resolve().parents[2] / "Android/Image/player_arm64/BoardConfig.mk"


@unittest.skipUnless(shutil.which("make"), "requires make")
class BoardConfigTests(unittest.TestCase):
    def evaluate(self, *variables):
        with tempfile.TemporaryDirectory() as temp:
            # Stand in for the inherited board. Product variables are already resolved here.
            base = Path(temp) / "device/google/cuttlefish/vsoc_arm64_only/BoardConfig.mk"
            base.parent.mkdir(parents=True)
            base.write_text("all: ; @:\n")
            return subprocess.run(["make", "-f", BOARD, *variables], cwd=temp,
                                  capture_output=True, text=True)

    def test_secure_defaults_pass(self):
        result = self.evaluate("PRODUCT_PRODUCT_PROPERTIES=ro.adb.secure=1")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_development_adb(self):
        result = self.evaluate("PRODUCT_PACKAGES=EmulatteGuestService set_adb")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Remove set_adb", result.stderr)

        for variable in ("PRODUCT_PRODUCT_PROPERTIES", "PRODUCT_SYSTEM_PROPERTIES"):
            for prop in ("ro.adb.secure=0", "persist.adb.tcp.port=5555",
                         "service.adb.listen_addrs=vsock:8382,vsock:5555",
                         "service.adb.listen_addrs?=vsock:8382"):
                with self.subTest(variable=variable, prop=prop):
                    result = self.evaluate(f"{variable}={prop}")
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("development ADB defaults", result.stderr)


if __name__ == "__main__":
    unittest.main()
