"""Run the developer client against an engine socket with scripted guest replies."""

import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import unittest


DRIVER = Path(__file__).resolve().parents[2] / "Android/GuestService/vdm/gate2.py"
BROWSER = "org.cromite.cromite"


def reply(stream, **fields):
    payload = json.dumps(dict(v=1, ok=True, **fields)).encode()
    stream.write(struct.pack(">I", len(payload)) + payload)
    stream.flush()


def receive(stream):
    size, = struct.unpack(">I", stream.read(4))
    return json.loads(stream.read(size))


class GateTest(unittest.TestCase):
    def accept(self, op):
        connection, _ = self.listener.accept()
        self.addCleanup(connection.close)
        connection.settimeout(10)
        stream = connection.makefile("rwb")
        self.addCleanup(stream.close)
        self.assertEqual(stream.readline(), b"CONNECT 5701\n")
        stream.write(b"OK 101\n")
        stream.flush()
        request = receive(stream)
        self.assertEqual((request["v"], request["op"]), (1, op))
        return stream, request

    def open_window(self, command, generation, launch):
        self.assertEqual(command["op"], "vdm.open")
        self.assertEqual(command["mode"], "gpu" if self.gpu else "cpu")
        window = command["window"]
        identity = dict(window=window, generation=generation)
        reply(self.control, request=command["request"], display=100 + generation, **identity)
        frames, request = self.accept("vdm.frames")
        self.assertEqual(request["session"], "test")
        self.assertEqual(request["window"], window)
        self.assertEqual(request["generation"], generation)
        reply(frames, event="ready", **identity)
        reply(frames, event="FRAME", format="RGBA8888", width=2, height=1, sequence=41,
              bytes=0 if self.gpu else 8, resource=4294967295 if self.gpu else 0, **identity)
        if not self.gpu:
            frames.write(b"01234567")
            frames.flush()
        self.assertEqual(receive(frames), dict(v=1, op="vdm.release", sequence=41, **identity))
        request = receive(self.control)
        self.assertEqual(request["op"], launch)
        self.assertEqual(request["window"], window)
        self.assertEqual(request["generation"], generation)
        reply(self.control, request=request["request"], **identity)
        return request

    def test_cpu_payload_and_link(self):
        self.session(False)

    def test_gpu_handle_and_link(self):
        self.session(True)

    def session(self, gpu):
        self.gpu = gpu
        with tempfile.TemporaryDirectory() as runtime, socket.socket(socket.AF_UNIX) as listener:
            self.listener = listener
            listener.bind(str(Path(runtime) / "vsock.sock"))
            listener.listen()
            listener.settimeout(10)
            command = [sys.executable, "-B", DRIVER, runtime]
            if gpu:
                command.append("--gpu")
            client = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                      text=True)
            try:
                listing, _ = self.accept("list")
                reply(listing, apps=[{"package": p, "activity": p + ".Main"}
                                     for p in ("net.gsantner.markor", BROWSER)])
                self.control, _ = self.accept("vdm.session")
                reply(self.control, event="ready", session="test")
                a, b = receive(self.control), receive(self.control)
                self.assertEqual((a["window"], b["window"]), (17, 42))
                self.assertEqual(self.open_window(a, 1, "vdm.launch")["activity"],
                                 "net.gsantner.markor.Main")
                self.open_window(b, 2, "vdm.launch")
                reply(self.control, event="empty", window=42, generation=2)
                close = receive(self.control)
                self.assertEqual((close["op"], close["window"]), ("vdm.close", 42))
                reply(self.control, event="blocked", window=17, generation=1,
                      package=BROWSER, activity="View", ticket="once")
                dest = receive(self.control)
                self.assertEqual((dest["window"], dest["package"]), (43, BROWSER))
                replay = self.open_window(dest, 3, "vdm.replay")
                self.assertEqual(replay["ticket"], "once")
                reply(self.control, event="blocked", window=17, generation=1,
                      package=BROWSER, activity="Picker")
                reply(self.control, event="empty", window=43, generation=3)
                self.assertEqual(receive(self.control)["op"], "vdm.close")
                self.control.close()
                self.doCleanups()
                out, err = client.communicate(timeout=10)
                self.assertEqual(client.returncode, 0, err)
                self.assertIn('"event": "blocked"', out)
            finally:
                if client.poll() is None:
                    client.kill()
                    client.communicate()
