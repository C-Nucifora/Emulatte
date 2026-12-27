"""Drive the starter's window sockets against the simulator's manager."""

from contextlib import ExitStack, redirect_stdout
import io
import json
from pathlib import Path
import socket
import tempfile
import threading
from types import SimpleNamespace
import unittest

import engine_starter
import passed
import release_window
from sim import Connections, Control, Service, Simulator


class Release(Simulator):
    features = ["window-port"]
    refusal = "unknown operation"
    include_system = None

    def command(self, line):
        reply = super().command(line)
        return reply + " verified-boot passed-connections" if line == "features" else reply

    def request(self, op, req):
        reply = super().request(op, req)
        if op == "image.info":
            reply["image"].update(type="user", features=self.features)
        return reply


class Window(Service):
    """The starter passes the window number to the engine, never to the client."""

    def serve(self):
        if self.rfile.readline() != b"CONNECT 5701\n":
            return
        self.wfile.write(b"OK 1024\n")
        request = self.read()
        sim, port = self.server.sim, self.server.window
        op = request["op"]
        sim.requests.append(request)
        if op == "install":
            self.reply(dict(ok=False, error=sim.refusal))
        elif op in ("displays", "displays.watch"):
            rows = [sim.screens[port].describe()]
            if sim.include_system == op:
                rows = sim.displays()
            self.reply(dict(displays=rows, event="displays"))
            if op == "displays.watch":
                self.rfile.read(1)


class ReleaseWindowTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="ew.")))
        self.sim = stack.enter_context(Release(self.root, primary=True))
        self.sim.requests = []
        self.leases = []
        self.sim.passed = lambda *fields: self.leases.append(fields)
        listeners = [(stack.enter_context(engine_starter.listen(self.root / name)), purpose)
                     for name, purpose in engine_starter.sockets([15]) if purpose[1] == "window"]
        channel = passed.Channel()
        engine = Connections(self.sim, stack.enter_context(channel.child), Control, Window)
        stack.enter_context(channel.socket)
        for job, args in ((engine.run, ()),
                          (engine_starter.serve, (channel, SimpleNamespace(poll=lambda: None), listeners))):
            thread = threading.Thread(target=job, args=args, daemon=True)
            thread.start()
            stack.callback(self.join, thread)
        stack.callback(channel.socket.shutdown, socket.SHUT_RDWR)

    def join(self, thread):
        thread.join(10)
        self.assertFalse(thread.is_alive())

    def exercise(self):
        output = io.StringIO()
        with redirect_stdout(output):
            release_window.main(["--disposable-runtime", str(self.root), "--window", "15"])
        return [json.loads(row) for row in output.getvalue().splitlines()]

    def test_two_leases_share_one_panel(self):
        events = self.exercise()
        self.assertEqual([e["left_before_reply"] for e in events if e.get("event") == "lease-ended"],
                         [False, True])
        self.assertEqual(events[-1]["event"], "complete")
        expected = ["install", "displays", "displays.watch", "displays", "displays.watch"]
        self.assertEqual(self.sim.requests, [dict(v=1, op=op) for op in expected])
        self.assertEqual(self.leases, [(kind, "window", 15, lease) for lease, guests in ((1, 3), (2, 2))
                                       for kind in ["control"] + ["guest"] * guests])
        self.assertFalse(self.sim.screens)

    def test_check_the_image_and_port_before_creating_a_display(self):
        self.sim.features = []
        with self.assertRaisesRegex(ValueError, "lacks window-port"):
            self.exercise()
        self.assertFalse(self.sim.screens)
        self.sim.features = ["window-port"]
        self.sim.command("display 15 640 480")
        existing = self.sim.screens[15]
        with self.assertRaisesRegex(ValueError, "free port"):
            self.exercise()
        self.assertIs(self.sim.screens[15], existing)
        self.assertFalse(self.leases)

    def test_wrong_refusal_or_extra_display_still_removes_the_fixture(self):
        self.sim.refusal = "missing package"
        with self.assertRaisesRegex(ValueError, "reached its handler"):
            self.exercise()
        self.assertFalse(self.sim.screens)
        self.sim.refusal = "unknown operation"
        for op in ("displays", "displays.watch"):
            self.sim.include_system = op
            with self.assertRaisesRegex(ValueError, "Wrong window display"):
                self.exercise()
            self.assertFalse(self.sim.screens)
