"""Exercise the window walk's trace checks without a window server."""

import io
from itertools import permutations
import json
from pathlib import Path
import runpy
import socket
import socketserver
import sys
import unittest
from unittest.mock import patch

SMOKE = Path(__file__).resolve().parents[1] / "UISmoke"
sys.path.insert(0, str(SMOKE))
import input_smoke as walk
import sim


class MacroWalkTests(unittest.TestCase):
    contact = "touch 3 2:8192:16384"
    skill = "touch 3 3:24575:4096"
    lift = "touch 3"

    def trace(self, *batches):
        with patch.object(sys, "path", sys.path.copy()), \
                patch.object(socketserver.ThreadingUnixStreamServer, "daemon_threads", True):
            simulator = runpy.run_path(str(SMOKE / "avo-vmm"))["WindowSimulator"]
        engine = simulator(SMOKE)
        engine.trace = io.StringIO()
        connections = sim.Connections(engine, None, sim.Control, sim.Service)
        for port, commands in batches:
            client, server = socket.socketpair()
            with client, client.makefile("rb") as replies:
                with server:
                    client.sendall("".join(line + "\n" for line in commands).encode())
                    client.shutdown(socket.SHUT_WR)
                    connections.serve("control", port, server)
                self.assertEqual(replies.read(), b"ok\n" * len(commands))
        return [json.loads(line) for line in engine.trace.getvalue().splitlines()]

    def test_setup_wakes_precede_the_window_input_check(self):
        wake = ["key 143 1", "key 143 0"]
        trace = self.trace((1, wake), (None, wake), (2, wake))
        trace.append(dict(subscribed=[2]))
        cursor = len(walk.input_events(trace))
        self.assertEqual(walk.window_inputs(trace, 2, cursor), [])
        trace.extend(self.trace((2, ["key 31 1", "key 31 0"])))
        self.assertEqual(walk.window_inputs(trace, 2, cursor), ["key 31 1", "key 31 0"])
        for sender in (1, None):
            for command in ("key 143 1", "key 31 0"):
                late = self.trace((sender, [command]))
                with self.subTest(sender=sender, command=command), self.assertRaisesRegex(RuntimeError, "from window 2"):
                    walk.window_inputs(trace + late, 2, cursor)

    def test_focus_loss_rejects_lime_releasing_plums_keys(self):
        trace = self.trace((3, ["key 31 1", "key 32 1"]), (2, ["key 31 0", "key 32 0"]),
                           (3, [self.lift]))
        self.assertEqual([event.get("window") for event in trace[:4]], [3, 3, 2, 2])
        with self.assertRaisesRegex(RuntimeError, "from window 3"):
            walk.focus_released(walk.input_events(trace)[2:], 3, self.contact, self.skill)

    def test_focus_loss_requires_both_key_ups_from_plum(self):
        for first, second in ((2, 3), (3, 2), (None, 3), (3, None)):
            trace = self.trace((first, ["key 31 0"]), (3, [self.lift]), (second, ["key 32 0"]))
            with self.subTest(first=first, second=second), self.assertRaisesRegex(RuntimeError, "from window 3"):
                walk.focus_released(walk.input_events(trace), 3, self.contact, self.skill)

    def test_the_original_key_down_also_needs_the_right_window(self):
        for port in (3, 2, None):
            with self.subTest(port=port):
                event, = walk.input_events(self.trace((port, ["key 31 1"])))
                if port == 3:
                    self.assertEqual(walk.window_command(event, 3), "key 31 1")
                else:
                    with self.assertRaisesRegex(RuntimeError, "from window 3"):
                        walk.window_command(event, 3)

    def test_focus_loss_waits_for_every_release(self):
        keys = self.trace((3, ["key 31 0", "key 32 0"]))
        lift = dict(command=self.lift)
        for remaining in ([], [dict(command=self.contact)], [dict(command=self.skill)]):
            for order in permutations([*keys, *remaining, lift]):
                if remaining and order.index(remaining[0]) > order.index(lift):
                    continue
                for end in range(len(order) + 1):
                    self.assertEqual(walk.focus_released(order[:end], 3, self.contact, self.skill),
                                     end == len(order), order)

    def test_focus_loss_rejects_extra_or_changed_input(self):
        for lines in ([self.contact, self.skill], [self.lift, self.skill], [self.lift, self.lift],
                      ["key 31 0", "key 31 0"], ["key 32 1"], ["touch 2"], ["touch 3 3:24575:4097"],
                      [self.contact, self.contact]):
            with self.subTest(lines=lines), self.assertRaises(RuntimeError):
                sent = [dict(command=line, window=3) for line in lines]
                walk.focus_released(sent, 3, self.contact, self.skill)
        with self.assertRaises(RuntimeError):
            walk.focus_released([dict(command="key 31 0")], 3, self.contact, self.skill)

    def test_focus_loss_rejects_text_without_printing_it(self):
        sent = walk.input_events([dict(port=3, text=dict(op="commit", text="private"))])
        with self.assertRaises(RuntimeError) as error:
            walk.focus_released(sent, 3, self.contact, self.skill)
        self.assertNotIn("private", str(error.exception))

    def test_stop_can_land_during_a_later_run(self):
        for count in (2, 3, 8):
            sent = [self.contact, self.lift] * count
            self.assertEqual(walk.stopped_runs(sent, self.contact, self.lift), count)

    def test_stop_needs_an_interrupted_sequence_of_complete_taps(self):
        pair = [self.contact, self.lift]
        for sent in (pair, pair * 9, pair * 2 + [self.contact], pair * 2 + [self.lift],
                     [self.contact, self.contact, self.lift, self.lift], pair + ["key 41 1"] + pair):
            with self.subTest(sent=sent), self.assertRaises(RuntimeError):
                walk.stopped_runs(sent, self.contact, self.lift)

    def test_gap_uses_the_two_down_events_in_the_engine_trace(self):
        second = "touch 3 2:24575:24575"
        with patch("time.monotonic_ns", side_effect=[1, 20_000_001, 1_520_000_001, 1_540_000_001]):
            trace = self.trace((3, [self.contact, self.lift, second, self.lift]))
        walk.check_pace(trace, self.contact, second)
        for wrong in (trace[::-1], trace * 2, trace[:2]):
            with self.assertRaises(RuntimeError):
                walk.check_pace(wrong, self.contact, second)

    def test_gap_allows_delayed_receipts_but_rejects_skipped_and_normal_waits(self):
        second = "touch 3 2:24575:24575"
        trace = [dict(command=self.contact, received_ns=0), dict(command=second)]
        # Two delayed first taps, 2× playback, delayed second tap.
        for ms in (260, 930, 3030, 3520):
            trace[1]["received_ns"] = ms * 1_000_000
            with self.subTest(ms=ms):
                walk.check_pace(trace, self.contact, second)
        for ms in (30, 250, 4000, 6050):
            trace[1]["received_ns"] = ms * 1_000_000
            with self.subTest(ms=ms), self.assertRaises(RuntimeError):
                walk.check_pace(trace, self.contact, second)


if __name__ == "__main__":
    unittest.main()
