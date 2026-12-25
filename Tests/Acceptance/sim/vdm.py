"""Virtual window streams shared by the acceptance simulator and the gate fixture."""

import json
import socket
import struct
import threading
import uuid

SETTINGS = "com.android.settings"
PACKAGES = ("net.gsantner.markor", "org.cromite.cromite", SETTINGS)


def receive(stream):
    size, = struct.unpack(">I", stream.read(4))
    return json.loads(stream.read(size))


class Window:
    def __init__(self, command, generation):
        self.id, self.package, self.mode = command["window"], command["package"], command["mode"]
        self.width, self.height = command["width"], command["height"]
        self.generation, self.display = generation, 100 + generation
        # Version 0 is the empty display. Each later version is a new picture.
        self.version, self.backs, self.closed = 0, 0, False
        self.dragging = False
        self.peer, self.sequence = None, 0


class Session:
    def __init__(self, name, connection, stream):
        self.id, self.connection, self.stream = name, connection, stream
        self.windows, self.tickets, self.alive = {}, {}, True
        self.frames = set()
        self.writing = threading.Lock()

    def write(self, **fields):
        payload = json.dumps(dict(v=1, ok="error" not in fields, **fields)).encode()
        with self.writing:
            try:
                self.connection.sendall(struct.pack(">I", len(payload)) + payload)
            except (OSError, ValueError):
                pass



