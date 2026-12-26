"""Activity history entries in Android's dumpsys activity activities output."""

import re


def history_entries(body):
    return re.split(r"(?m)^\s*\*?\s*Hist\s+#\d+:\s*", body)[1:]
