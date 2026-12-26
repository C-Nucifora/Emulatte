"""Drive the development lab through both simulator sockets."""

from contextlib import ExitStack, redirect_stdout
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import lab
from sim import Simulator


class LabTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.sim = stack.enter_context(Simulator(self.root, primary=True))

    def run_lab(self, *args):
        output = io.StringIO()
        with redirect_stdout(output):
            lab.main(["--runtime", str(self.root), *map(str, args)])
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def test_display_launch_and_cleanup(self):
        screen = self.run_lab("create", 1, 720, 1280, 60)[0]["display"]
        self.assertIn(screen, self.run_lab("displays")[0]["displays"])
        display = screen["id"]
        self.assertNotEqual(display, 1)
        app = self.sim.app
        self.run_lab("launch", display, app["package"])
        self.run_lab("launch", display, app["package"], app["activity"])
        self.assertEqual(self.sim.launches, [display, display])
        with self.assertRaises(ValueError):
            self.run_lab("launch", display, app["package"], "unknown")
        with self.assertRaises(ValueError):
            self.run_lab("create", 1, 720, 1280, 60)
        with self.assertRaises(ValueError):
            self.run_lab("remove", 1, display + 1)
        self.run_lab("remove", 1, display)
        self.assertFalse(self.sim.screens)

    def test_refuses_release_and_unknown_engines_before_guest_access(self):
        for answer in ("stats subscribe-displays verified-boot", "stats", ""):
            with patch.object(self.sim, "command", return_value=answer):
                with self.assertRaisesRegex(ValueError, "developer engine"):
                    self.run_lab("displays")
        self.assertFalse(self.sim.operations)

    def test_every_command_refuses_a_release_instance(self):
        original = self.sim.request

        def release(op, req):
            reply = original(op, req)
            if op == "image.info":
                reply["image"]["type"] = "user"
            return reply

        with patch.object(self.sim, "request", side_effect=release):
            for args in (("displays",), ("create", 1, 720, 1280, 60), ("remove", 1, 8),
                         ("launch", 0, "app")):
                with self.subTest(args=args), self.assertRaisesRegex(ValueError, "development"):
                    self.run_lab(*args)
        self.assertEqual(set(self.sim.operations), {"image.info"})
        self.assertEqual(set(self.sim.commands), {"features"})
