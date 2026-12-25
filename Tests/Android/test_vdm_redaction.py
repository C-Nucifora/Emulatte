"""Exercise the Gate 2 redaction checker with generated CPU frames only."""

from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

from vdm_guest import Guest

with mock.patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from VdmRedaction import check

CHECK = Path(check.__file__)
GREEN, CYAN = bytes.fromhex("00ff00ff"), bytes.fromhex("00ffffff")
BLUE, YELLOW, BLACK = (bytes.fromhex(s) for s in ("0000ffff", "ffff00ff", "000000ff"))
COLOURS = [(outside, centre) for outside in (GREEN, CYAN) for centre in (BLUE, BLACK, YELLOW)]


def pattern(outside, centre, width=check.WIDTH, height=check.HEIGHT):
    border = outside * (width // 4)
    rows = outside * (width * (height // 4))
    return rows + (border + centre * (width // 2) + border) * (height // 2) + rows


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
        outside, centre = COLOURS[version - 1]
        if version == self.faults.get("blank"):
            outside = centre = BLACK
        if version == self.faults.get("missing"):
            centre = outside
        if version == self.faults.get("stuck"):
            centre = BLACK
        return pattern(outside, centre, width, height)

    def publish(self, session, window, peer, generation):
        if self.faults.get("gpu"):
            window.mode = "gpu"
        super().publish(session, window, peer, generation)


class ObservationTest(unittest.TestCase):
    def observe(self, scene, *frames, previous=0):
        # Each scan takes one settle interval. The next frame is ready as soon
        # as the checker releases its predecessor, even during that scan.
        args = SimpleNamespace(timeout=20, settle=1)
        identity = dict(window=17, generation=1)
        now = 0
        pending = list(frames)

        def poll(readers, writers, errors, timeout):
            nonlocal now
            if pending:
                return readers, [], []
            now += timeout
            return [], [], []

        def receive(sock):
            sequence, pixels = pending[0]
            return dict(v=1, ok=True, event="FRAME", format="RGBA8888", resource=0,
                        width=check.WIDTH, height=check.HEIGHT, bytes=len(pixels),
                        sequence=sequence, **identity)

        def release(sock, op, **fields):
            nonlocal now
            self.assertEqual(op, "vdm.release")
            self.assertEqual(fields, dict(sequence=pending.pop(0)[0], **identity))
            now += args.settle

        with mock.patch.multiple(check, time=SimpleNamespace(monotonic=lambda: now),
                                 select=SimpleNamespace(select=poll), receive=receive,
                                 read_exact=lambda *_: bytearray(pending[0][1]),
                                 send=release), mock.patch.object(check, "print", create=True):
            return check.observe(mock.Mock(), identity, previous, scene, args)

    def test_stale_sequence_fails_even_with_correct_pixels(self):
        for sequence in (7, 8):
            with self.subTest(sequence=sequence), self.assertRaisesRegex(ValueError, "stale frame"):
                self.observe(check.SCENES[1], (sequence, pattern(GREEN, BLACK)), previous=8)

    def test_blank_or_previous_picture_cannot_settle(self):
        blank = pattern(BLACK, BLACK)
        for index, scene in enumerate(check.SCENES):
            cases = {"blank": blank}
            if index:
                cases["previous"] = pattern(*COLOURS[index - 1])
            if index >= 3:
                cases["window instead of child"] = pattern(*COLOURS[index - 3])
            for fault, pixels in cases.items():
                with self.subTest(scene=scene[0], fault=fault):
                    with self.assertRaisesRegex(ValueError, scene[0] + " did not settle"):
                        self.observe(scene, (9, pixels), previous=8)

    def test_queued_blank_or_stale_frame_interrupts_a_match(self):
        scene = check.SCENES[-1]
        yellow = pattern(CYAN, YELLOW)
        for bad in (pattern(BLACK, BLACK), pattern(CYAN, BLACK)):
            with self.subTest(blank=bad[:4] == BLACK):
                with self.assertRaisesRegex(ValueError, "child.replaced did not settle"):
                    self.observe(scene, (1, yellow), (2, yellow), (3, bad))

    def test_queued_protected_pixel_fails_on_the_last_scene(self):
        yellow = pattern(CYAN, YELLOW)
        leak = bytes.fromhex("ff00ffff") + yellow[4:]
        with self.assertRaisesRegex(ValueError, "protected test colour"):
            self.observe(check.SCENES[-1], (1, yellow), (2, yellow), (3, leak))

    def test_matching_stream_can_settle_after_a_stale_frame(self):
        black = pattern(GREEN, BLACK)
        blue = pattern(GREEN, BLUE)
        frames = enumerate((black, black, blue, black, black, black, black), start=1)
        self.assertEqual(self.observe(check.SCENES[1], *frames), 6)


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
