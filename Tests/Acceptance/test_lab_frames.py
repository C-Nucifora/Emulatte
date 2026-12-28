from argparse import Namespace
from contextlib import contextmanager
import json
from pathlib import Path
import socket
import unittest
from unittest.mock import Mock, patch, PropertyMock

from frames import Layout, PAGE
from lab_frames import TypingFrames

TOKEN = 0x81005d
BOUNDS = [20, 50, 680, 100]
LAYOUT = b"frames 3 19 720 1280 2880 1 shm:/test ring\n"
START = b"ok\n" + LAYOUT + b"frame 3 1\n"
SENT = [n * 100_000_000 for n in range(1, 11)]


def marker(length, token=TOKEN):
    word = b"\xb6" + token.to_bytes(3, "big") + bytes([length * 16 + 15 - length])
    return [b"\xff" * 4 if byte & (1 << bit) else b"\0\0\0\xff"
            for byte in word for bit in reversed(range(8))]


class Centres:
    """Make any read outside the marker fail, including a whole-frame copy."""

    def __init__(self, layout, slots):
        self.pixels = {}
        for slot, colours in slots.items():
            start = PAGE + slot * layout.slot_size + (60 * 720 + 514) * 4
            for i, colour in enumerate(colours):
                self.pixels[start + i * 16] = colour

    def __getitem__(self, key):
        if key.stop != key.start + 4:
            raise AssertionError("Expected one pixel")
        return self.pixels[key.start]


class TypingFrameTests(unittest.TestCase):
    def setUp(self):
        self.args = Namespace(runtime=Path("test"), port=3, display=24, timeout=2)

    @contextmanager
    def probe(self, slots, sequences, before=START, times=None, eof=False):
        client, peer = socket.socketpair()
        layout = Layout.parse(LAYOUT.decode().rstrip().split(" ", 7))
        ring = Mock(layout=layout, data=Centres(layout, slots))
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
                with TypingFrames(self.args, BOUNDS, TOKEN) as probe:
                    self.assertEqual(peer.recv(100), b"subscribe 3\n")
                    yield probe, peer
            finally:
                self.assertEqual(client.fileno(), -1)
                if opened.called:
                    opened.assert_called_once_with(layout)
                    ring.close.assert_called_once_with()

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
