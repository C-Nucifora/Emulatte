"""Run the offline parts of the guest limits recipe with recorded log lines."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest


def example(marker, *args):
    recipe = Path(__file__).with_name("guest-limits.md").read_text()
    block = recipe.split(marker + " <<'PY'\n", 1)[1].split("\n   PY\n", 1)[0]
    return subprocess.check_output([sys.executable, "-B", "-c", textwrap.dedent(block), *args],
                                   text=True)


class GuestLimits(unittest.TestCase):
    def measure(self, samples):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "read.log"
            log.write_text("".join(f"0 {kind}Read {value}\n" for kind, value in samples))
            return example('"$LAB/during.txt" "$LAB/after.txt"', log, log)

    def test_rest_between_completions_in_log_order(self):
        output = self.measure([("cached", 1_200), ("fresh", 900), ("cached", 40), ("fresh", 1_000)])
        self.assertIn("2000 ms of rest", output)
        self.assertIn("rest rule holds", output)

    def test_no_charge_before_first_completion_or_after_last(self):
        self.assertIn("rest rule holds", self.measure([("cached", 1_000)] * 6))

    def test_quick_reads_still_need_a_hundred_milliseconds(self):
        self.assertIn("REST RULE BROKEN", self.measure([("fresh", 1)] * 107))

    def test_settled_page_does_not_hide_a_short_frame(self):
        for seq, minimum in ((7, 2_211), (18, 2_214), (6, 1_727), (15, 1_731)):
            with self.subTest(seq=seq), tempfile.TemporaryDirectory() as folder:
                log = Path(folder) / "views.jsonl"
                frames = [(1, 100), (seq - 1, 2_411), (seq, minimum), (seq + 1, 2_411)]
                log.write_text("".join(json.dumps(dict(event="snapshot", time_ns=n, seq=n,
                                                       truncated=count < 2_411, nodes=[0] * count))
                                       + "\n" for n, count in frames))
                result = example('"$LAB/views.jsonl" "$start_ns"', log, str(seq - 1))
                self.assertIn(f"minimum {minimum}", result)
                self.assertIn(f"cut seq {seq} nodes {minimum}", result)
                self.assertIn("final 2411", result)

    def test_table_has_room_for_the_rows_and_the_cells(self):
        page = example('"$LAB/table.html"')
        rows = page.count("role=row ")
        cells = page.count("role=cell ")
        self.assertEqual((rows, cells), (1_200, 1_200))
        self.assertIn(f"aria-rowcount={rows}", page)
        self.assertIn(f"Value {rows}", page)
        self.assertLess(rows + cells, 2_500)
        recipe = Path(__file__).with_name("guest-limits.md").read_text()
        self.assertIn(f"**Value {rows}**", recipe)
        self.assertIn("aLongTableKeepsEveryRowAndItsCells", recipe)


if __name__ == "__main__":
    unittest.main()
