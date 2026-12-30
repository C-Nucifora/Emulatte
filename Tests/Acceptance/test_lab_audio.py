"""Synthetic speaker submissions. No VM, Android SDK, sound card or external packages."""

from array import array
from contextlib import contextmanager, nullcontext
from itertools import count
from math import pi, sin
from pathlib import Path
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Lab"))
from audio_metrics import Capture, DATA, RATE, SECOND, analyse, continuous, opening
from audio import AudioLab, check_mute, MuteGuard, media_volume, STEPS, STOP


def tone(hz, peak=4096, frames=RATE):
    return array("h", (round(peak * sin(2 * pi * hz * i / RATE)) for i in range(frames)))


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
        with MuteGuard(AudioLab(Mock())) as guard:
            guard.attach(child)
            with guard.tone(device):
                pass
        device.assert_called_once_with(*STOP)
        child.kill.assert_not_called()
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
            with MuteGuard(AudioLab(Mock())) as guard, guard.tone(Mock()):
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

    def test_unmute_during_guest_boot_kills_engine(self):
        self.outputs = iter([17, 23])
        killed = threading.Event()
        child = Mock()
        child.kill.side_effect = killed.set
        with self.assertRaisesRegex(ValueError, "During guest boot.*unmuted"):
            with MuteGuard(AudioLab(Mock())) as guard:
                guard.confirm("Before guest boot")
                guard.attach(child)
                self.assertTrue(killed.wait(5))
        self.assertEqual(self.reads, [(1, b"dOut"), (17, b"mute"), (1, b"dOut"), (23, b"mute")])
        child.kill.assert_called_once_with()

    def test_watchdog_retries_failed_and_ineffective_kills_until_exit(self):
        child = Mock()
        child.kill.side_effect = [PermissionError("first signal failed"), None, None]
        child.wait.side_effect = [subprocess.TimeoutExpired("engine", 0.1),
                                  subprocess.TimeoutExpired("engine", 0.1), -signal.SIGKILL]
        with self.assertRaisesRegex(ValueError, "unmuted"):
            with MuteGuard(AudioLab(Mock())) as guard:
                guard.attach(child)
                guard.abort(ValueError("unmuted"))
        self.assertEqual(child.kill.call_count, 3)
        self.assertEqual([call.kwargs for call in child.wait.call_args_list], [{"timeout": 0.1}] * 3)

    def test_failed_stop_kills_engine(self):
        child = Mock()
        device = Mock(side_effect=OSError("adb disconnected"))
        with self.assertRaisesRegex(OSError, "adb disconnected"):
            with MuteGuard(AudioLab(Mock())) as guard:
                guard.attach(child)
                with guard.tone(device):
                    pass
        device.assert_called_once_with(*STOP)
        child.kill.assert_called_once_with()

    def test_interrupt_and_deadline_kill_even_during_blocked_adb(self):
        for cause in (KeyboardInterrupt, TimeoutError):
            with self.subTest(cause=cause), patch("audio.mac_output_muted", return_value=True):
                lab = AudioLab(Mock())
                killed = threading.Event()
                child = Mock()
                child.kill.side_effect = killed.set
                with self.assertRaises(cause):
                    with MuteGuard(lab) as guard:
                        guard.attach(child)
                        with guard.tone(Mock(side_effect=cause)):
                            if cause is KeyboardInterrupt:
                                lab.interrupted = True
                            else:
                                lab.deadline = 0
                            self.assertTrue(killed.wait(5))
                child.kill.assert_called_once_with()

    def test_unmute_and_hung_read_kill_engine_that_ignores_sigterm(self):
        # No audio or VM. Block the caller as if adb start -W never returned.
        script = """
import signal
signal.signal(signal.SIGTERM, signal.SIG_IGN)
print("ready", flush=True)
signal.pause()
"""
        for hung in (False, True):
            with self.subTest(hung=hung), subprocess.Popen(
                    [sys.executable, "-c", script], stdout=subprocess.PIPE) as child:
                release = threading.Event()
                first = True

                def read():
                    nonlocal first
                    if first:
                        first = False
                        return True
                    if hung:
                        release.wait()
                    return False

                try:
                    self.assertEqual(child.stdout.readline(), b"ready\n")
                    error = RuntimeError if hung else ValueError
                    reason = "no fresh Mac mute reading" if hung else "unmuted"
                    with patch("audio.mac_output_muted", side_effect=read), self.assertRaisesRegex(error, reason):
                        with MuteGuard(AudioLab(Mock())) as guard:
                            guard.attach(child)
                            with guard.tone(Mock()):
                                started = time.monotonic()
                                status = child.wait(timeout=5)
                                elapsed = time.monotonic() - started
                    self.assertEqual(status, -signal.SIGKILL)
                    # Allow scheduler and waitpid overhead on shared runners.
                    self.assertLess(elapsed, (1.5 if hung else 0.5) + 1.0)
                finally:
                    release.set()
                    child.kill()


