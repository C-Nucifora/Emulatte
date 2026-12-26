"""Synthetic speaker submissions. No VM, Android SDK, sound card or external packages."""

from array import array
from math import pi, sin
from pathlib import Path
import struct
import sys
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Lab"))
from audio_metrics import Capture, DATA, RATE, SECOND, analyse, continuous, opening
from audio import AudioLab, check_mute, guarded_tone, media_volume, STEPS, STOP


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


class OutputMuteTests(unittest.TestCase):
    def setUp(self):
        library = patch("ctypes.CDLL")
        self.addCleanup(library.stop)
        self.get = library.start().return_value.AudioObjectGetPropertyData
        self.get.side_effect = self.read
        self.outputs = iter([17])
        self.mutes = {17: 1, 23: 0}
        self.reads = []

    def read(self, obj, address, qualifier_size, qualifier, size, result):
        prop = address._obj
        selector = prop.selector.to_bytes(4, "big")
        self.assertEqual((prop.element, qualifier_size, qualifier, size._obj.value), (0, 0, None, 4))
        self.reads.append((obj, selector))
        if selector == b"dOut":
            self.assertEqual((obj, prop.scope.to_bytes(4, "big")), (1, b"glob"))
            result._obj.value = next(self.outputs)
        else:
            self.assertEqual((selector, prop.scope.to_bytes(4, "big")), (b"mute", b"outp"))
            if obj not in self.mutes:
                return int.from_bytes(b"who?", "big")  # kAudioHardwareUnknownPropertyError
            result._obj.value = self.mutes[obj]
        return 0

    def test_muted_output_allows_playback_and_stops_the_fixture(self):
        device, child = Mock(), Mock()
        with guarded_tone(device, child):
            pass
        device.assert_called_once_with(*STOP)
        child.terminate.assert_not_called()
        self.assertEqual(self.reads, [(1, b"dOut"), (17, b"mute")])

    def test_unmuted_before_boot_never_starts_the_guest(self):
        self.mutes[17] = 0
        lab = AudioLab(Mock(output=Path.cwd()))
        lab.report["features"] = ["output-gain"]
        lab.engine = Mock()
        with self.assertRaisesRegex(ValueError, "Before guest boot.*unmuted"):
            lab.measure_all()
        lab.engine.assert_not_called()

    def test_missing_mute_property_refuses_tone(self):
        self.mutes.clear()
        with self.assertRaisesRegex(RuntimeError, "Before tone.*cannot read.*mute.*status"):
            with guarded_tone(Mock(), Mock()):
                self.fail("Started playback without a mute control")

    def test_default_device_call_fails(self):
        self.get.side_effect = None
        self.get.return_value = -1
        with self.assertRaisesRegex(RuntimeError, "Before guest boot.*dOut.*status -1"):
            check_mute("Before guest boot")

    def test_unexpected_values_are_not_muted(self):
        self.mutes[17] = 2
        with self.assertRaisesRegex(RuntimeError, "Unexpected Mac mute value"):
            check_mute("Before tone")

    def test_default_device_change_stops_playback(self):
        self.outputs = iter([17, 23])
        device, child = Mock(), Mock()
        with self.assertRaisesRegex(ValueError, "During playback.*unmuted"):
            with guarded_tone(device, child) as failed:
                self.assertTrue(failed.wait(5))
        self.assertEqual(self.reads, [(1, b"dOut"), (17, b"mute"), (1, b"dOut"), (23, b"mute")])
        device.assert_called_once_with(*STOP)

    def test_failed_stop_on_unmute_terminates_the_engine(self):
        self.outputs = iter([17, 17])
        child = Mock()
        child.poll.return_value = None
        device = Mock(side_effect=OSError("adb disconnected"))
        with patch("audio.sys.stderr"), self.assertRaisesRegex(ValueError, "During playback.*unmuted"):
            with guarded_tone(device, child) as failed:
                self.mutes[17] = 0
                self.assertTrue(failed.wait(5))
        device.assert_called_once_with(*STOP)
        child.terminate.assert_called_once_with()

    def test_lost_mute_control_terminates_a_blocked_guest(self):
        self.outputs = iter([17, 24])
        child = Mock()
        child.poll.return_value = None
        terminated = threading.Event()
        child.terminate.side_effect = terminated.set
        with patch("audio.sys.stderr") as log:
            with self.assertRaisesRegex(RuntimeError, "During playback.*cannot read.*object 24"):
                with guarded_tone(Mock(), child):
                    self.assertTrue(terminated.wait(5))
            self.assertIn("During playback", log.write.call_args_list[0].args[0])
        child.terminate.assert_called_once_with()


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
