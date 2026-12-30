"""Check launcher window messages without a window server."""

from pathlib import Path
import sys
import unittest
from unittest.mock import patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from UISmoke.run import display_ready


class WindowHealthTests(unittest.TestCase):
    def test_waits_and_errors_block_display_readiness(self):
        for message in (
            "Waiting for the first frame…",
            "Waiting for Android…\nClick again when the window is ready.",
            "Opening Lime…\nCheck Android System for prompts.",
            "Unlock Android System to open Lime.\nChoose Window > Show Android System to return to it.",
            "Android is paused",
            "Android hasn’t opened a display for Lime yet.\n"
            "If this stays, close the window and open the app again.",
            "This window lost its connection to Android.",
            "Emulatte is trying again.",
        ):
            with self.subTest(message=message):
                self.assertFalse(display_ready(["Lime", message]))

    def test_a_picture_can_have_a_keyboard_hint_or_no_text(self):
        self.assertTrue(display_ready([]))
        self.assertTrue(display_ready(["Lime", "Click inside this window to type"]))
