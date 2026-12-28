"""Check the game fixture's input and marker without an Android device."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


LAB = Path(__file__).resolve().parent


class TapMarkerTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("javac") and shutil.which("java"), "Requires a JDK")
    def test_marker_only_counts_complete_taps(self):
        with tempfile.TemporaryDirectory() as classes:
            source = LAB / "game/src/main/java/org/local/emulatte/lab/TapMarker.java"
            subprocess.run(["javac", "--release", "17", "-d", classes, source,
                            LAB / "TapMarkerTest.java"], check=True)
            subprocess.run(["java", "-ea", "-cp", classes,
                            "org.local.emulatte.lab.TapMarkerTest"], check=True)


if __name__ == "__main__":
    unittest.main()
