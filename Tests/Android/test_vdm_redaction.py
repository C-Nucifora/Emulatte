"""Exercise the Gate 2 redaction checker with generated CPU frames only."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from vdm_guest import Guest

CHECK = Path(__file__).resolve().parents[1] / "VdmRedaction/check.py"
GREEN, CYAN = bytes.fromhex("00ff00ff"), bytes.fromhex("00ffffff")
BLUE, YELLOW, BLACK = (bytes.fromhex(s) for s in ("0000ffff", "ffff00ff", "000000ff"))


class ColourGuest(Guest):
    def apply(self, session, command):
        if command["op"] == "vdm.open":
            self.opened = command
        if command["op"] == "vdm.launch":
            self.activity = command["activity"]
        super().apply(session, command)

    def picture(self, version, width, height):
        if version == 0:
            return BLACK * (width * height)
        leak = self.faults.get("leak")
        if leak and version > leak:
            version -= 1
        elif version == leak:
            # Queue the correct frame immediately after a single bad pixel.
            with self.changed:
                self.session.windows[17].version += 1
                self.changed.notify_all()
            pixel = bytes.fromhex("ff0000ff" if version == 2 else "ff00ffff")
            return pixel + BLACK * (width * height - 1)
        outside = GREEN if version <= 3 else CYAN
        centre = (BLUE, BLACK, YELLOW)[(version - 1) % 3]
        if version == self.faults.get("blank"):
            outside = centre = BLACK
        if version == self.faults.get("missing"):
            centre = outside
        if version == self.faults.get("stuck"):
            centre = BLACK
        border = outside * (width // 4)
        rows = outside * (width * (height // 4))
        return rows + (border + centre * (width // 2) + border) * (height // 2) + rows

    def publish(self, session, window, peer, generation):
        if self.faults.get("gpu"):
            window.mode = "gpu"
        super().publish(session, window, peer, generation)


class RedactionTest(unittest.TestCase):
    def check(self, **faults):
        with tempfile.TemporaryDirectory() as folder:
            guest = ColourGuest(folder, **faults)
            try:
                done = subprocess.run([sys.executable, "-B", CHECK, folder, "--timeout", "2",
                                       "--settle", "0.05"], text=True, capture_output=True,
                                      timeout=20)
                self.assertEqual(guest.opened["package"], "org.local.emulatte.redaction")
                self.assertEqual(guest.opened["mode"], "cpu")
                self.assertEqual(guest.activity, "org.local.emulatte.redaction.Main")
                self.assertEqual(guest.commands, [])
                self.assertEqual({p.name for p in Path(folder).iterdir()},
                                 {"vsock.sock", "adb.sock", "adb"})
                return done
            finally:
                guest.close()

    def test_both_layers_and_replacements(self):
        done = self.check()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual([line.partition(":")[0] for line in done.stdout.splitlines()],
                         [f"PASS {layer}.{phase}" for layer in ("window", "child")
                          for phase in ("control", "secure", "replaced")])

    def test_one_transient_pixel_fails_even_outside_the_target(self):
        for phase in (2, 5):
            with self.subTest(phase=phase):
                done = self.check(leak=phase)
                self.assertNotEqual(done.returncode, 0)
                self.assertIn("protected test colour", done.stderr)

    def test_black_display_missing_child_and_stale_black_fail(self):
        for fault, phase, label in (("blank", 2, "window.secure"), ("missing", 5, "child.secure"),
                                    ("stuck", 6, "child.replaced")):
            with self.subTest(fault=fault):
                done = self.check(**{fault: phase})
                self.assertNotEqual(done.returncode, 0)
                self.assertIn(label, done.stderr)

    def test_resource_handle_cannot_pass(self):
        done = self.check(gpu=True)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("unexpected Gate 2 reply", done.stderr)
