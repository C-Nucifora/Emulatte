"""Exercise the optional streams over the same socket as the base service."""

from pathlib import Path
import tempfile
import unittest

from protocol import Guest, Rejected, read_exact, receive, send_json
from sim import Simulator


class VirtualWindows(unittest.TestCase):
    def guest(self, enabled):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        sim = Simulator(root, vdm=enabled)
        self.addCleanup(sim.__exit__, None, None, None)
        sim.__enter__()
        return sim, Guest(root, 3)

    def test_default_has_neither_stream(self):
        _, guest = self.guest(False)
        self.assertNotIn("vdm", guest.call("image.info")["image"]["features"])
        for op in ("vdm.session", "vdm.frames"):
            with self.assertRaisesRegex(Rejected, "unknown operation"):
                guest.call(op)

    def test_decline_then_approve(self):
        sim, guest = self.guest(True)
        sim.vdm.faults["decline"] = True
        with guest.request("vdm.session") as (_, stream):
            self.assertEqual(receive(stream)["event"], "pending")
            with self.assertRaisesRegex(Rejected, "IllegalStateException"):
                receive(stream)
            self.assertEqual(stream.read(1), b"")
        self.assertFalse(sim.vdm.associated)
        sim.vdm.faults.clear()
        with guest.request("vdm.session") as (_, stream):
            self.assertEqual(receive(stream)["event"], "pending")
            self.assertEqual(receive(stream)["event"], "ready")

    def test_lock_closes_idle_session_and_outstanding_frame(self):
        _, guest = self.guest(True)
        self.assertIn("vdm", guest.call("image.info")["image"]["features"])
        with guest.request("vdm.session") as (sock, control):
            self.assertEqual(receive(control)["event"], "pending")
            ready = receive(control)
            with self.assertRaisesRegex(Rejected, "already active"):
                guest.call("vdm.session")
            send_json(sock, "vdm.open", window=17, request=1, package="com.android.settings",
                      width=16, height=20, density=240, mode="cpu", ime="hide")
            opened = receive(control)
            identity = dict(session=ready["session"], window=17, generation=opened["generation"])
            with guest.request("vdm.frames", **identity) as (_, frames):
                self.assertEqual(receive(frames)["event"], "ready")
                frame = receive(frames)
                self.assertEqual(frame["bytes"], 16 * 20 * 4)
                read_exact(frames, frame["bytes"])
                with self.assertRaisesRegex(Rejected, "busy"):
                    guest.call("vdm.frames", **identity)
                guest.call("test.lock", locked=True)
                self.assertEqual(control.read(1), b"")
                self.assertEqual(frames.read(1), b"")
        for op in ("vdm.session", "vdm.frames"):
            with self.assertRaises(Rejected) as refused:
                guest.call(op)
            self.assertEqual(refused.exception.code, "locked")
        guest.call("test.lock", locked=False)
        with guest.request("vdm.session") as (_, control):
            again = receive(control)
            self.assertEqual(again["event"], "ready")
            self.assertEqual(again["association"], ready["association"])
            self.assertNotEqual(again["session"], ready["session"])
            with self.assertRaisesRegex(Rejected, "no matching session"):
                guest.call("vdm.frames", **identity)
