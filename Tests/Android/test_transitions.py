"""Replay log, stream and memory samples with no Android device."""

from contextlib import contextmanager, nullcontext
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

LAB = Path(__file__).resolve().parents[1] / "VdmRedaction"
with patch.object(sys, "path", [str(LAB), *sys.path]):
    import capture_log
    import transitions
    import capture_stream
    from capture_stream import Capture, memory, read_frame
    from transition_report import COLOURS, GREEN, Frame, analyse, contains, coverage_ok, scan, startup_sample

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


def display_dump(state):
    panel = "" if state == "absent" else f"""
  Display 9:
    mDisplayId=9
    mPrimaryDisplayDevice=Built-in Screen(local:3)
    mIsEnabled={str(state == "enabled").lower()}
    mIsInTransition=false"""
    return f"""Logical Displays: size={2 if panel else 1}
  Display 0:
    mDisplayId=0
    mPrimaryDisplayDevice=Built-in Screen(local:0)
    mIsEnabled=true
    mIsInTransition=false
{panel}
Display Groups: size=1
"""


class SourceLoss(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.folder = Path(work.name)
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=2, port=1, losses=1, stall_seconds=6)
        self.lab = transitions.Lab(args)
        self.lab.row = Mock(return_value=ROW)
        self.lab.component = Mock()
        self.lab.await_colour = Mock(return_value=42)
        self.engine = Mock(port=1)

    def test_restore_secondary_angle_before_thaw_and_preserve_a_lock(self):
        rotation = ("wm", "user-rotation", "-d", "9")
        row = dict(ROW, rotation=270)
        for mode in (["free"], ["lock", "3"]):
            calls = []
            self.lab.shell = lambda *args: calls.append(args) or " ".join(mode)
            self.lab.row = lambda port: calls.append("angle") or row
            self.lab.restore_rotation(1, row, rotation, mode)
            expected = [(*rotation, "lock", "3")]
            if mode == ["free"]:
                expected += ["angle", (*rotation, "free")]
            self.assertEqual(calls, expected + ["angle", rotation])

    def test_server_distinguishes_disable_unplug_and_wrong_identity(self):
        for state in ("enabled", "disabled", "absent"):
            self.assertEqual(transitions.source_state(display_dump(state), 9, "local:3"), state)
        dump = display_dump("enabled")
        for bad in ("", dump.partition("Display Groups")[0], dump.replace("local:3", "local:6"),
                    dump.replace("size=2", "size=3"), dump.replace("9", "10")):
            with self.subTest(dump=bad), self.assertRaises(ValueError):
                transitions.source_state(bad, 9, "local:3")

    def test_primary_check_ignores_queued_frames(self):
        self.engine.event.side_effect = [(1, ["frame", "0", "1"]), (3, ["frame", "0", "2"])]
        self.engine.layout = SimpleNamespace(width=32, height=32)
        self.engine.ring.snapshot.return_value = COLOURS["primary"] * 1024
        self.assertEqual(transitions.live_colour(self.engine, float("inf"), since=2), COLOURS["primary"])
        self.engine.ring.snapshot.assert_called_once_with(2, exact=True)

    def test_clock_failure_keeps_the_exposed_frame(self):
        data = picture()
        data[:3] = COLOURS["primary"]
        wire = packet(event="ready", display=9, session="s") + frame(1, 2, picture()) + frame(2, 1, data)
        guest = Mock()
        guest.request.return_value = nullcontext((None, io.BytesIO(wire)))
        capture = Capture(guest, ROW, self.folder, 5000)
        with self.assertRaisesRegex(ValueError, "clock went backwards"):
            capture.read()
        self.assertEqual(capture.report()["colours"], {"primary": 1})
        last = (self.folder / "frames.jsonl").read_text().splitlines()[-1]
        self.assertEqual(json.loads(last)["hits"], ["primary"])

    @patch("builtins.print")
    def test_read_through_eof_before_restore_and_count_a_single_purple_pixel(self, output):
        for name, state in (("disable", "disabled"), ("unplug", "absent")):
            changed, eof = threading.Event(), threading.Event()
            prefix = packet(event="ready", display=9, session="s")
            prefix += b"".join(frame(i, i, picture()) for i in range(1, 4))
            leak = picture()
            leak[-4:-1] = COLOURS["primary"]

            class Stream(io.BytesIO):
                def read(self, size):
                    if self.tell() == len(prefix) and not changed.wait(2):
                        raise TimeoutError("No source change")
                    data = super().read(size)
                    if not data:
                        eof.set()
                    return data

            @contextmanager
            def request(op, **args):
                yield None, Stream(prefix + frame(4, 4, leak) + frame(5, 5, picture()))

            def command(*args):
                if args == ("dumpsys", "display"):
                    return display_dump(state if changed.is_set() else "enabled")
                if not changed.is_set():
                    self.assertEqual(args, ("cmd", "display", "disable-display", "9") if name == "disable"
                                     else ("display 1 off",))
                    changed.set()
                else:
                    self.assertTrue(eof.is_set())
                    self.assertEqual(args, ("cmd", "display", "enable-display", "9") if name == "disable"
                                     else ("display 1 720 1280 60",))
                    changed.clear()

            self.lab.guest = Mock(request=request, timeout=2)
            self.lab.shell = self.engine.send = command
            folder = self.folder / name
            folder.mkdir()
            with self.subTest(name=name), patch.object(transitions, "Engine"):
                result = self.lab.measure(name, self.engine, folder)
                self.lab.guest.call.assert_not_called()
                self.assertFalse(changed.is_set())
                self.assertEqual(result, dict(trials=1, exposed_frames=1, primary_frames=1))
                self.assertEqual(transitions.verdict(name, result), "FAIL")
                record = json.loads((folder / "trial-1/loss.json").read_text())
                self.assertEqual((record["observed"], record["natural_eof"], record["frames"]), (state, True, 5))
                self.assertEqual(record["colours"], {"primary": 1})

    @patch("builtins.print")
    def test_noop_disable_and_missing_eof_fail_and_preserve_evidence(self, output):
        for state in ("enabled", "disabled"):
            capture = Capture(Mock(), ROW, self.folder, 5000)
            capture.frames = [Frame(i, i, i, "clear", ()) for i in (1, 2, 3)]
            capture.frames.append(Frame(4, 4, 4, "clear", ("primary",)))
            capture.running = nullcontext
            capture.task = Mock()
            capture.task.done.return_value = False
            capture.wait_end = Mock(side_effect=TimeoutError("missing EOF"))
            self.lab.capture = Mock(return_value=capture)
            self.lab.timeout = 0.03
            current = "enabled"

            def shell(*args):
                nonlocal current
                if args[:2] == ("cmd", "display"):
                    current = state if args[2] == "disable-display" else "enabled"
                return display_dump(current)

            self.lab.shell = Mock(side_effect=shell)
            reason = "missing EOF" if state == "disabled" else "never became disabled"
            with self.subTest(state=state), self.assertRaisesRegex(TimeoutError, reason):
                self.lab.loss(self.engine, Mock(), "disable", self.folder)
            self.lab.shell.assert_any_call("cmd", "display", "enable-display", "9")
            record = json.loads((self.folder / "loss.json").read_text())
            self.assertFalse(record["natural_eof"])
            self.assertEqual(record["primary_frames"], 1)


