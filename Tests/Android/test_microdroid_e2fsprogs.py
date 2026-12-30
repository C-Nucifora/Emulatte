"""Check Microdroid e2fsprogs credits without Android sources or an image."""

import hashlib
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2] / "ThirdParty/Android/Microdroid/e2fsprogs"


class MicrodroidE2fsprogsTests(unittest.TestCase):
    def test_original_texts_and_error_credits_match_the_pinned_sources(self):
        # The project notice includes form feeds, mixed indentation and a line
        # with two spaces. The Stockholm header contains a non-UTF-8 byte.
        for name, digest in (
            ("NOTICE", "5da5ef153e559c1d990d4c3eedbedd4442db892d37eae1f35fff069de8ec9020"),
            ("ERROR-TABLES", "9c9a9d11dc8f5a473c3dcef7de0e1d5997127fec8520221047c7570c8d5c8766"),
            ("lib/uuid/COPYING", "9b718a9460fed5952466421235bc79eb49d4e9eacc920d7a9dd6285ab8fd6c6d"),
            ("lib/et/com_right.NOTICE", "af69f02131013388385d0fe40b2c8eacf711021310248ca53f8c99cee7136bea"),
        ):
            with self.subTest(name=name):
                self.assertEqual(hashlib.sha256((ROOT / name).read_bytes()).hexdigest(), digest)

    def test_original_excerpts_keep_their_source_paths_and_line_ranges(self):
        data = (ROOT / "CREDITS").read_bytes()
        self.assertIn(b"platform/external/e2fsprogs at 41ffd36afa6e3b01805bb0af457adbdddfd3a4ac\n", data)
        labels = list(re.finditer(rb"^([\w./-]+\.[ch]):(\d+)-(\d+)\n", data, re.MULTILINE))
        self.assertEqual(len(labels), 226)
        paths = {match[1] for match in labels}
        self.assertEqual(sum(path.endswith(b".c") for path in paths), 176)
        self.assertEqual(sum(path.endswith(b".h") for path in paths), 44)

        # Hash each label with the original lines beneath it, in file order.
        # A blank line separates excerpts, including those from the same file.
        for index, label in enumerate(labels):
            end = labels[index + 1].start() - 1 if index + 1 < len(labels) else len(data)
            excerpt = data[label.end():end]
            self.assertEqual(excerpt.count(b"\n"), int(label[3]) - int(label[2]) + 1, label[0])
        self.assertEqual(hashlib.sha256(data[labels[0].start():]).hexdigest(),
                         "836c755a58aa83445298b01ed1e236df60ac1d4972d04e908663783bfc4fa1f7")
