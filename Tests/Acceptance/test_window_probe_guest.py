"""Exercise the window probe subprocess without AppKit or an Android guest."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from protocol import Guest, Rejected, read_exact, receive, send_json


class WindowProbeGuest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        script = Path(__file__).resolve().with_name("window_probe_guest.py")
        self.argv = [sys.executable, "-IB", script, self.root]

    def start(self):
        process = subprocess.Popen(self.argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   text=True)
        self.addCleanup(process.__exit__, None, None, None)
        self.assertEqual(process.stdout.readline(), "READY\n")
        self.assertTrue((self.root / "control.sock").is_socket())
        self.assertTrue((self.root / "vsock.sock").is_socket())
        return process

    def trace(self):
        return [json.loads(line) for line in (self.root / "trace.jsonl").read_text().splitlines()]

    def test_two_windows(self):
        process = self.start()
        guest = Guest(self.root, None)
        apps = {app["package"]: app["activity"] for app in guest.call("list")["apps"]}
        self.assertEqual(apps, {"local.emulatte.lime": "local.emulatte.lime.DisplayActivity",
                                "local.emulatte.plum": "local.emulatte.plum.PlumActivity"})
        commands = []
        with guest.request("vdm.session") as (sock, control):
            self.assertEqual(receive(control)["event"], "pending")
            session = receive(control)["session"]

            def issue(op, **fields):
                request = len(commands) + 1
                commands.append(dict(v=1, op=op, request=request, **fields))
                send_json(sock, op, request=request, **fields)
                reply = receive(control)
                self.assertEqual(reply["request"], request)
                self.assertEqual(reply["window"], fields["window"])
                return dict(window=reply["window"], generation=reply["generation"])

            def picture(identity, width, height):
                with guest.request("vdm.frames", session=session, **identity) as (client, frames):
                    self.assertEqual(receive(frames)["event"], "ready")
                    header = receive(frames)
                    self.assertEqual((header["format"], header["width"], header["height"]),
                                     ("RGBA8888", width, height))
                    self.assertTrue(any(read_exact(frames, width * height * 4)))
                    send_json(client, "vdm.release", sequence=header["sequence"], **identity)

            windows = []
            for window, (package, activity) in enumerate(apps.items(), 1):
                identity = issue("vdm.open", window=window, package=package, mode="cpu",
                                 width=3, height=5, density=240, ime="hide")
                issue("vdm.launch", activity=activity, **identity)
                top = receive(control)
                self.assertEqual((top["event"], top["activity"]), ("top", activity))
                picture(identity, 3, 5)
                windows.append(identity)

            first, second = windows
            resized = issue("vdm.resize", width=5, height=3, density=240, **first)
            self.assertGreater(resized["generation"], first["generation"])
            picture(resized, 5, 3)
            for action in ("down", "up"):
                issue("vdm.key", action=action, keyCode=29, **resized)
                issue("vdm.touch", action=action, pointer=0, x=1, y=2, **second)
            issue("vdm.close", **resized)
            issue("vdm.close", **second)
            self.assertEqual(self.trace(), commands)

        process.stdin.write("STOP\n")
        process.stdin.flush()
        self.assertEqual(process.wait(), 0)
        self.assertEqual(list(self.root.iterdir()), [self.root / "trace.jsonl"])
        self.assertEqual(self.trace(), commands)

    def test_eof_stops_an_active_session(self):
        process = self.start()
        with Guest(self.root, None).request("vdm.session") as (sock, stream):
            self.assertEqual(receive(stream)["event"], "pending")
            self.assertEqual(receive(stream)["event"], "ready")
            send_json(sock, "other", request=1, window=1)
            with self.assertRaises(Rejected):
                receive(stream)
            process.stdin.close()
            self.assertEqual(stream.read(1), b"")
        self.assertEqual(process.wait(), 0)
        self.assertEqual(self.trace(), [])

    def test_refuses_shared_occupied_or_symlinked_runtime(self):
        private = self.root / "private"
        private.mkdir(mode=0o700)
        link = self.root / "link"
        link.symlink_to(private)
        shared = self.root / "shared"
        shared.mkdir()
        shared.chmod(0o755)
        existing = self.root / "vsock.sock"
        existing.write_text("existing")
        for path in (link, shared, self.root):
            with self.subTest(path=path):
                result = subprocess.run([*self.argv[:-1], path], capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, b"")
                self.assertFalse((path / "trace.jsonl").exists())
        self.assertEqual(existing.read_text(), "existing")
