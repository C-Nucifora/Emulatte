from contextlib import ExitStack
import json
from pathlib import Path
import socket
import struct
import tempfile
import threading
import unittest

import passed
from sim import Simulator


class PassedConnections(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        folder = stack.enter_context(tempfile.TemporaryDirectory(prefix="emu-"))
        self.sim = stack.enter_context(Simulator(Path(folder), primary=True))
        self.channel = passed.Channel()
        self.channel.socket.settimeout(10)
        self.engine = threading.Thread(
            target=self.sim.serve_channel, args=(self.channel.child,), daemon=True)
        self.engine.start()
        self.addCleanup(self.close)

    def close(self):
        # The channel-close test already shut down this end. A second
        # shutdown can fail with ENOTCONN on macOS. Closing also sends EOF.
        self.channel.socket.close()
        with self.channel.child:
            self.engine.join(10)
            self.assertFalse(self.engine.is_alive())

    def connect(self, kind, role, display=passed.NONE, lease=0):
        own, other = socket.socketpair()
        self.addCleanup(own.close)
        own.settimeout(10)
        with other:
            result = self.channel.give(other, kind, role, display, lease)
        return own.makefile("rwb", buffering=0), result

    def ask(self, stream, line):
        stream.write(line.encode() + b"\n")
        return stream.readline().decode().strip()

    def request(self, stream, **fields):
        stream.write(b"CONNECT 5701\n")
        self.assertEqual(stream.readline(), b"OK 1024\n")
        body = json.dumps(dict(fields, v=1)).encode()
        stream.write(struct.pack(">I", len(body)) + body)
        size, = struct.unpack(">I", stream.read(4))
        return json.loads(stream.read(size))

    def test_a_window_only_commands_its_own_display(self):
        manager, result = self.connect("control", "manager")
        self.assertEqual(result, "accepted")
        window, _ = self.connect("control", "window", 1, 1)
        self.assertEqual(self.ask(window, "display 1 640 480"), "ok")
        for line in ("display 2 640 480", "touch 2", "pause", "subscribe", "subscribe 2",
                     "subscribe 1 2", "microphone on"):
            self.assertEqual(self.ask(window, line), "error not allowed", line)
        self.assertEqual(self.ask(manager, "display 2 640 480"), "ok")
        self.assertEqual(self.ask(window, "subscribe none"), "ok")

    def test_a_window_only_asks_android_about_its_own_display(self):
        window, _ = self.connect("control", "window", 1, 1)
        self.ask(window, "display 1 640 480")
        self.ask(self.connect("control", "manager")[0], "display 2 640 480")
        ids = {screen.port: screen.display for screen in self.sim.screens.values()}

        def ask(**fields):
            return self.request(self.connect("guest", "window", 1, 1)[0], **fields)

        self.assertTrue(ask(op="displays")["ok"])
        for request in (dict(op="list"), dict(op="shutdown"),
                        dict(op="launch", package="a", activity="b", display=ids[1]),
                        dict(op="text.attach", port=2),
                        dict(op="display.density", display=ids[2], port=1, density=200)):
            self.assertEqual(ask(**request)["error"], "unknown operation", request)
        self.assertTrue(self.request(self.connect("guest", "manager")[0], op="list")["ok"])

    def test_text_can_attach_after_a_window_gets_its_display(self):
        def attach():
            guest, _ = self.connect("guest", "window", 2, 1)
            return self.request(guest, op="text.attach", port=2)

        # The window retries this specific refusal when its display arrives.
        self.assertEqual(attach(), dict(v=1, ok=False, error="unknown operation"))
        window, _ = self.connect("control", "window", 2, 1)
        self.assertEqual(self.ask(window, "display 2 640 480"), "ok")
        self.assertEqual(attach(), dict(v=1, ok=True, event="ready"))

    def test_the_end_of_a_lease_ends_its_connections(self):
        old, _ = self.connect("control", "window", 1, 1)
        other, _ = self.connect("control", "window", 2, 2)
        self.assertEqual(self.channel.end_lease(1, 1), "accepted")
        self.assertEqual(old.readline(), b"")
        self.assertTrue(self.ask(other, "features").startswith("ok"))
        self.assertEqual(self.connect("control", "window", 1, 1)[1], "lease-over")
        self.assertEqual(self.connect("control", "window", 1, 3)[1], "accepted")

    def test_a_newer_lease_ends_the_one_before(self):
        old, _ = self.connect("control", "window", 1, 1)
        self.assertEqual(self.connect("control", "window", 1, 2)[1], "accepted")
        self.assertEqual(old.readline(), b"")

    def test_closing_the_channel_ends_everything(self):
        manager, _ = self.connect("control", "manager")
        self.channel.socket.shutdown(socket.SHUT_RDWR)
        self.engine.join(10)
        self.assertFalse(self.engine.is_alive())
        self.assertEqual(manager.readline(), b"")


if __name__ == "__main__":
    unittest.main()
