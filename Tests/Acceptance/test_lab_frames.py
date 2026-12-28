from argparse import Namespace
from contextlib import contextmanager
import json
from pathlib import Path
import socket
import threading
import unittest
from unittest.mock import Mock, patch, PropertyMock

from frames import Layout, PAGE
from lab_frames import TapFrames, TypingFrames, cells, prefix

TOKEN = 0x81005d
BOUNDS = [20, 50, 680, 100]
LAYOUT = b"frames 3 19 720 1280 2880 1 shm:/test ring\n"
START = b"ok\n" + LAYOUT + b"frame 3 1\n"
SENT = [n * 100_000_000 for n in range(1, 11)]


def marker(length, token=TOKEN, tag=0xb6):
    word = bytes([tag]) + token.to_bytes(3, "big") + bytes([length * 16 + 15 - length])
    return [b"\xff" * 4 if byte & (1 << bit) else b"\0\0\0\xff"
            for byte in word for bit in reversed(range(8))]


def tap(n, token=TOKEN):
    return marker(n, token, 0xd2)


class Centres:
    """Make any read outside the marker fail, including a whole-frame copy."""

    def __init__(self, layout, slots, centre):
        x, y = centre
        self.pixels = {}
        for slot, colours in slots.items():
            start = PAGE + slot * layout.slot_size + (y * 720 + x) * 4
            for i, colour in enumerate(colours):
                self.pixels[start + i * 16] = colour

    def __getitem__(self, key):
        if key.stop != key.start + 4:
            raise AssertionError("Expected one pixel")
        return self.pixels[key.start]


class FrameTestCase(unittest.TestCase):
    def setUp(self):
        self.args = Namespace(runtime=Path("test"), port=3, display=24, timeout=2)

    @contextmanager
    def probe(self, slots, sequences, before=START, times=None, eof=False):
        client, peer = socket.socketpair()
        layout = Layout.parse(LAYOUT.decode().rstrip().split(" ", 7))
        ring = Mock(layout=layout, data=Centres(layout, slots, self.centre))
        type(ring).sequence = PropertyMock(side_effect=sequences)
        clock = Mock(return_value=0)
        if times is not None:
            clock.side_effect = (ms * 1_000_000 for ms in times)

        def connect(stack, path, timeout):
            self.assertEqual((path, timeout), (Path("test/control.sock"), self.args.timeout))
            return stack.enter_context(client)

        with client, peer, patch("lab_frames.connect", connect), patch("lab_frames.time", monotonic_ns=clock), \
                patch("lab_frames.Ring", return_value=ring) as opened:
            peer.settimeout(self.args.timeout)
            peer.sendall(before)
            if eof:
                peer.shutdown(socket.SHUT_WR)
            try:
                with self.reader() as probe:
                    self.assertEqual(peer.recv(100), getattr(self, "subscribe", b"subscribe 3\n"))
                    yield probe, peer
            finally:
                self.assertEqual(client.fileno(), -1)
                if opened.called:
                    opened.assert_called_once_with(layout)
                    ring.close.assert_called_once_with()