class VirtualWindows:
    def __init__(self, **faults):
        self.faults = faults
        self.changed = threading.Condition()
        self.session, self.sessions, self.generation = None, 0, 0
        self.drags = []
        self.associated = False
        self.locked = False

    def lock(self, locked):
        with self.changed:
            self.locked = locked
            if locked and self.session and self.session.alive:
                self.disconnect(self.session)

    def disconnect(self, session):
        session.alive = False
        for peer in [session, *session.frames]:
            try:
                peer.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        self.changed.notify_all()

    def serve(self, peer, request):
        if request["op"] == "vdm.session":
            self.control(peer)
        else:
            self.frames(peer, request)

    def control(self, peer):
        with self.changed:
            if self.locked:
                return peer.write(error="locked", code="locked")
            if self.session and self.session.alive:
                return peer.write(error="VDM session already active")
            self.sessions += 1
            peer.id = str(uuid.uuid4())
            self.session = session = peer
        try:
            if not self.associated:
                session.write(event="pending")
                if self.faults.get("decline"):
                    return session.write(error="IllegalStateException")
                self.associated = True
            if self.faults.get("denied"):
                return session.write(error="SecurityException",
                                     detail="Requires CREATE_VIRTUAL_DEVICE permission")
            session.write(event="ready", session=session.id, association=12,
                          device=self.sessions)
            while True:
                try:
                    command = receive(session.stream)
                except (OSError, ValueError, struct.error):
                    return
                with self.changed:
                    self.apply(session, command)
                    self.changed.notify_all()
        finally:
            with self.changed:
                self.disconnect(session)

    def apply(self, session, command):
        op, request = command["op"], command["request"]
        if op not in {"vdm.open", "vdm.launch", "vdm.replay", "vdm.dismiss", "vdm.touch",
                      "vdm.key", "vdm.ime", "vdm.resize", "vdm.close"}:
            return session.write(request=request, error="IllegalArgumentException")
        if op == "vdm.open":
            if command["window"] in session.windows:
                return session.write(request=request, error="IllegalArgumentException")
            self.generation += 1
            window = session.windows[command["window"]] = Window(command, self.generation)
        elif op == "vdm.dismiss":
            session.tickets.pop(command["ticket"], None)
            return session.write(request=request)
        else:
            window = session.windows.get(command["window"])
            if not window or window.generation != command["generation"]:
                return session.write(request=request, error="IllegalArgumentException")
        events = []
        if op in ("vdm.launch", "vdm.replay"):
            if op == "vdm.replay" and session.tickets.pop(command["ticket"], None) != window.package:
                return session.write(request=request, error="IllegalArgumentException")
            events.append(dict(event="top", package=window.package,
                               activity=window.package + ".Main"))
            window.version += 1
        elif op == "vdm.touch":
            if command["action"] == "move":
                window.dragging = True
            elif command["action"] == "up":
                if window.dragging:
                    self.drags.append((window.id, window.package))
                    if window.package == SETTINGS and not self.faults.get("no_scroll"):
                        window.version += 1
                else:
                    window.version += 1
                window.dragging = False
        elif op == "vdm.key" and command["action"] == "up":
            window.backs += command["keyCode"] == 4
            # The first Back only clears the address bar. The second one leaves the app.
            if window.backs >= 2 and not self.faults.get("stuck"):
                events.append(dict(event="empty"))
            elif command["keyCode"] != 4:
                window.version += 1
        elif op == "vdm.ime":
            window.version += 1
        elif op == "vdm.resize":
            self.generation += 1
            window.peer, window.sequence = None, 0
            window.generation, window.version = self.generation, window.version + 1
            window.width, window.height = command["width"], command["height"]
        elif op == "vdm.close":
            window.closed = True
            del session.windows[window.id]
        header = dict(window=window.id, generation=window.generation, display=window.display)
        session.write(request=request, **header)
        for event in events:
            session.write(**event, **header)

    def frames(self, peer, request):
        with self.changed:
            if self.locked:
                return peer.write(error="locked", code="locked")
            session = self.session
            if not session or not session.alive or session.id != request["session"]:
                return peer.write(error="no matching session")
            window = session.windows.get(request["window"])
            if not window:
                return peer.write(error="unknown window")
            if window.peer or window.generation != request["generation"]:
                return peer.write(error="stale or busy frame stream")
            window.peer = peer
            session.frames.add(peer)
        try:
            self.publish(session, window, peer, request["generation"])
        finally:
            with self.changed:
                session.frames.discard(peer)
                if window.peer is peer:
                    window.peer = None

    def publish(self, session, window, peer, generation):
        identity = dict(window=window.id, generation=generation)
        peer.write(event="ready", **identity)
        sent = -1
        while True:
            with self.changed:
                self.changed.wait_for(lambda: window.version != sent or window.closed
                                      or window.generation != generation or not session.alive)
                if window.closed or window.generation != generation or not session.alive:
                    return
                sent, size = window.version, (window.width, window.height)
                window.sequence += 1
                sequence = window.sequence
            header = dict(event="FRAME", sequence=sequence, width=size[0], height=size[1],
                          format="RGBA8888", **identity)
            if window.mode == "gpu":
                if self.faults.get("gpu_fail"):
                    return peer.write(error="frame acquisition failed", code=-4, **identity)
                peer.write(resource=7000 + sequence, bytes=0, **header)
            else:
                pixels = self.picture(sent, *size)
                peer.write(resource=0, bytes=len(pixels), **header)
                peer.connection.sendall(pixels)
            while True:
                release = receive(peer.stream)
                if release["op"] != "vdm.release":
                    raise ValueError("unexpected release")
                if all(release.get(k) == v for k, v in dict(sequence=sequence, **identity).items()):
                    break

    def picture(self, version, width, height):
        if version == 0 or self.faults.get("blank"):
            return bytes(width * height * 4)
        # Red tracks columns, green tracks rows and blue always differs from red.
        # Build the horizontal pattern once and replace only green for each row.
        row = bytearray(b"\x00\x00\x00\xff") * width
        row[0::4] = bytes((x + version * 40) & 255 for x in range(width))
        row[2::4] = bytes(255 - red for red in row[0::4])
        pixels = bytearray()
        for y in range(height):
            row[1::4] = bytes([(y + version * 90) & 255]) * width
            pixels.extend(row)
        return bytes(pixels)