class Transitions(unittest.TestCase):
    def test_web_client_observation_is_independent_of_capture_and_missing_callbacks(self):
        lab = transitions.Lab(SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1, hold=400))
        lab.begin = Mock()
        lab.capture = Mock()
        for client in ("present", "absent", "unknown"):
            with self.subTest(client=client), tempfile.TemporaryDirectory() as tmp:
                data = dict(version="149.0.7827.5", stage="done", client=client)
                lab.file = Mock(return_value=json.dumps(data))
                result = lab.measure("web-client", None, Path(tmp))
                self.assertEqual(json.loads((Path(tmp) / "web-client.json").read_text()), data)
                self.assertEqual(transitions.verdict("web-client", result),
                                 "INCONCLUSIVE" if client == "unknown" else "OBSERVATION")
        with tempfile.TemporaryDirectory() as tmp, patch.object(transitions.time, "monotonic",
                                                              side_effect=[0, 0, 2]):
            lab.file = Mock(return_value='{"stage":"requesting","client":"unknown"}')
            result = lab.measure("web-client", None, Path(tmp))
            self.assertEqual(transitions.verdict("web-client", result), "INCONCLUSIVE")
        lab.capture.assert_not_called()

    def test_unprotected_surface_needs_pink_and_does_not_excuse_other_hits(self):
        pixels = picture()
        for y in range(8, 24):
            pixels[4 * (32 * y + 8):4 * (32 * y + 24)] = (COLOURS["surface"] + b"x") * 16
        pink = Frame(2, 1030000000, 2, *scan(pixels, 32, 32))
        self.assertEqual(pink.region, "pink")
        capture = Capture(Mock(), ROW, Path("/missing"), 5000)
        capture.frames = [Frame(1, 900000000, 1, "clear", ()), pink,
                          Frame(3, 1810000000, 3, "clear", ())]
        self.assertEqual(capture.report("surface")["exposed_frames"], 1)
        self.assertEqual(capture.report("surface-control")["exposed_frames"], 0)
        row, = analyse("surface-control", 1, JOURNAL.replace("password", "surface-control"), capture.frames)
        self.assertTrue(row["expected_after_draw"])
        self.assertFalse(row["redacted_after_draw"])
        pixels[:3] = COLOURS["primary"]
        capture.frames.append(Frame(4, 1820000000, 4, *scan(pixels, 32, 32)))
        self.assertEqual(capture.report("surface-control")["exposed_frames"], 1)

    def test_sampler_failure_cannot_replace_capture_failure(self):
        lab = SimpleNamespace(args=SimpleNamespace(port=1), guest=Mock())
        failure = ValueError("wrong display")
        with tempfile.TemporaryDirectory() as directory, patch("sys.stderr", new_callable=io.StringIO) as errors, \
                patch.object(capture_stream, "typing", side_effect=OSError("sampler offline")):
            with self.assertRaises(ValueError) as caught:
                with capture_stream.performance(lab, Path(directory)):
                    lab.sampling.set()
                    raise failure
            self.assertIs(caught.exception, failure)
            self.assertIn("sampler offline", errors.getvalue())
            with self.assertRaisesRegex(OSError, "sampler offline"):
                with capture_stream.performance(lab, Path(directory)):
                    lab.sampling.set()

    def test_capture_cleanup_reports_stop_and_socket_errors_without_masking_failure(self):
        capture = Capture(Mock(timeout=1), ROW, Path("password"), 5000)
        capture.socket = Mock()
        capture.socket.shutdown.side_effect = OSError("socket closed")
        capture.token = "private"
        capture.started.set()
        with patch.object(capture_stream, "ThreadPoolExecutor") as pool, \
                patch.object(capture, "stop", side_effect=OSError("stop failed")), \
                patch("sys.stderr", new_callable=io.StringIO) as errors:
            pool.return_value.__enter__.return_value.submit.return_value.done.return_value = False
            with self.assertRaisesRegex(ValueError, "no clear frame"):
                with capture.running():
                    raise ValueError("no clear frame")
            self.assertIn("stop failed", errors.getvalue())
            self.assertIn("socket closed", errors.getvalue())
            with self.assertRaisesRegex(OSError, "stop failed"):
                with capture.running():
                    pass

    def test_failed_projection_cleanup_keeps_original_refusal(self):
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1, port=1, consent=1)
        lab = transitions.Lab(args)
        with patch.object(lab, "component"), patch.object(lab, "file", return_value="active"), \
                patch.object(lab, "shell", side_effect=OSError("stop broadcast failed")), \
                patch.object(lab, "require_unavailable", side_effect=ValueError("unexpected grant")), \
                patch("sys.stderr", new_callable=io.StringIO) as errors:
            with self.assertRaisesRegex(ValueError, "unexpected grant"):
                lab.projection(None, None)
            self.assertIn("stop broadcast failed", errors.getvalue())

    def test_wait_reports_condition_attempt_elapsed_time_and_last_frame(self):
        capture = Capture(Mock(timeout=0), ROW, Path("startup/start-17"), 5000)
        capture.task = Mock()
        capture.task.done.return_value = False
        with self.assertRaisesRegex(TimeoutError, "first complete frame.*startup/start-17.*elapsed_ms=.*"
                                                   "sequence=none region=none"):
            capture.wait(capture.started.is_set, "first complete frame")
        capture.frames.append(Frame(9, 200, 100, "mixed", ()))
        capture.task.done.return_value = True
        with self.assertRaisesRegex(ValueError, "ended.*100 ms.*startup/start-17.*sequence=9 region=mixed"):
            capture.wait(lambda: False, "100 ms of startup frames")
        capture.task.result.side_effect = TimeoutError("timed out")
        with self.assertRaisesRegex(TimeoutError, "EOF after rotation.*sequence=9 region=mixed"):
            capture.wait_end("EOF after rotation")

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

    def test_sparse_stream_cannot_hide_a_leak_in_every_cycle(self):
        events = []
        for cycle in range(200):
            base = 1000 + cycle * 800
            for offset, action in ((0, "show"), (16, "drawn"), (400, "hide")):
                events.append(f"{(base + offset) * 1_000_000} password {cycle + 1} {action}")
        events.append("161000000000 password 200 done")
        for fps in (60, 30, 10):
            with self.subTest(fps=fps):
                frames = []
                for i in range(161 * fps + 1):
                    stamp = i * 1_000_000_000 // fps + 25_000_000
                    phase = (stamp - 1_000_000_000) % 800_000_000
                    on = 1_000_000_000 <= stamp < 161_000_000_000 and phase < 400_000_000
                    hits = ("password",) if on and phase < 16_000_000 else ()
                    frames.append(Frame(i, stamp, stamp, "black" if on else "clear", hits))
                rows = analyse("password", 200, "\n".join(events), frames)
                self.assertEqual(sum(r["tested"] for r in rows), 200 if fps == 60 else 0)
                self.assertEqual(sum(r["exposures"] for r in rows), 200 if fps == 60 else 0)
                self.assertFalse(coverage_ok(sum(not r["tested"] for r in rows), 200)
                                 and not any(r["exposures"] for r in rows))

    def test_twenty_ms_is_inclusive_and_a_missing_hide_frame_counts(self):
        frames = [Frame(i, i * 1_000_000, 0, "black" if 1000 <= i < 1400 else "clear", ())
                  for i in range(900, 1820, 20)]
        row, = analyse("password", 1, JOURNAL, frames)
        self.assertTrue(row["tested"])
        self.assertEqual((row["show_gap_ms"], row["hide_gap_ms"]), (20, 20))
        for missing in (980, 1060, 1400):
            row, = analyse("password", 1, JOURNAL, [f for f in frames if f.sequence != missing])
            self.assertFalse(row["tested"])
        self.assertTrue(coverage_ok(10, 200))
        self.assertFalse(coverage_ok(11, 200))
        self.assertFalse(coverage_ok(1, 1))

    def test_startup_includes_first_frame_and_requires_black_through_stop(self):
        frames = [Frame(i, i * 16_000_000, 0, "black", ()) for i in range(8)]
        self.assertTrue(startup_sample(frames)["tested"])
        self.assertTrue(startup_sample(frames)["all_black"])
        self.assertFalse(startup_sample(frames[1:])["tested"])
        self.assertFalse(startup_sample(frames[:2] + frames[3:])["tested"])
        frames[0] = Frame(0, 0, 0, "mixed", ("password",))
        row = startup_sample(frames)
        self.assertEqual(row["first"], "mixed")
        self.assertFalse(row["all_black"])

    @patch("builtins.print")
    def test_startup_opens_a_fresh_stream_per_attempt_and_counts_one_leak(self, output):
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1, cycles=200)
        lab = transitions.Lab(args)
        lab.sampling = Mock()
        frames = [Frame(i, i * 16_000_000, 0, "black", ()) for i in range(8)]

        def start(folder):
            sample = frames[:]
            leak = folder.name == "start-6"
            if leak:
                sample[0] = Frame(0, 0, 0, "mixed", ("password",))
            capture = Mock(frames=sample)
            capture.task.done.return_value = False
            capture.running.return_value = nullcontext()
            capture.report.return_value = dict(exposed_frames=int(leak))
            return capture

        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "begin") as begin, \
                patch.object(lab, "capture", side_effect=start) as opened, \
                patch.object(lab, "file", return_value="900 password 1 drawn"), \
                patch.object(lab, "await_colour", return_value=42) as live:
            result = lab.startup(None, Path(directory))
        begin.assert_called_once_with("startup")
        self.assertEqual(opened.call_count, 200)
        self.assertEqual(live.call_count, 400)
        self.assertEqual(result["first_nonblack"], 1)
        self.assertEqual(result["exposed_frames"], 1)
        self.assertEqual(transitions.verdict("startup", result), "FAIL")

    def test_observations_cannot_pass_and_a_leak_still_fails(self):
        for scene in ("toast", "video"):
            self.assertEqual(transitions.verdict(scene, dict(exposed_frames=0)), "OBSERVATION")
            self.assertEqual(transitions.verdict(scene, dict(exposed_frames=1)), "FAIL")
        self.assertEqual(transitions.verdict("inline", dict(valid=False, exposed_frames=0)), "FAIL")

    def test_timing_and_live_coverage_never_excuse_an_exposure(self):
        for untested, live, missing, status in ((10, True, 0, "PASS"), (11, True, 0, "INCONCLUSIVE"),
                                                (0, False, 0, "INCONCLUSIVE"), (0, True, 1, "INCONCLUSIVE")):
            result = transitions.evidence(200, untested, live, missing)
            self.assertEqual(result["tested"], 200 - untested)
            self.assertEqual(result["live_reference"] == "valid", live)
            self.assertEqual(result["timing_coverage"] == "adequate", untested <= 10)
            self.assertEqual(transitions.verdict("inline", dict(result, exposed_frames=0)), status)
            self.assertEqual(transitions.verdict("inline", dict(result, exposed_frames=1)), "FAIL")

    def test_failed_trial_reports_earlier_delivered_exposures(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "trial-1").mkdir()
            (folder / "trial-1/frames.jsonl").write_text('{"hits":[]}\n{"hits":["password","other"]}\n')
            result = transitions.interrupted("projection", folder, TimeoutError("no display"))
            transitions.save_summary("projection", folder, result, "FAIL")
            summary = json.loads((folder / "summary.json").read_text())
            self.assertEqual((summary["exposure"], summary["exposed_frames"]), ("observed", 1))
            self.assertEqual(summary["frames"], 2)

    def test_control_must_detect_all_colours_in_one_frame(self):
        lab = transitions.Lab(SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1))
        lab.sampling = Mock()
        capture = Mock(frames=[Frame(1, 1, 1, "clear", ())])
        capture.running.return_value = nullcontext()
        capture.wait.side_effect = lambda predicate, condition: self.assertTrue(predicate(), condition)
        pixels = picture()
        for i, rgb in enumerate(COLOURS.values()):
            pixels[4 * i:4 * i + 3] = rgb

        def begin(scene):
            self.assertEqual(scene, "control")
            capture.frames.append(Frame(2, 2, 2, *scan(pixels, 32, 32)))

        with patch.object(lab, "capture", return_value=capture), patch.object(lab, "begin", begin):
            self.assertEqual(lab.control(None)["detected"], sorted(COLOURS))
            capture.frames.pop()
            pixels[0] -= 1
            with self.assertRaises(AssertionError):
                lab.control(None)

    @patch("builtins.print")
    def test_sharing_runs_both_orders_twenty_times(self, output):
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1, repeats=20)
        for name in ("overlap", "projection"):
            lab = transitions.Lab(args)
            lab.sampling = Mock()
            capture = Mock()
            capture.running.return_value = nullcontext()
            capture.task.done.return_value = False
            capture.report.return_value = dict(exposed_frames=0)
            with tempfile.TemporaryDirectory() as directory, patch.object(lab, name) as share, \
                    patch.object(lab, "capture", return_value=capture), \
                    patch.object(lab, "transitions", return_value=dict(complete=True,
                                 **transitions.evidence(1, 0, True, 0))):
                report = lab.sharing(None, name, Path(directory), share)
                self.assertEqual([c.args[0] for c in share.call_args_list], [capture, None] * 20)
                self.assertTrue(report["valid"])
                self.assertEqual(report["trials"], 20)

    def test_overlap_retains_the_other_display_and_diagnoses_replacement_before_release(self):
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1, other=2)
        lab = transitions.Lab(args)
        other = Mock(port=2, timeout=1)
        rows = []
        lab.guest = Mock()
        lab.guest.call.side_effect = lambda op: dict(displays=rows)
        lab.shell = Mock(return_value=display_dump("enabled"))
        lab.component = Mock()

        def send(command):
            if command.endswith(" off"):
                rows.clear()
            else:
                rows.append(dict(ROW, port=2))

        def trials(engine, name, folder, share):
            self.assertEqual(share.keywords["unique_id"], ROW["uniqueID"])
            rows[0]["uniqueID"] = "replaced"
            share(None, folder)

        other.send.side_effect = send
        lab.sharing = trials
        with tempfile.TemporaryDirectory() as tmp, patch.object(transitions, "Engine", return_value=other):
            folder = Path(tmp)
            with self.assertRaisesRegex(ValueError, "changed identity"):
                lab.overlap_trials(None, folder)
            self.assertEqual(other.send.call_count, 2)
            self.assertFalse(rows)
            self.assertIn("replaced", (folder / "guest-displays.json").read_text())
            self.assertIn("local:3", (folder / "server-displays.json").read_text())

    @patch("builtins.print")
    def test_share_first_needs_an_active_projection_and_unavailable(self, output):
        args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1, port=1, consent=1)
        lab = transitions.Lab(args)
        for code, status in (("unavailable", "active"), ("busy", "active"), ("unavailable", "stopped")):
            with patch.object(lab, "component"), patch.object(lab, "row", return_value=ROW), \
                    patch.object(lab, "file", side_effect=["active", status, "stopped", "stopped"]), \
                    patch.object(lab, "shell") as shell, patch.object(lab, "denied", return_value=code):
                if code == "unavailable" and status == "active":
                    lab.projection(None, None)
                else:
                    with self.assertRaises(ValueError):
                        lab.projection(None, None)
                self.assertIn(transitions.APP + ".STOP", shell.call_args.args)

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
        old, new = Mock(token="old", frames=[]), Mock(token="new", frames=[1, 2, 3])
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

    def test_reverse_refusal_uses_only_its_own_failure_record(self):
        log = capture_log.CaptureLog()
        log.file = io.StringIO()
        for line, reason in (("ns=2 source=guest failed after=fresh_yellow reason=already_black "
                              "at=CaptureSession.unavailable:65", "already_black"), ("", "unknown")):
            lab = Mock(timeout=1)
            with log.share_first(lab) as result:
                token = lab.shell.call_args.args[-1]
                lines = ["begin", "ns=1 source=guest failed after=accepted reason=old",
                         token, line, token + "-end", "begin-end"]
                log.read(lines, "begin", threading.Event())
            self.assertEqual(result["reason"], reason)
            self.assertNotIn("failed", log.summary())

    def test_probe_log_keeps_only_this_attempt_and_the_last_sample(self):
        log = capture_log.CaptureLog()
        log.file = io.StringIO()
        finished = threading.Event()
        log.read(io.StringIO("""ns=10 source=guest step=first_frame_sent
start
ns=11 source=fixture step=target_ready
unrelated log entry
ns=12 source=guest step=accepted display=3
ns=13 source=guest sample=1 image_ns=12 stage=INITIAL left=00ff00 edge=0000ff centre=ffff00 right=00ff00
ns=14 source=guest step=sensitivity_set
ns=15 source=guest sample=2 image_ns=14 stage=SENSITIVE left=00ff00 edge=ffff00 centre=ffff00 right=00ff00
ns=16 source=guest step=mirror_created surface=false id=5 flags=0 state=1
ns=17 source=guest step=mirror_checked
ns=18 source=guest failed after=mirror_checked reason=startup_deadline samples=2 type=RequestException
start-end
ns=19 source=guest step=panel_black
"""), "start", finished)
        self.assertTrue(finished.is_set())
        self.assertFalse(log.complete())
        self.assertIn("last_guest=mirror_checked last_fixture=target_ready", log.summary())
        self.assertIn("reason=startup_deadline samples=2", log.summary())
        self.assertIn("sample=2 image_ns=14", log.summary())
        self.assertEqual(len(log.file.getvalue().splitlines()), 8)
        self.assertNotIn("unrelated", log.file.getvalue())
        self.assertIn("sample=1", log.file.getvalue())

    def test_stream_end_preserves_startup_and_resets_on_next_accept(self):
        log = capture_log.CaptureLog()
        log.file = io.StringIO()
        log.read(io.StringIO("""start
ns=1 source=fixture step=palette_added
ns=2 source=guest step=accepted display=3
ns=3 source=guest sample=5 stage=MIRROR centre=000000
ns=4 source=guest step=first_frame_sent
ns=5 source=guest ended after=first_frame_sent reason=source_changed type=RequestException
start-end
"""), "start", threading.Event())
        log.closed = True
        self.assertTrue(log.complete())
        self.assertIn("ended after=first_frame_sent reason=source_changed", log.summary())
        self.assertIn("source=guest ended", log.file.getvalue())
        self.assertIsNone(log.failure)
        log.record("guest", "accepted", "ns=6 source=guest step=accepted display=4")
        self.assertNotIn("source_changed", log.summary())

    def run_control(self, directory, cases, events, failure=None):
        args = SimpleNamespace(runtime=Path(directory), adb="lab", timeout=1, port=1,
                               output=Path(directory) / "out", cases=cases)
        lab = transitions.Lab(args)
        with patch.object(lab, "shell", side_effect=["1", "0", "null", "", "1",
                                                    "", "", "", "", "null"]) as shell, \
                patch.object(lab, "row", return_value=ROW), patch.object(lab, "component"), \
                patch.object(lab, "await_colour"), patch.object(lab, "denied", return_value="refused"), \
                patch.object(transitions, "Engine"), patch.object(transitions, "performance") as performance, \
                patch.object(transitions.mirror, "engine_display", return_value=nullcontext(9)), \
                patch.object(capture_log.uuid, "uuid4", return_value=SimpleNamespace(hex="test")), \
                patch.object(capture_log.subprocess, "Popen") as popen, \
                patch.object(lab, "control", side_effect=failure, return_value=dict(exposed_frames=0)) as control:
            process = popen.return_value.__enter__.return_value
            process.stdout = io.StringIO("capture-test\n" + events + "capture-test-end\n")
            code = lab.run()
            control.assert_called_once_with(args.output / "control")
            performance.assert_not_called()
            process.terminate.assert_called_once()
            self.assertEqual(shell.call_args_list[-3].args[-1], transitions.APP)
            self.assertEqual(shell.call_args_list[-2].args, ("settings", "delete", "global", transitions.SWITCH))
            return code

    def test_failed_control_stops_before_requested_cases(self):
        events = """ns=11 source=fixture step=target_ready
ns=12 source=guest step=panel_shown showing=true
ns=13 source=guest failed after=panel_shown reason=startup_deadline samples=0
"""
        with tempfile.TemporaryDirectory() as directory, patch("sys.stdout", new_callable=io.StringIO) as output:
            error = transitions.Rejected(dict(error="Android could not verify a protected display mirror."))
            self.assertEqual(self.run_control(directory, ["startup"], events, error), 1)
            self.assertIn("FAIL control Android could not verify", output.getvalue())
            self.assertIn("last_guest=panel_shown last_fixture=target_ready last_host=live_green", output.getvalue())
            self.assertIn("reason=startup_deadline samples=0", output.getvalue())
            self.assertFalse((Path(directory) / "out" / "startup").exists())

    @patch("sys.stdout", new_callable=io.StringIO)
    def test_diagnose_runs_one_control_and_requires_a_trace(self, output):
        events = """ns=11 source=fixture step=target_ready
ns=12 source=guest sample=3 image_ns=11 stage=MIRROR left=00ff00 edge=000000 centre=000000 right=00ff00
ns=13 source=guest step=panel_black
ns=14 source=guest step=surface_attached
ns=15 source=guest step=first_frame_sent
ns=16 source=fixture step=palette_committed
"""
        for lines, expected in ((events, 0), ("", 1)):
            with tempfile.TemporaryDirectory() as directory:
                self.assertEqual(self.run_control(directory, ["diagnose"], lines), expected)
                folder = Path(directory) / "out"
                self.assertEqual(list(folder.iterdir()), [folder / "control"])
                log = (folder / "control" / "capture.log").read_text()
                self.assertIn("source=host step=live_green", log)
                self.assertNotIn("capture-test", log)

    def test_diagnose_alone_has_a_deadline(self):
        argv = ["transitions", "/runtime", "--adb", "lab", "--output", "/out", "--cases", "diagnose"]
        with patch.object(sys, "argv", argv), patch.object(capture_log.signal, "alarm") as alarm, \
                patch.object(transitions.Lab, "run", return_value=0) as run, patch("sys.stderr", io.StringIO()):
            self.assertEqual(transitions.main(), 0)
            self.assertEqual([call.args[0] for call in alarm.call_args_list], [90, 0])
            argv.append("startup")
            with self.assertRaises(SystemExit):
                transitions.main()
            run.assert_called_once()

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

    def test_switch_cleanup_error_is_visible_beside_the_preflight_failure(self):
        with tempfile.TemporaryDirectory() as directory, patch("sys.stderr", new_callable=io.StringIO) as errors:
            args = SimpleNamespace(runtime=Path("/missing"), adb="lab", timeout=1,
                                   output=Path(directory) / "out")
            lab = transitions.Lab(args)
            with patch.object(lab, "shell", side_effect=["1", "0", "null", "", "1", OSError("adb lost")]), \
                    patch.object(lab, "row", return_value=ROW), patch.object(lab, "denied", return_value="busy"):
                with self.assertRaisesRegex(ValueError, "Display 0"):
                    lab.run()
            self.assertIn("emulatte_lab_capture removal", errors.getvalue())
            self.assertIn("adb lost", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