class TypingFrameTests(FrameTestCase):
    centre = (514, 60)

    def reader(self):
        return TypingFrames(self.args, BOUNDS, TOKEN)

    def test_prefix_only_decodes_the_typing_tag(self):
        payload = f"{TOKEN:024b}00111100"
        self.assertEqual(prefix("10110110" + payload, TOKEN), 3)
        self.assertIsNone(prefix("11010010" + payload, TOKEN))

    def test_times_first_exact_event_even_if_a_newer_slot_is_available(self):
        before = b"frames 9 7 100 100 400 0 shm:/other\n" + LAYOUT + b"frame 3 20\nok\n"
        slots = {2: marker(0), 0: marker(3), 1: marker(10)}
        with self.probe(slots, [20, 20, 22, 22, 24, 24, 25, 25], before,
                        [0, 0, 1, 2, 3, 4, 5, 305, 410, 1037]) as (probe, peer):
            peer.sendall(b"frame 9 4\nframes-off 9\ngpu active\nframe 3 21\nframe 3 24\nframe 3 25\n")
            self.assertTrue(probe.done.wait(self.args.timeout))  # Independent of finish.
            result = json.loads(json.dumps(probe.finish(SENT), allow_nan=False))
        self.assertEqual(result, dict(port=3, display=24, generation=19, final_ms=37, change_gap_ms=[732],
                                      prefix_ms=[None, None, 5] + [None] * 6 + [37], sequence_gaps=2,
                                      overtaken=0, repeated=1, skipped=[1, 2, 4, 5, 6, 7, 8, 9]))

    def test_overtaken_before_and_during_sampling_never_time_the_newer_picture(self):
        slots = {1: marker(0), 0: marker(10)}
        times = [0, 0, 1, 200, 300, 400, 1055]
        with self.probe(slots, [1, 1, 4, 4, 5, 5, 5, 6, 6], times=times) as (probe, peer):
            peer.sendall(b"frame 3 2\nframe 3 3\nframe 3 4\nframe 3 6\n")
            row = probe.finish(SENT)
        self.assertEqual(row["prefix_ms"], [None] * 9 + [55])
        self.assertEqual((row["overtaken"], row["sequence_gaps"], row["repeated"]), (2, 1, 1))

    def test_empty_session_and_reply_are_both_required(self):
        for before, pixels in ((START, [b"\xff" * 4] * 40), (LAYOUT + b"frame 3 1\n", marker(0))):
            with self.subTest(before=before), self.assertRaises(ConnectionError), \
                    self.probe({1: pixels}, [1, 1], before, eof=True):
                self.fail("Started typing without an acknowledged baseline")

    def test_rejects_a_stale_or_nonempty_baseline(self):
        for pixels in (marker(0, TOKEN + 1), marker(1)):
            with self.assertRaises(ValueError), self.probe({1: pixels}, [1, 1], eof=True):
                self.fail("Accepted the wrong baseline")

    def test_invalid_marker_must_not_be_replaced_by_a_later_good_frame(self):
        corrupt = marker(1)
        corrupt[-1] = corrupt[-2]
        for bad in (marker(1, TOKEN + 1), marker(11), marker(15), corrupt,
                    marker(1)[:-1] + [b"\xff\xff\xff\0"], marker(1)[:-1] + [b"\x80" * 4]):
            slots = {1: marker(0), 2: bad, 0: marker(10)}
            with self.subTest(bad=bad), self.probe(slots, [1, 1, 2, 2, 3, 3],
                                                   times=[0, 0, 1, 500, 1100]) as (probe, peer):
                peer.sendall(b"frame 3 2\nframe 3 3\n")
                with self.assertRaises(ValueError):
                    probe.finish(SENT)

    def test_unsent_and_regressing_prefixes(self):
        for length, message in ((10, "unsent"), (1, "regressed")):
            slots = {1: marker(0), 2: marker(2), 0: marker(length)}
            with self.subTest(length=length), self.probe(slots, [1, 1, 2, 2, 3, 3],
                                                         times=[0, 0, 1, 199, 1100]) as (probe, peer):
                peer.sendall(b"frame 3 2\nframe 3 3\n")
                with self.assertRaisesRegex(ValueError, message):
                    probe.finish(SENT)

    def test_rejects_invalid_control_streams_and_sizes(self):
        for before in (b"error unsupported\n", b"ok\nok\n", b"frame 3 2\n", b"frame 16 1\n",
                       LAYOUT.replace(b"frames 3", b"frames 0_3"),
                       b"frames 3\n", LAYOUT.replace(b"1280", b"720"), LAYOUT + b"frame 3 1",
                       LAYOUT + b"frame 3 0\n", LAYOUT + b"frame 3 1_0\n",
                       LAYOUT + b"frame 3 18446744073709551616\n"):
            with self.subTest(before=before), self.assertRaises(ValueError), \
                    self.probe({}, [], before, eof=True):
                self.fail("Accepted a broken subscription")

    def test_rejects_replacement_disconnect_and_stale_sequences(self):
        for line in (LAYOUT.replace(b"19", b"20"), b"frames-off 3\n", b"frame 3 1\n", b"frame 3 9\n"):
            with self.subTest(line=line), self.probe({1: marker(0)}, [1, 1, 8]) as (probe, peer):
                peer.sendall(line)
                with self.assertRaises(ValueError):
                    probe.finish(SENT)

    def test_requires_the_final_marker_and_stops_a_blocked_reader(self):
        with self.probe({1: marker(0)}, [1, 1]) as (probe, peer):
            for sent in (SENT[:-1], SENT[::-1], [True] + SENT[1:]):
                with self.assertRaises(ValueError):
                    probe.finish(sent)
            self.args.timeout = 0
            with self.assertRaisesRegex(TimeoutError, "final typing marker"):
                probe.finish(SENT)

    def test_checks_session_and_geometry_before_connecting(self):
        for port in (0, 16, True, "3 4"):
            with self.assertRaises(ValueError):
                TypingFrames(Namespace(port=port, display=24), BOUNDS, TOKEN)
        for token in (0, True, -1, 1 << 24):
            with self.assertRaises(ValueError):
                TypingFrames(self.args, BOUNDS, token)
        for bounds in ([0, 0, 167, 20], [0, 0, 200, 11], [0, 0, 721, 50], [0, 1270, 720, 1290], [True] * 4):
            with self.assertRaises(ValueError):
                TypingFrames(self.args, bounds, TOKEN)


