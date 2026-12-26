"""Replay log, stream and memory samples with no Android device."""

from contextlib import contextmanager, nullcontext
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

LAB = Path(__file__).resolve().parents[1] / "VdmRedaction"
with patch.object(sys, "path", [str(LAB), *sys.path]):
    import transitions
    from capture_stream import Capture, memory, read_frame
    from transition_report import COLOURS, GREEN, Frame, analyse, contains, scan

JOURNAL = """1000000000 password 1 show
1020000000 password 1 drawn
1400000000 password 1 hide
1800000000 password 1 done
"""
ROW = dict(id=9, uniqueID="local:3", width=32, height=32, rotation=0)


def picture(black=False):
    pixels = bytearray((GREEN + b"\x17") * 1024)
    if black:
        for y in range(8, 24):
            pixels[4 * (y * 32 + 8):4 * (y * 32 + 24)] = b"\0\0\0\xff" * 16
    return pixels


def packet(**fields):
    data = json.dumps(dict(v=1, ok=True, **fields)).encode()
    return struct.pack(">I", len(data)) + data


def frame(sequence, stamp, pixels):
    return packet(event="FRAME", sequence=sequence, timestampNs=stamp, width=32, height=32,
                  format="RGBX8888", bytes=len(pixels)) + pixels


def trace():
    leak = picture()
    leak[-4:-1] = COLOURS["password"]
    samples = [(980, picture()), (1010, leak), (1040, picture(True)),
               (1420, picture()), (1810, picture())]
    return b"".join(frame(i, ms * 1_000_000, data) for i, (ms, data) in enumerate(samples, 1))


class Transitions(unittest.TestCase):
    def test_single_exposed_pixel_including_edges_and_alpha(self):
        for name, colour in COLOURS.items():
            data = picture(True)
            data[-4:-1] = colour
            self.assertEqual(scan(data, 32, 32), ("black", (name,)))
            self.assertFalse(contains(b"x" + colour, colour))
        self.assertEqual(scan(bytes(4096), 32, 32), ("missing", ()))
        self.assertEqual(scan(picture(), 32, 32), ("clear", ()))
        bad = picture(True)
        bad[4 * (32 * 16 + 15)] = 1
        self.assertEqual(scan(bad, 32, 32)[0], "mixed")

    def test_guest_stream_and_log_latency(self):
        class Guest:
            timeout = 2

            @contextmanager
            def request(self, op, **args):
                yield None, io.BytesIO(packet(event="ready", display=9, session="s") + trace())

            def call(self, op, **args):
                pass

        with tempfile.TemporaryDirectory() as directory:
            capture = Capture(Guest(), ROW, Path(directory), 5000)
            with capture.running():
                capture.task.result()
            self.assertEqual(capture.report()["exposed_frames"], 1)
            self.assertEqual(len((Path(directory) / "frames.jsonl").read_text().splitlines()), 5)
        row, = analyse("password", 1, JOURNAL, capture.frames)
        self.assertEqual((row["first_black_ms"], row["exposures"]), (40, 1))
        self.assertTrue(row["redacted_after_draw"] and row["cleared"])
        row, = analyse("password", 1, JOURNAL.replace("1020000000 password 1 drawn\n", ""), capture.frames)
        self.assertFalse(row["redacted_after_draw"])
        with self.assertRaisesRegex(ValueError, "bracket"):
            analyse("password", 1, JOURNAL, capture.frames[:-1])
        with self.assertRaisesRegex(ValueError, "nonmonotonic"):
            analyse("password", 1, JOURNAL, capture.frames[::-1])

    def test_interrupted_header_and_partial_payload(self):
        data = frame(1, 900, picture())
        for cut in (1, 10, len(data) - 1):
            with self.assertRaises(EOFError):
                read_frame(io.BytesIO(data[:cut]), 1, (32, 32))
        self.assertIsNone(read_frame(io.BytesIO(), 1, (32, 32)))
        for seq, dims in ((2, (32, 32)), (1, (32, 40))):
            with self.assertRaises(ValueError):
                read_frame(io.BytesIO(data), seq, dims)

    def test_lock_must_interrupt_the_paused_frame(self):
        lab = transitions.Lab(SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1))
        capture = Mock(request=dict(display=9, uniqueID="local:3", durationMs=5000),
                       frames=[1, 2, 3], partial="pixels 8192/3686400")
        with patch.object(lab, "shell") as shell, patch.object(lab, "denied", return_value="locked"):
            lab.pause_reader(capture, True)
            shell.assert_called_once_with("input", "keyevent", "KEYCODE_SLEEP")
            capture.frames.append(4)
            with self.assertRaisesRegex(ValueError, "Frame four completed"):
                lab.pause_reader(capture, True)

    def test_stale_stop_does_not_end_successor(self):
        old, new = Mock(token="old"), Mock(token="new", frames=[1, 2, 3])
        old.running.return_value = new.running.return_value = nullcontext()
        new.task.done.return_value = False
        new.report.return_value = {"frames": 6}
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1)
        lab = transitions.Lab(args)
        lab.sampling = Mock()
        with patch.object(lab, "capture", side_effect=[old, new]):
            self.assertEqual(lab.check("stale", None, Path("/missing")), {"frames": 6})
        self.assertEqual(old.stop.call_count, 1)
        self.assertEqual(new.wait.call_count, 3)

    def test_throughput_uses_complete_payload_intervals(self):
        guest = Mock()
        row = dict(ROW, width=720, height=1280)
        capture = Capture(guest, row, Path("/unused"), 10_000)
        capture.frames = [Frame(i, i * 30_000_000, i * 40_000_000, "clear", ()) for i in (1, 2, 3)]
        stats = capture.report()
        self.assertEqual(stats["fps"], 25)
        self.assertEqual(stats["mb_s"], 92.16)
        self.assertEqual(stats["payload_bytes"], 11_059_200)
        self.assertEqual(stats["largest_gap_ms"], 30)
        capture.token = "current"
        capture.stop()
        guest.call.assert_called_once_with("capture.stop", display=9, session="current")

    def test_short_reader_stall_resumes(self):
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1, stall_seconds=0.25)
        lab = transitions.Lab(args)
        capture = Mock(frames=list(range(6)))
        capture.task.done.return_value = False
        with patch("time.sleep") as delay:
            lab.pause_reader(capture, False)
        delay.assert_called_once_with(0.25)
        capture.resume.set.assert_called_once()
        self.assertTrue(capture.wait.call_args.args[0]())

    def test_memory(self):
        self.assertEqual(memory("TOTAL PSS:    42,323         TOTAL RSS: 103544"), 42323)
        with self.assertRaises(ValueError):
            memory("No process found")

    def test_switch_removed_on_preflight_failure(self):
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1,
                               port=1, output=None)
        with tempfile.TemporaryDirectory() as directory:
            args.output = Path(directory) / "out"
            lab = transitions.Lab(args)
            with patch.object(lab, "shell", side_effect=["1", "0", "null", "", "1", "", "null"]) as shell, \
                    patch.object(lab, "row", return_value=ROW), patch.object(lab, "denied", return_value="busy"):
                with self.assertRaisesRegex(ValueError, "Display 0"):
                    lab.run()
            self.assertEqual(shell.call_args_list[-2].args, ("settings", "delete", "global", transitions.SWITCH))


if __name__ == "__main__":
    unittest.main()
