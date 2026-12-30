"""Check extracted VNDK libraries without Git, Android tools or an image."""

from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import vndk_prebuilts as vndk

# git hash-object on the binary fixtures written below, in libexif, libnl order.
BLOBS = {
    31: ("e965cf4227460fd022c9de5702550956bd7ebe02", "0b6ff94e84585ff3bb0f8d0a9091a8995c917ad9"),
    32: ("a8fec6f779952227c8d2dadca67fb7af3699756e", "a68877d619c058aede8ff2d2b13ab5cbf1a2df20"),
    33: ("3cef8ed5f414d6454d68a4ef67bdce911ec95f8c", "69db867a2fbd6c4ce77076ecf153c5b4ddbf7100"),
    34: ("ac7ad30c8eb868cd308aa275f3495a7fa866a3e3", "eda2608d389b14a76e76be14124dfa5b20f97c5b"),
}
NAMES = ("libexif.so", "libnl.so")


class VndkPrebuiltTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.assertEqual(set(vndk.PREBUILTS), set(BLOBS))
        for version, ids in BLOBS.items():
            folder = self.root / f"com.android.vndk.v{version}.apex/lib64"
            folder.mkdir(parents=True)
            revision, pins = vndk.PREBUILTS[version]
            self.assertRegex(revision, r"^[0-9a-f]{40}$")
            self.assertEqual(set(pins), set(NAMES))
            for name in NAMES:
                (folder / name).write_bytes(f"{version}/{name}".encode() + b"\0\xff")
            fixtures = patch.dict(pins, zip(NAMES, ids))
            fixtures.start()
            self.addCleanup(fixtures.stop)
        self.last = self.root / "com.android.vndk.v34.apex/lib64/libnl.so"

    def test_reports_all_eight_installed_paths_and_upstream_blobs(self):
        stdout = io.StringIO()
        with redirect_stdout(stdout):
            vndk.main([str(self.root)])
        report = json.loads(stdout.getvalue())
        self.assertEqual(report["build"], "17174557")
        self.assertEqual(report["libraries"], [
            dict(path=f"com.android.vndk.v{version}.apex/lib64/{name}", gitBlob=blob,
                 project=f"platform/prebuilts/vndk/v{version}", revision=vndk.PREBUILTS[version][0],
                 prebuilt=f"arm64/arch-arm64-armv8-a/shared/vndk-core/{name}")
            for version, ids in BLOBS.items() for name, blob in zip(NAMES, ids)
        ])

    def test_same_size_substitution_fails_without_a_partial_report(self):
        other = self.root / "com.android.vndk.v33.apex/lib64/libnl.so"
        self.last.write_bytes(other.read_bytes())
        stdout = io.StringIO()
        with redirect_stdout(stdout), self.assertRaisesRegex(ValueError, "v34.apex/lib64/libnl.so") as caught:
            vndk.main([str(self.root)])
        self.assertIn(BLOBS[34][1], str(caught.exception))
        self.assertIn(BLOBS[33][1], str(caught.exception))
        self.assertEqual(stdout.getvalue(), "")

    def test_rejects_empty_truncated_and_extended_libraries(self):
        data = self.last.read_bytes()
        for changed in (b"", data[:-1], data + b"\0"):
            with self.subTest(size=len(changed)):
                self.last.write_bytes(changed)
                with self.assertRaisesRegex(ValueError, "libnl.so: expected Git blob"):
                    vndk.inspect(self.root)

    def test_missing_arm64_library_cannot_fall_back_to_arm(self):
        arm = self.last.parent.parent / "lib"
        arm.mkdir()
        self.last.rename(arm / self.last.name)
        with self.assertRaisesRegex(ValueError, "lib64/libnl.so"):
            vndk.inspect(self.root)

    def test_rejects_links_even_to_matching_bytes(self):
        for path in (self.last, self.last.parent, self.last.parent.parent):
            with self.subTest(path=path):
                target = path.rename(self.root / "elsewhere")
                path.symlink_to(target)
                with self.assertRaisesRegex(ValueError, "v34.apex"):
                    vndk.inspect(self.root)
                path.unlink()
                target.rename(path)

    def test_cli_uses_real_pins_and_rejects_the_first_fixture(self):
        result = subprocess.run([sys.executable, "-I", "-B", vndk.__file__, self.root],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("v31.apex/lib64/libexif.so", result.stderr)
        self.assertIn("92b0458667ffe9d8fef47800713eff1447f69171", result.stderr)
        self.assertIn(BLOBS[31][0], result.stderr)
        self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()