class TapFrameTests(FrameTestCase):
    centre = (282, 482)

    def reader(self):
        return TapFrames(self.args, TOKEN, getattr(self, "background", ()))

    def test_only_counts_background_events_between_marked_responses(self):
        self.background = (2, 5)
        self.subscribe = b"subscribe 3 2 5\n"
        before = LAYOUT.replace(b"3 19", b"2 19") + b"frame 2 1\n" + START
        before += LAYOUT.replace(b"3 19", b"5 19") + b"frame 5 10\n"
        for stalled in (False, True):
            sequences = [n for i in range(1, 12) for n in (i, i)]
            times = list(range(len(before.splitlines())))
            for n in range(1, 11):
                times.append(100 * n - 1)
                if n == 2:
                    times += [201, 202] if stalled else [201, 202, 203]
                times.append(100 * n + 4)
            with self.subTest(stalled=stalled), self.probe({1: tap(0)}, sequences, before, times) as (probe, peer):
                for n, sent in enumerate(SENT, 1):
                    probe.ring.data = Centres(probe.ring.layout, {(n + 1) % 3: tap(n)}, self.centre)
                    probe.arm(n)
                    line = b""
                    if n == 2:
                        line += b"frame 2 2\nframe 2 7\n"
                        if not stalled:
                            line += b"frame 5 11\n"
                    peer.sendall(line + f"frame 3 {n + 1}\n".encode())
                    probe.wait(n, sent)
                if stalled:
                    with self.assertRaisesRegex(ValueError, "stalled"):
                        probe.finish(SENT)
                else:
                    self.assertEqual(probe.finish(SENT)["background_frames"], {2: 2, 5: 1})

    def test_background_requires_fresh_frames_on_unchanged_panels(self):
        for ports in ((0,), (3,), (16,), (1, 1), (True,)):
            with self.assertRaises(ValueError):
                TapFrames(self.args, TOKEN, ports)
        self.background = (5,)
        layout = LAYOUT.replace(b"3 19", b"5 19")
        for events in (b"frame 5 2\n", layout + layout, layout + b"frames-off 5\n",
                       layout.replace(b"1280", b"1281"), layout + b"frame 5 0\n",
                       layout + b"frame 5 1\nframe 5 1\n"):
            with self.subTest(events=events), self.assertRaises(ValueError), \
                    self.probe({1: tap(0)}, [1, 1], events + START, eof=True):
                self.fail("Accepted a missing or changed background layout")
        with self.assertRaises(ConnectionError), self.probe({1: tap(0)}, [1, 1], START + layout, eof=True):
            self.fail("Accepted a background without a frame")

    def test_times_ten_changes_including_a_frame_before_wait(self):
        sequences, times = [1, 1], [0, 1, 2]
        sent = [t + 500_000 for t in SENT]
        for n in range(1, 11):
            sequences.extend([3 * n] * 4)
            times.extend([100 * n - 1, 100 * n, 101 * n])  # Arm, old count, new count.
        before = LAYOUT + b"frame 3 1\nok\n"
        with self.probe({1: tap(0)}, sequences, before, times) as (probe, peer):
            for n, up in enumerate(sent, 1):
                slots = {2: tap(n - 1), 0: tap(n)}
                probe.ring.data = Centres(probe.ring.layout, slots, self.centre)
                probe.arm(n)
                peer.sendall(f"frame 3 {3 * n - 1}\nframe 3 {3 * n}\n".encode())
                if n == 1:
                    with probe.changed:
                        self.assertTrue(probe.changed.wait_for(lambda: probe.last == 1, self.args.timeout))
                    with self.assertRaises(ValueError):
                        probe.arm(2)  # Still owe wait(1), even after seeing the frame.
                delay = probe.wait(n, up)
                self.assertIsInstance(delay, float)
                self.assertEqual(delay, n - 0.5)
            with self.assertRaises(ValueError):
                probe.arm(11)
            with self.assertRaises(ValueError):
                probe.finish(SENT)  # Different send times.
            row = json.loads(json.dumps(probe.finish(sent), allow_nan=False))
        self.assertEqual(row, dict(port=3, display=24, generation=19, final_ms=9.5,
                                   prefix_ms=[n - 0.5 for n in range(1, 11)], change_gap_ms=[101] * 9,
                                   sequence_gaps=9, overtaken=0, repeated=10, skipped=[]))

    def test_checks_session_and_requires_an_acknowledged_empty_tap_marker(self):
        for port, display, token in ((True, 24, TOKEN), (3, 0, TOKEN), (3, 24, True), (3, 24, 1 << 24)):
            with self.assertRaises(ValueError):
                TapFrames(Namespace(port=port, display=display), token)
        for before, pixels, error in ((START, marker(0), ConnectionError), (START, tap(1), ValueError),
                                      (START, tap(0, TOKEN + 1), ValueError),
                                      (LAYOUT + b"frame 3 1\n", tap(0), ConnectionError)):
            with self.subTest(before=before, error=error), self.assertRaises(error), \
                    self.probe({1: pixels}, [1, 1], before, eof=True):
                self.fail("Accepted a missing or invalid tap baseline")

    def test_requires_one_arm_and_one_wait_in_order(self):
        with self.assertRaises(ValueError):
            self.reader().arm(1)
        with self.probe({1: tap(0)}, [1, 1], times=[0, 0, 1, 90]) as (probe, peer):
            for n in (0, True, 2):
                with self.assertRaises(ValueError):
                    probe.arm(n)
            with self.assertRaises(ValueError):
                probe.wait(1, SENT[0])
            probe.arm(1)
            for n in (1, 2):
                with self.assertRaises(ValueError):
                    probe.arm(n)
            for n, sent in ((2, SENT[0]), (True, SENT[0]), (1, True), (1, 89_000_000)):
                with self.assertRaises(ValueError):
                    probe.wait(n, sent)
            with self.assertRaises(ValueError):
                probe.finish(SENT)
            self.args.timeout = 0
            with self.assertRaisesRegex(TimeoutError, "tap marker 1"):
                probe.wait(1, SENT[0])

    def test_frame_read_before_arm_cannot_count_even_if_sampled_afterwards(self):
        reading, resume = threading.Event(), threading.Event()

        def delayed(*args):
            reading.set()
            self.assertTrue(resume.wait(self.args.timeout))
            return cells(*args)

        with self.probe({1: tap(0), 2: tap(1)}, [1, 1, 2, 2], times=[0, 0, 1, 80, 90]) as (probe, peer), \
                patch("lab_frames.cells", delayed):
            peer.sendall(b"frame 3 2\n")
            try:
                self.assertTrue(reading.wait(self.args.timeout))
                probe.arm(1)
            finally:
                resume.set()
            with self.assertRaisesRegex(ValueError, "before arming"):
                probe.wait(1, SENT[0])

    def test_first_matching_frame_must_follow_the_up_even_if_the_count_repeats(self):
        for when in (99, 100):
            slots = {1: tap(0), 2: tap(1), 0: tap(1)}
            with self.subTest(when=when), self.probe(slots, [1, 1, 2, 2, 3, 3],
                                                     times=[0, 0, 1, 90, when, 120]) as (probe, peer):
                probe.arm(1)
                peer.sendall(b"frame 3 2\nframe 3 3\n")
                with self.assertRaisesRegex(ValueError, "before the up"):
                    probe.wait(1, SENT[0])

    def test_rejects_regression_and_progress_between_taps(self):
        for count in (0, 2):
            slots = {1: tap(0), 2: tap(1), 0: tap(count)}
            with self.subTest(count=count), self.probe(slots, [1, 1, 2, 2, 3, 3],
                                                       times=[0, 0, 1, 90, 105, 120]) as (probe, peer):
                probe.arm(1)
                peer.sendall(b"frame 3 2\n")
                self.assertEqual(probe.wait(1, SENT[0]), 5)
                peer.sendall(b"frame 3 3\n")
                self.assertTrue(probe.done.wait(self.args.timeout))
                with self.assertRaises(ValueError):
                    probe.arm(2)

    def test_bad_marker_fails_the_wait_even_if_followed_by_the_expected_count(self):
        corrupt = tap(1)
        corrupt[-1] = corrupt[-2]
        for bad in (tap(1, TOKEN + 1), tap(2), tap(11), tap(15), corrupt,
                    tap(1)[:-1] + [b"\x80" * 4], marker(1)):
            slots = {1: tap(0), 2: bad, 0: tap(1)}
            with self.subTest(bad=bad), self.probe(slots, [1, 1, 2, 2, 3, 3],
                                                   times=[0, 0, 1, 90, 105, 120]) as (probe, peer):
                probe.arm(1)
                peer.sendall(b"frame 3 2\nframe 3 3\n")
                with self.assertRaises(ValueError):
                    probe.wait(1, SENT[0])

    def test_overtaken_slots_cannot_supply_a_tap_time_or_a_jump(self):
        slots = {1: tap(0), 0: tap(2), 2: tap(1)}
        with self.probe(slots, [1, 1, 4, 4, 5, 6, 6], times=[0, 0, 1, 90, 101, 102, 110]) as (probe, peer):
            probe.arm(1)
            peer.sendall(b"frame 3 2\nframe 3 3\nframe 3 5\n")
            self.assertEqual(probe.wait(1, SENT[0]), 10)
            self.assertEqual(probe.overtaken, 2)

    def test_stream_failures_wake_the_wait_and_release_the_ring(self):
        times = [0, 0, 1, 90, 105]
        for line in (LAYOUT, b"frames-off 3\n", b"frame 3 1\n", b"frame 3 9\n", b""):
            with self.subTest(line=line), self.probe({1: tap(0)}, [1, 1, 8], times=times) as (probe, peer):
                probe.arm(1)
                peer.sendall(line)
                peer.shutdown(socket.SHUT_WR)
                with self.assertRaises(ValueError if line else ConnectionError):
                    probe.wait(1, SENT[0])
