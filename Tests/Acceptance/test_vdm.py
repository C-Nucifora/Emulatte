"""Exercise the optional streams over the same socket as the base service."""

from contextlib import contextmanager
from pathlib import Path
import select
import socket
import tempfile
import unittest
from unittest.mock import patch
from uuid import UUID

from protocol import Guest, Rejected, read_exact, receive, send_json
from sim import Simulator, vdm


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

    def test_cpu_picture_has_distinct_rows_columns_and_channels(self):
        streams = vdm.VirtualWindows()
        self.assertEqual(streams.picture(1, 3, 5), bytes.fromhex(
            "285ad7ff 295ad6ff 2a5ad5ff "
            "285bd7ff 295bd6ff 2a5bd5ff "
            "285cd7ff 295cd6ff 2a5cd5ff "
            "285dd7ff 295dd6ff 2a5dd5ff "
            "285ed7ff 295ed6ff 2a5ed5ff"))
        self.assertEqual(streams.picture(7, 1, 1), bytes((24, 118, 231, 255)))
        self.assertEqual(streams.picture(0, 3, 5), bytes(60))
        self.assertEqual(vdm.VirtualWindows(blank=True).picture(1, 3, 5), bytes(60))

    def test_cpu_frames_after_input_and_resize(self):
        _, guest = self.guest(True)
        with guest.request("vdm.session") as (sock, control):
            self.assertEqual(receive(control)["event"], "pending")
            session = receive(control)["session"]
            self.assertEqual(str(UUID(session)), session)
            send_json(sock, "vdm.open", window=17, request=1, package="com.android.settings",
                      width=3, height=5, density=240, mode="cpu", ime="hide")
            identity = dict(window=17, generation=receive(control)["generation"])

            def frame(sequence, width, height, first, last):
                header = receive(frames)
                self.assertEqual(header, dict(v=1, ok=True, event="FRAME", format="RGBA8888",
                                              resource=0, sequence=sequence, width=width,
                                              height=height, bytes=width * height * 4, **identity))
                pixels = read_exact(frames, header["bytes"])
                self.assertEqual(pixels[:4], bytes(first))
                self.assertEqual(pixels[-4:], bytes(last))
                send_json(frame_sock, "vdm.release", sequence=sequence, **identity)

            with guest.request("vdm.frames", session=session, **identity) as (frame_sock, frames):
                self.assertEqual(receive(frames)["event"], "ready")
                frame(1, 3, 5, (0, 0, 0, 0), (0, 0, 0, 0))
                send_json(sock, "vdm.launch", request=2, activity="com.android.settings.Main",
                          **identity)
                self.assertEqual(receive(control)["request"], 2)
                self.assertEqual(receive(control)["event"], "top")
                frame(2, 3, 5, (40, 90, 215, 255), (42, 94, 213, 255))
                for request, action in enumerate(("down", "up"), 3):
                    send_json(sock, "vdm.key", request=request, keyCode=29, action=action, **identity)
                    self.assertEqual(receive(control)["request"], request)
                frame(3, 3, 5, (80, 180, 175, 255), (82, 184, 173, 255))
                send_json(sock, "vdm.resize", request=5, width=5, height=3, density=240, **identity)
                resized = receive(control)
                self.assertGreater(resized["generation"], identity["generation"])
                self.assertEqual(frames.read(1), b"")

            identity["generation"] = resized["generation"]
            with guest.request("vdm.frames", session=session, **identity) as (frame_sock, frames):
                self.assertEqual(receive(frames)["event"], "ready")
                # The lease sequence restarts, but the picture advances to version 3.
                frame(1, 5, 3, (120, 14, 135, 255), (124, 16, 131, 255))

    def open_window(self, sock, control):
        self.assertEqual(receive(control)["event"], "pending")
        session = receive(control)["session"]
        send_json(sock, "vdm.open", window=17, request=1, package=vdm.SETTINGS,
                  width=3, height=5, density=240, mode="cpu", ime="hide")
        return session, dict(window=17, generation=receive(control)["generation"])

    @contextmanager
    def attach(self, guest, session, identity):
        with guest.request("vdm.frames", session=session, **identity) as (client, frames):
            self.assertEqual(receive(frames), dict(v=1, ok=True, event="ready", **identity))
            yield client, frames

    def picture(self, frames, identity, sequence, version):
        header = receive(frames)
        self.assertEqual(header, dict(v=1, ok=True, event="FRAME", format="RGBA8888",
                                      resource=0, sequence=sequence, width=3, height=5,
                                      bytes=60, **identity))
        self.assertEqual(read_exact(frames, 60), vdm.VirtualWindows().picture(version, 3, 5))

    def test_idle_disconnect_and_static_reattach(self):
        _, guest = self.guest(True)
        with guest.request("vdm.session") as (sock, control):
            session, identity = self.open_window(sock, control)
            with self.attach(guest, session, identity) as (client, frames):
                self.picture(frames, identity, 1, 0)
                send_json(client, "vdm.release", sequence=1, **identity)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(frames.read(1), b"")

            # A second idle disconnect must work even without a FRAME or release.
            with self.attach(guest, session, identity) as (client, frames):
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(frames.read(1), b"")

            with self.attach(guest, session, identity) as (client, frames):
                send_json(sock, "vdm.ime", request=2, ime="local", **identity)
                self.assertEqual(receive(control)["request"], 2)
                self.picture(frames, identity, 2, 1)
                send_json(client, "vdm.release", sequence=2, **identity)

    @contextmanager
    def idle_order(self, sim, client, end_first):
        with sim.vdm.changed:
            owner = sim.vdm.session
            window = owner.windows[17]
            self.assertTrue(sim.vdm.changed.wait_for(lambda: window.peer.idle, client.gettimeout()))

        # Check at the write itself. By the time the client runs, both sockets
        # could be readable regardless of which one the guest wrote first.
        write = owner.write
        ended = []

        def observe(**reply):
            ended.append(bool(select.select([client], [], [], 0)[0]))
            write(**reply)

        with patch.object(owner, "write", observe):
            yield
        self.assertEqual(ended, [end_first])

    def test_idle_resize_and_close_in_either_order(self):
        for end_first in (False, True):
            with self.subTest(end_first=end_first):
                sim, guest = self.guest(True)
                sim.vdm.faults["end_before_ack"] = end_first
                with guest.request("vdm.session") as (sock, control):
                    session, identity = self.open_window(sock, control)
                    with self.attach(guest, session, identity) as (client, frames):
                        self.picture(frames, identity, 1, 0)
                        send_json(client, "vdm.release", sequence=1, **identity)
                        with self.idle_order(sim, client, end_first):
                            send_json(sock, "vdm.resize", request=2, width=3, height=5,
                                      density=240, **identity)
                            resized = receive(control)
                        self.assertEqual(frames.read(1), b"")
                    self.assertGreater(resized["generation"], identity["generation"])
                    identity["generation"] = resized["generation"]
                    with self.attach(guest, session, identity) as (client, frames):
                        self.picture(frames, identity, 1, 1)
                        send_json(client, "vdm.release", sequence=1, **identity)
                        with self.idle_order(sim, client, end_first):
                            send_json(sock, "vdm.close", request=3, **identity)
                            self.assertEqual(receive(control)["request"], 3)
                        self.assertEqual(frames.read(1), b"")

    def test_retired_streams_keep_their_leases_until_release_or_teardown(self):
        sim, guest = self.guest(True)
        sim.vdm.faults["end_before_ack"] = True
        with guest.request("vdm.session") as (sock, control):
            session, old = self.open_window(sock, control)
            with self.attach(guest, session, old) as (client, frames):
                self.picture(frames, old, 1, 0)
                send_json(sock, "vdm.resize", request=2, width=3, height=5, density=240, **old)
                new = dict(window=17, generation=receive(control)["generation"])
                with self.attach(guest, session, new) as (other, replacement):
                    self.picture(replacement, new, 1, 1)
                    send_json(client, "vdm.release", sequence=1, **new)
                    send_json(client, "vdm.release", sequence=1, **old)
                    self.assertEqual(frames.read(1), b"")
                    with self.assertRaisesRegex(Rejected, "busy"):
                        guest.call("vdm.frames", session=session, **new)
                    send_json(sock, "vdm.close", request=3, **new)
                    self.assertEqual(receive(control)["request"], 3)
                    self.assertFalse(select.select([other], [], [], 0)[0])
                    sock.shutdown(socket.SHUT_WR)
                    self.assertEqual(replacement.read(1), b"")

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

    def refuse(self, sock, control, op, request, **fields):
        send_json(sock, op, request=request, **fields)
        with self.assertRaises(Rejected) as refused:
            receive(control)
        self.assertEqual(refused.exception.args, ("IllegalArgumentException",))

    def test_launch_needs_the_listed_activity(self):
        sim, guest = self.guest(True)
        sim.vdm.launchers[vdm.SETTINGS] = "com.android.settings.Settings"
        listed = {app["package"]: app["activity"] for app in guest.call("list")["apps"]}
        self.assertEqual(listed[vdm.SETTINGS], "com.android.settings.Settings")
        with guest.request("vdm.session") as (sock, control):
            _, identity = self.open_window(sock, control)
            window = sim.vdm.session.windows[17]
            wrong = (vdm.SETTINGS + ".Main", ".Main", "", 7, None, listed[vdm.PACKAGES[0]])
            for request, activity in enumerate(wrong, 2):
                with self.subTest(activity=activity):
                    self.refuse(sock, control, "vdm.launch", request, activity=activity, **identity)
            self.refuse(sock, control, "vdm.launch", 8, **identity)
            self.assertEqual(window.version, 0)

            # The next reply follows the refusals directly, so none of them sent an event.
            send_json(sock, "vdm.launch", request=9, activity=listed[vdm.SETTINGS], **identity)
            self.assertEqual(receive(control)["request"], 9)
            event = receive(control)
            self.assertEqual((event["event"], event["activity"]), ("top", listed[vdm.SETTINGS]))
            self.assertEqual(window.version, 1)

    def test_launch_can_draw_without_confirming_the_requested_package(self):
        other = vdm.PACKAGES[0]
        for faults in (dict(no_top=True), dict(top_package=other)):
            with self.subTest(faults=faults):
                sim, guest = self.guest(True)
                sim.vdm.faults.update(faults)
                with guest.request("vdm.session") as (sock, control):
                    session, identity = self.open_window(sock, control)
                    with self.attach(guest, session, identity) as (client, frames):
                        self.picture(frames, identity, 1, 0)
                        send_json(client, "vdm.release", sequence=1, **identity)
                        send_json(sock, "vdm.launch", request=2, activity=vdm.SETTINGS + ".Main",
                                  **identity)
                        reply = receive(control)
                        self.assertEqual(reply["request"], 2)
                        self.picture(frames, identity, 2, 1)
                        send_json(client, "vdm.release", sequence=2, **identity)
                        # Close gives us a definite next reply even when no top event arrives.
                        send_json(sock, "vdm.close", request=3, **identity)
                        if "top_package" in faults:
                            self.assertEqual(receive(control), dict(
                                v=1, ok=True, event="top", package=other, activity=other + ".Main",
                                display=reply["display"], **identity))
                        self.assertEqual(receive(control), dict(reply, request=3))
                        self.assertEqual(frames.read(1), b"")
                        self.assertFalse(sim.vdm.session.windows)

    def open_another(self, sock, control, window, request, package=vdm.SETTINGS):
        send_json(sock, "vdm.open", window=window, request=request, package=package,
                  width=3, height=5, density=240, mode="cpu", ime="hide")
        return dict(window=window, generation=receive(control)["generation"])

    def start(self, sock, control, op, request, identity, **fields):
        """Expect the successful reply first, then return the one event for the launch."""
        send_json(sock, op, request=request, **identity, **fields)
        reply = receive(control)
        self.assertEqual(reply, dict(v=1, ok=True, request=request, display=reply["display"],
                                     **identity))
        event = receive(control)
        self.assertEqual({k: event[k] for k in ("window", "generation", "display")},
                         dict(display=reply["display"], **identity))
        self.assertEqual((event["package"], event["activity"]),
                         (vdm.SETTINGS, vdm.SETTINGS + ".Main"))
        return event

    def test_accepted_launch_can_still_be_blocked(self):
        for fault in ("ticket", "no ticket"):
            with self.subTest(fault=fault):
                sim, guest = self.guest(True)
                sim.vdm.faults["block_launch"] = fault
                activity = vdm.SETTINGS + ".Main"
                with guest.request("vdm.session") as (sock, control):
                    session, identity = self.open_window(sock, control)
                    with self.attach(guest, session, identity) as (client, frames):
                        self.picture(frames, identity, 1, 0)
                        send_json(client, "vdm.release", sequence=1, **identity)
                        event = self.start(sock, control, "vdm.launch", 2, identity,
                                           activity=activity)
                        self.assertEqual(event["event"], "blocked")
                        self.assertEqual("ticket" in event, fault == "ticket")

                        # The next message is the next reply, so no top event came between.
                        # The next picture is the first change after the empty display.
                        send_json(sock, "vdm.ime", request=3, ime="local", **identity)
                        self.assertEqual(receive(control)["request"], 3)
                        self.picture(frames, identity, 2, 1)
                        send_json(client, "vdm.release", sequence=2, **identity)

                        sim.vdm.faults.clear()
                        event = self.start(sock, control, "vdm.launch", 4, identity,
                                           activity=activity)
                        self.assertEqual(event["event"], "top")
                        self.picture(frames, identity, 3, 2)

    def block(self, sim, sock, control, request, identity):
        sim.vdm.faults["block_launch"] = "ticket"
        event = self.start(sock, control, "vdm.launch", request, identity,
                           activity=vdm.SETTINGS + ".Main")
        sim.vdm.faults.clear()
        return event["ticket"]

    def test_replay_ticket_scope_and_single_use(self):
        sim, guest = self.guest(True)
        with guest.request("vdm.session") as (sock, control):
            _, source = self.open_window(sock, control)
            ticket = self.block(sim, sock, control, 2, source)
            target = self.open_another(sock, control, 18, 3)
            other = self.open_another(sock, control, 19, 4, vdm.PACKAGES[0])

            # A refused replay must not use up the ticket.
            self.refuse(sock, control, "vdm.replay", 5, ticket=ticket, **source)
            self.refuse(sock, control, "vdm.replay", 6, ticket=ticket, **other)
            stale = dict(target, generation=target["generation"] + 100)
            self.refuse(sock, control, "vdm.replay", 7, ticket=ticket, **stale)
            self.refuse(sock, control, "vdm.replay", 8, ticket="unknown", **target)
            self.refuse(sock, control, "vdm.replay", 9, **target)

            # The ticket belongs to the window, so a new generation does not end it.
            send_json(sock, "vdm.resize", request=10, width=5, height=3, density=240, **source)
            source["generation"] = receive(control)["generation"]
            self.refuse(sock, control, "vdm.replay", 11, ticket=ticket, **source)
            event = self.start(sock, control, "vdm.replay", 12, target, ticket=ticket)
            self.assertEqual(event["event"], "top")
            self.refuse(sock, control, "vdm.replay", 13, ticket=ticket, **target)

    def test_blocked_replay_moves_to_a_new_ticket(self):
        sim, guest = self.guest(True)
        with guest.request("vdm.session") as (sock, control):
            _, source = self.open_window(sock, control)
            first = self.block(sim, sock, control, 2, source)
            target = self.open_another(sock, control, 18, 3)
            sim.vdm.faults["block_launch"] = "ticket"
            event = self.start(sock, control, "vdm.replay", 4, target, ticket=first)
            self.assertEqual(event["event"], "blocked")
            sim.vdm.faults.clear()
            self.assertNotEqual(event["ticket"], first)
            self.refuse(sock, control, "vdm.replay", 5, ticket=first, **target)
            # The second block came from the target window, so only the source can take it.
            self.refuse(sock, control, "vdm.replay", 6, ticket=event["ticket"], **target)
            event = self.start(sock, control, "vdm.replay", 7, source, ticket=event["ticket"])
            self.assertEqual(event["event"], "top")

    def test_tickets_end_on_dismiss_close_and_disconnect(self):
        sim, guest = self.guest(True)
        with guest.request("vdm.session") as (sock, control):
            _, source = self.open_window(sock, control)
            dismissed = self.block(sim, sock, control, 2, source)
            closed = self.block(sim, sock, control, 3, source)
            target = self.open_another(sock, control, 18, 4)
            kept = self.block(sim, sock, control, 5, target)
            lost = self.block(sim, sock, control, 6, target)

            send_json(sock, "vdm.dismiss", request=7, ticket=dismissed)
            self.assertEqual(receive(control), dict(v=1, ok=True, request=7))
            self.refuse(sock, control, "vdm.replay", 8, ticket=dismissed, **target)

            send_json(sock, "vdm.close", request=9, **source)
            self.assertEqual(receive(control)["request"], 9)
            self.refuse(sock, control, "vdm.replay", 10, ticket=closed, **target)
            # Reusing the window number does not bring its tickets back.
            source = self.open_another(sock, control, 17, 11)
            self.refuse(sock, control, "vdm.replay", 12, ticket=closed, **target)
            event = self.start(sock, control, "vdm.replay", 13, source, ticket=kept)
            self.assertEqual(event["event"], "top")
            sock.shutdown(socket.SHUT_WR)
            self.assertEqual(control.read(1), b"")

        with guest.request("vdm.session") as (sock, control):
            self.assertEqual(receive(control)["event"], "ready")
            source = self.open_another(sock, control, 17, 1)
            target = self.open_another(sock, control, 18, 2)
            fresh = self.block(sim, sock, control, 3, source)
            self.assertNotIn(fresh, (dismissed, closed, kept, lost))
            self.refuse(sock, control, "vdm.replay", 4, ticket=lost, **target)
            event = self.start(sock, control, "vdm.replay", 5, target, ticket=fresh)
            self.assertEqual(event["event"], "top")
