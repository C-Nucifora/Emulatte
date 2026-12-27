"""Check which snapshot the tree window gets."""

import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import window_tree


class WindowTree(unittest.TestCase):
    def test_takes_the_last_snapshot_on_one_line(self):
        rows = [dict(event="snapshot", seq=1), dict(event="snapshot", seq=2, nodes=["a\u2028\u0085語\n"]),
                dict(event="locked")]
        seq, line = window_tree.last_snapshot(json.dumps(row, ensure_ascii=False) for row in rows)
        self.assertEqual((seq, json.loads(line)), (2, rows[1]))
        self.assertEqual(len(line.splitlines()), 1)

    def test_needs_a_snapshot(self):
        with self.assertRaisesRegex(ValueError, "No snapshot"):
            window_tree.last_snapshot([json.dumps(dict(event="locked"))])


if __name__ == "__main__":
    unittest.main()
