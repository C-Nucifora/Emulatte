"""Exercise the window walk's trace checks without a window server."""

import io
import json
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import patch

SMOKE = Path(__file__).resolve().parents[1] / "UISmoke"
sys.path.insert(0, str(SMOKE))
from input_smoke import check_pace, stopped_runs


class MacroWalkTests(unittest.TestCase):
    contact = "touch 3 2:8192:16384"
    lift = "touch 3"

    def test_stop_can_land_during_a_later_run(self):
        for count in (2, 3, 8):
            sent = [self.contact, self.lift] * count
            self.assertEqual(stopped_runs(sent, self.contact, self.lift), count)

    def test_stop_needs_an_interrupted_sequence_of_complete_taps(self):
        pair = [self.contact, self.lift]
        for sent in (pair, pair * 9, pair * 2 + [self.contact], pair * 2 + [self.lift],
                     [self.contact, self.contact, self.lift, self.lift], pair + ["key 41 1"] + pair):
            with self.subTest(sent=sent), self.assertRaises(RuntimeError):
                stopped_runs(sent, self.contact, self.lift)

    def test_gap_uses_the_two_down_events_in_the_engine_trace(self):
        simulator = runpy.run_path(str(SMOKE / "avo-vmm"))["WindowSimulator"]
        engine = simulator(SMOKE)
        engine.trace = io.StringIO()
        second = "touch 3 2:24575:24575"
        with patch("time.monotonic_ns", side_effect=[1, 20_000_001, 1_520_000_001, 1_540_000_001]):
            for line in (self.contact, self.lift, second, self.lift):
                engine.command(line)
        trace = [json.loads(line) for line in engine.trace.getvalue().splitlines()]
        check_pace(trace, self.contact, second)
        for wrong in (trace[::-1], trace * 2, trace[:2]):
            with self.assertRaises(RuntimeError):
                check_pace(wrong, self.contact, second)

    def test_gap_allows_delayed_receipts_but_rejects_skipped_and_normal_waits(self):
        second = "touch 3 2:24575:24575"
        trace = [dict(command=self.contact, received_ns=0), dict(command=second)]
        # Two delayed first taps, 2× playback, delayed second tap.
        for ms in (260, 930, 3030, 3520):
            trace[1]["received_ns"] = ms * 1_000_000
            with self.subTest(ms=ms):
                check_pace(trace, self.contact, second)
        for ms in (30, 250, 4000, 6050):
            trace[1]["received_ns"] = ms * 1_000_000
            with self.subTest(ms=ms), self.assertRaises(RuntimeError):
                check_pace(trace, self.contact, second)


if __name__ == "__main__":
    unittest.main()
