"""Synthetic speaker submissions. No VM, Android SDK, sound card or external packages."""

from array import array
from math import pi, sin
from pathlib import Path
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Lab"))
from audio_metrics import Capture, DATA, RATE, SECOND, analyse, continuous, opening
from audio import media_volume, STEPS


def tone(hz, peak=4096):
    return array("h", (round(peak * sin(2 * pi * hz * i / RATE)) for i in range(RATE)))


def recording(path):
    # The first second stands for cold startup. The onset deliberately
    # falls inside a 1024-frame packet.
    zero = array("h", [0]) * RATE
    note = tone(1000)
    note[:4800] = tone(1000, 2048)[:4800]
    chirp = array("h", (round(4096 * sin(2 * pi * (500 * t + 2000 * t * t)))
                        for t in (i / RATE for i in range(RATE // 2))))
    signal = zero + note + tone(1000) + zero[:RATE // 2] + chirp
    full = tone(997)
    low = tone(997, 1024)
    signal += full * 2 + tone(997, 2048) * 2 + low * 2 + zero * 2 + low * 2 + full * 64
    pcm = array("h", [0]) * (len(signal) * 2)
    pcm[::2] = pcm[1::2] = signal
    if sys.byteorder != "little":
        pcm.byteswap()
    header = bytearray(DATA)
    size = len(pcm) * 2
    count = (size + 4095) // 4096
    struct.pack_into("<4sI8sIHHIIHH4sIII", header, 0, b"RIFF", DATA + size - 8, b"WAVEfmt ",
                     16, 1, 2, RATE, RATE * 4, 4, 16, b"avot", DATA - 52, 0, count)
    struct.pack_into("<4sI", header, DATA - 8, b"data", size)
    for i in range(count):
        offset = i * 4096
        ns = SECOND + i * 1024 * SECOND // RATE
        struct.pack_into("<QII", header, 52 + i * 16, ns, offset, min(4096, size - offset))
    with path.open("wb") as dest:
        dest.write(header)
        pcm.tofile(dest)
    return {"request": SECOND, **{key: (at + 1) * SECOND for at, key, _ in STEPS}}


class SpeakerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.path = Path(folder.name) / "speaker.wav"
        cls.events = recording(cls.path)

    def test_fixture_levels_sweep_and_continuity(self):
        result = analyse(self.path, self.events)
        self.assertEqual(result["continuous_frames"], 2880000)
        self.assertEqual(result["levels_db"]["mute"], "digital silence")
        self.assertAlmostEqual(result["levels_db"]["half"][0], -6.02, places=2)
        self.assertAlmostEqual(result["levels_db"]["restore"][1], -12.04, places=2)

    def test_cut_opening_wrong_pitch_and_late_start(self):
        capture = Capture(self.path)
        with self.assertRaisesRegex(ValueError, "First tone"):
            opening(capture, -SECOND)
        left = capture.channels[0]
        left[RATE:RATE + 1024] = array("h", [0]) * 1024
        with self.assertRaisesRegex(ValueError, "marker"):
            opening(capture, SECOND)
        left[RATE:RATE + 4800] = tone(1000, 2048)[:4800]
        left[RATE + 9600:RATE + 57600] = tone(900)
        with self.assertRaisesRegex(ValueError, "frequency"):
            opening(capture, SECOND)

    def test_wrong_gain_and_one_nonzero_muted_sample(self):
        for key, shifted in (("half", 8), ("mute", 12)):
            events = dict(self.events, **{key: (1 + shifted) * SECOND})
            with self.assertRaisesRegex(ValueError, "level|digital silence"):
                analyse(self.path, events)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "leak.wav"
            path.write_bytes(self.path.read_bytes())
            with path.open("r+b") as stream:
                stream.seek(DATA + 11 * RATE * 4 + 2)
                stream.write(b"\x01")
            with self.assertRaisesRegex(ValueError, "digital silence"):
                analyse(path, self.events)

    def test_drop_repeat_and_silent_buffer(self):
        audio = tone(997) * 60
        at = RATE * 2
        for replacement in (audio[at - 1024:at], array("h", [0]) * 1024, audio[at + 1024:at + 2048]):
            audio[at:at + 1024] = replacement
            with self.assertRaisesRegex(ValueError, "discontinuity"):
                continuous(audio)

    def test_invalid_incomplete_and_overrun_files(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "bad.wav"
            path.write_bytes(b"RIFF")
            with self.assertRaisesRegex(ValueError, "truncated"):
                Capture(path)
            path.write_bytes(self.path.read_bytes())
            with path.open("r+b") as stream:
                stream.seek(44)
                stream.write(b"\x01")
            with self.assertRaisesRegex(ValueError, "stopped early"):
                Capture(path)

    def test_disposable_guest_volume_must_reach_maximum(self):
        replies = iter(["volume is 7 in range [0..15]", "", "volume is 15 in range [0..15]"])
        self.assertEqual(media_volume(lambda *args: next(replies)), 15)
        with self.assertRaisesRegex(ValueError, "maximum"):
            media_volume(lambda *args: "volume is 5 in range [0..15]")