class SpeakerLogTests(unittest.TestCase):
    startup = "[vmm] sound: playback startup period-ms 21 drops no-queue 0 full 0 enqueue-error "

    def measure(self, shutdown="", *, boot="", late="", abnormal=False, damaged=False):
        @contextmanager
        def engine(root, returning, info, *, extra_env, on_start):
            self.env = extra_env
            info["image"] = {}
            Path(extra_env["AVO_VMM_OUTPUT_WAV"]).touch()
            self.log = (root / "engine.log").open("w")
            self.addCleanup(self.log.close)
            self.log.write("[vmm] recording speaker audio (AVO_VMM_MUTE=1) to speaker.wav\n" + boot)
            self.log.flush()
            child = Mock()
            on_start(child)
            yield child, None, None
            self.log.write(shutdown)
            self.log.flush()
            if abnormal:
                raise ValueError("Engine did not shut down normally (exit 7)")

        def analyse(path, events):
            if late:
                print(late, file=self.log, flush=True)
            if damaged:
                raise ValueError("Missing opening marker")
            return {"continuous_frames": 2880000}

        device = Mock(return_value="Success\nStatus: ok\nvolume is 15 in range [0..15]")
        with tempfile.TemporaryDirectory() as tmp, patch("audio.mac_output_muted", return_value=True), \
                patch("audio.private_adb", return_value=nullcontext((device, 5555))), \
                patch("audio.connect"), patch("audio.command", return_value="output-gain"), \
                patch("audio.time.monotonic_ns", side_effect=count(0, 80 * SECOND)), \
                patch("audio.analyse", side_effect=analyse) as self.analyse:
            self.lab = AudioLab(Mock(output=Path(tmp), bundle=Path(tmp)))
            self.lab.report["features"] = ["output-gain"]
            self.lab.engine = engine
            self.lab.alone = Mock()
            self.lab.measure_all()

    def test_timing_is_requested_but_optional(self):
        self.measure()
        self.assertEqual(self.env.get("AVO_VMM_SOUND_TIMING"), "1")
        self.assertEqual(self.lab.report["audio"]["continuous_frames"], 2880000)

    def test_only_explicit_rejections_since_the_tone_request_fail(self):
        for log in (self.startup + "0 other 1 drained -", "guest: " + self.startup + "1",
                    "[vmm] sound: playback caught up enqueue-error 2", self.startup + "3ms"):
            with self.subTest(log=log):
                self.measure(log, boot="Booting…\n" + self.startup + "2\n")
                self.assertIn("audio", self.lab.report)
        for message in ("output WAV failed", "no audio output on the Mac"):
            with self.assertRaisesRegex(ValueError, message):
                self.measure(boot=message + "\n")

    def test_duplicate_startups_cannot_hide_a_rejection_or_a_bad_recording(self):
        bad, good = self.startup + "12 other 0", self.startup + "0"
        with self.assertRaisesRegex(ValueError, "enqueue-error 12") as failure:
            self.measure("\n".join((good, bad, bad, good)), damaged=True)
        self.assertEqual(str(failure.exception).count(bad), 1)
        self.assertIn("Missing opening marker", str(failure.exception))
        self.assertNotIn("audio", self.lab.report)

    def test_late_rejection_prevents_a_success_report(self):
        for before, after in ((self.startup + "1", ""), ("", self.startup + "1"), (self.startup, "1 other 0")):
            with self.subTest(before=before):
                with self.assertRaisesRegex(ValueError, "enqueue-error 1"):
                    self.measure(before, late=after)
                self.assertNotIn("audio", self.lab.report)

    def test_abnormal_shutdown_takes_precedence(self):
        with self.assertRaisesRegex(ValueError, "did not shut down normally"):
            self.measure(self.startup + "1", abnormal=True)
        self.analyse.assert_not_called()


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

    def opening_capture(self):
        capture = Capture(self.path)
        # Limit copies to the fixture opening when trying several damaged periods.
        capture.channels = tuple(c[:5 * RATE] for c in capture.channels)
        return capture

    def test_marker_at_the_late_boundary(self):
        capture = self.opening_capture()
        marker = tone(1000, 2048)
        for elapsed in (108, 109):
            end = elapsed * (RATE // 1000)
            for channel in capture.channels:
                channel[RATE:RATE + end] = marker[:end]
            if elapsed == 108:
                self.assertEqual(opening(capture, SECOND)["marker_ms"], 108)
            else:
                with self.assertRaisesRegex(ValueError, "marker"):
                    opening(capture, SECOND)

    def test_worst_opening_measurements_in_either_channel_order(self):
        capture = self.opening_capture()
        left, right = capture.channels
        ms = RATE // 1000
        # At this gain the first nonzero marker sample rounds to exactly 256.
        left[RATE:RATE + 8 * ms] = array("h", [0]) * (8 * ms)
        left[:] = array("h", (round(0.96 * n) for n in left))
        right[RATE:3 * RATE] = tone(999.5, frames=2 * RATE)
        right[RATE:RATE + 100 * ms] = tone(999.5, 2048, 100 * ms)
        del right[3 * RATE:3 * RATE + 4 * ms]
        for channels in ((left, right), (right, left)):
            capture.channels = channels
            self.assertEqual(opening(capture, SECOND),
                             dict(start_ms=1002.667, marker_ms=92, opening_hz=999.5, gap_ms=496))

    def test_equidistant_markers_give_the_same_report_after_a_swap(self):
        capture = self.opening_capture()
        left, right = capture.channels
        ms = RATE // 1000
        left[RATE:RATE + 8 * ms] = array("h", [0]) * (8 * ms)
        right[RATE + 100 * ms:RATE + 108 * ms] = right[RATE:RATE + 8 * ms]
        result = opening(capture, SECOND)
        self.assertEqual(result["marker_ms"], 108)
        capture.channels = right, left
        self.assertEqual(opening(capture, SECOND), result)

    def test_gap_alignment_uses_the_last_audible_samples(self):
        ms = RATE // 1000
        # With staggered starts the first complete quiet windows are 6 ms
        # apart for the 2 ms case, but only 5 ms apart for the 8 ms case.
        cases = ((2 * ms, 3, 4), (5 * ms, 0, 0), (5 * ms + 1, 0, 0), (8 * ms, 0, 0))
        for skew, left_clip, right_clip in cases:
            with self.subTest(skew=skew):
                capture = self.opening_capture()
                left, right = capture.channels
                for channel, clip in ((left, left_clip), (right, right_clip)):
                    channel[RATE:RATE + clip * ms] = array("h", [0]) * (clip * ms)
                del left[3 * RATE - skew:3 * RATE]
                if skew <= 5 * ms:
                    self.assertEqual(opening(capture, SECOND)["gap_ms"], 500)
                else:
                    with self.assertRaisesRegex(ValueError, "gaps disagree"):
                        opening(capture, SECOND)

    def test_gap_duration_through_the_sweep_restart(self):
        ms = RATE // 1000
        for frames in (485 * ms - 1, 485 * ms, 510 * ms, 510 * ms + 1):
            with self.subTest(frames=frames):
                capture = self.opening_capture()
                for channel in capture.channels:
                    channel[3 * RATE:7 * RATE // 2] = array("h", [0]) * frames
                if 485 * ms <= frames <= 510 * ms:
                    self.assertEqual(opening(capture, SECOND)["gap_ms"], frames // ms)
                else:
                    with self.assertRaisesRegex(ValueError, "gap"):
                        opening(capture, SECOND)

    def test_silent_periods_at_the_gap_and_end_of_the_sweep(self):
        # The WAV has a second of lead-in before the opening tone.
        for at, error in ((2989, "gap lasted 511"), (3989, "silence after restart")):
            with self.subTest(at=at):
                capture = self.opening_capture()
                start = at * (RATE // 1000)
                for channel in capture.channels:
                    channel[start:start + 2 * 1024] = array("h", [0]) * (2 * 1024)
                with self.assertRaisesRegex(ValueError, error):
                    opening(capture, SECOND)

    def test_lost_marker_on_either_channel(self):
        for side in (0, 1):
            with self.subTest(side=side):
                capture = self.opening_capture()
                capture.channels[side][RATE:RATE + 1024] = array("h", [0]) * 1024
                with self.assertRaisesRegex(ValueError, "marker"):
                    opening(capture, SECOND)

    def test_missing_repeated_and_silent_opening_periods(self):
        for period in (2, 7, 53):
            for fault in ("missing", "repeat", "silent"):
                with self.subTest(period=period, fault=fault):
                    capture = self.opening_capture()
                    at = RATE + period * 1024
                    for signal in capture.channels:
                        if fault == "missing":
                            del signal[at:at + 1024]
                        elif fault == "repeat":
                            signal[at:at + 1024] = signal[at - 1024:at]
                        else:
                            signal[at:at + 1024] = array("h", [0]) * 1024
                    with self.assertRaises(ValueError):
                        opening(capture, SECOND)

    def test_opening_submission_interval(self):
        capture = self.opening_capture()
        # Keep the samples intact but delay every submission after the seventh.
        packet = next(i for i, frame in enumerate(capture.frames) if frame >= RATE + 7 * 1024)
        for i in range(packet, len(capture.times)):
            capture.times[i] += 150_000_000
        with self.assertRaisesRegex(ValueError, "100 ms"):
            opening(capture, SECOND)

    def test_one_recovery_cut_after_the_grace_period(self):
        for periods, clipped in ((28, 0), (29, 0), (29, 384)):
            with self.subTest(periods=periods, clipped=clipped):
                capture = self.opening_capture()
                for signal in capture.channels:
                    signal[RATE:RATE + clipped] = array("h", [0]) * clipped
                    del signal[RATE + 60 * 1024:RATE + (60 + periods) * 1024]
                result = opening(capture, SECOND)
                self.assertTrue(485 <= result["gap_ms"] <= 510)

    def test_early_repeated_or_one_sided_recovery(self):
        for fault in ("early", "twice", "right only", "too long", "staggered"):
            with self.subTest(fault=fault):
                capture = self.opening_capture()
                for side, signal in enumerate(capture.channels):
                    if fault == "early":
                        del signal[RATE + 55 * 1024:RATE + 63 * 1024]
                    elif fault == "twice":
                        del signal[RATE + 78 * 1024:RATE + 86 * 1024]
                        del signal[RATE + 60 * 1024:RATE + 68 * 1024]
                    elif fault == "staggered":
                        at = RATE + (60 + side) * 1024
                        del signal[at:at + 8 * 1024]
                    elif fault == "too long":
                        del signal[RATE + 60 * 1024:RATE + 90 * 1024]
                    elif side == 1:
                        # A whole number of cycles hides the phase change.
                        del signal[RATE + 60 * 1024:RATE + 87 * 1024]
                with self.assertRaises(ValueError):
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
