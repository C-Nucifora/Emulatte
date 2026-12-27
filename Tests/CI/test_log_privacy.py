"""Check what the Mac app writes to the system log for anyone to read.

macOS hides a logged string unless it is marked public. This reads the sources,
so it cannot show what macOS does with a value, and it does not see numbers,
which macOS shows without a mark.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]

# Nothing here may carry a name that a person or an app chose.
PUBLIC = {
    ("Shared/PlayerCore/SetupDiagnostics.swift", "detail"),
    ("macOS/Player/DisplayWindow.swift", "gap.reason.rawValue"),
    ("macOS/Player/LauncherHost.swift", "reason.rawValue"),
    ("macOS/Player/LibraryLaunchers.swift", "sweep.left.count"),
}


def sources():
    for folder in ("Shared", "Runtime", "macOS"):
        for path in sorted((ROOT / folder).rglob("*.swift")):
            yield path.relative_to(ROOT).as_posix(), path.read_text(encoding="utf-8")


class LogPrivacyTests(unittest.TestCase):
    def test_only_reviewed_values_are_public(self):
        found = set()
        for name, text in sources():
            values = re.findall(r"\\\(([^\\\n]*?), privacy: \.public\)", text)
            self.assertEqual(len(values), text.count("privacy: .public"), name)
            found.update((name, value) for value in values)
        self.assertEqual(found, PUBLIC)

    def test_nslog_takes_only_fixed_text(self):
        # NSLog hides nothing. Its one use takes a message written in the source.
        for name, text in sources():
            if name != "Shared/RecordIO/RecordFile.swift":
                self.assertNotIn("NSLog(", text, name)
            for argument in re.findall(r"(?<!func )\blogOnce\(([^\n]*)\)", text):
                self.assertRegex(argument, r'^"[^"\\]*"$', name)


if __name__ == "__main__":
    unittest.main()
