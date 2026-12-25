"""Virtual window streams shared by the acceptance simulator and the gate fixture."""

import json
import select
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
        self.version, self.sent = 0, -1
        self.backs = 0
        self.dragging = False
        self.peer, self.sequence = None, 0
        # Tickets for launches blocked here. They only replay into another window.
        self.tickets = set()

    def retire(self):
        # An outstanding frame keeps its connection until release or disconnect.
        peer, self.peer = self.peer, None
        if peer and peer.idle:
            return peer


class Session:
    def __init__(self, name, connection, stream):
        self.id, self.connection, self.stream = name, connection, stream
        self.windows, self.tickets, self.alive = {}, {}, True
        self.frames = set()
        self.writing = threading.Lock()
        self.idle = False

    def stop(self):
        try:
            self.connection.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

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
        self.launchers = {}
        self.changed = threading.Condition()
        self.session, self.sessions, self.generation = None, 0, 0
        self.drags = []
        # Count across sessions so that an old ticket never names a new one.
        self.issued = 0
        self.associated = False
        self.locked = False

    def launcher(self, package):
        return self.launchers.get(package, package + ".Main")

    def lock(self, locked):
        with self.changed:
            self.locked = locked
            if locked and self.session and self.session.alive:
                self.disconnect(self.session)

    def disconnect(self, session):
        session.alive = False
        for peer in [session, *session.frames]:
            peer.stop()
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
        idle = None
        if op in ("vdm.launch", "vdm.replay"):
            # Every simulated app exports one launcher, under the name the list operation gives.
            activity = self.launcher(window.package)
            if op == "vdm.launch" and command.get("activity") != activity:
                return session.write(request=request, error="IllegalArgumentException")
            if op == "vdm.replay":
                # Like LaunchTokens, a refused replay keeps the ticket for the right window.
                ticket = command.get("ticket")
                if ticket in window.tickets or session.tickets.get(ticket) != window.package:
                    return session.write(request=request, error="IllegalArgumentException")
                del session.tickets[ticket]
            blocked = self.faults.get("block_launch")
            if blocked:
                # Android accepts the start, then its window policy refuses the activity.
                # The display keeps its picture and no top activity follows.
                event = dict(event="blocked", package=window.package, activity=activity)
                if blocked == "ticket":
                    self.issued += 1
                    event["ticket"] = ticket = f"blocked-{self.issued}"
                    session.tickets[ticket] = window.package
                    window.tickets.add(ticket)
                events.append(event)
            else:
                window.version += 1
                if not self.faults.get("no_top"):
                    package = self.faults.get("top_package", window.package)
                    events.append(dict(event="top", package=package, activity=self.launcher(package)))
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
            idle = window.retire()
            self.generation += 1
            window.sequence = 0
            window.generation, window.version = self.generation, window.version + 1
            window.width, window.height = command["width"], command["height"]
        elif op == "vdm.close":
            idle = window.retire()
            del session.windows[window.id]
            for ticket in window.tickets:
                session.tickets.pop(ticket, None)
        if window.peer and window.peer.idle and window.sent != window.version:
            # Queue one wakeup. The reader takes the latest version when it runs.
            window.peer.idle = False
            window.peer.wake_write.sendall(b"x")
        header = dict(window=window.id, generation=window.generation, display=window.display)
        if idle and self.faults.get("end_before_ack"):
            idle.stop()
            idle = None
        session.write(request=request, **header)
        if idle:
            idle.stop()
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
            peer.wake_read, peer.wake_write = socket.socketpair()
            window.peer = peer
            session.frames.add(peer)
        try:
            self.publish(session, window, peer, request["generation"])
        finally:
            with self.changed:
                session.frames.discard(peer)
                if window.peer is peer:
                    window.peer = None
                peer.wake_read.close()
                peer.wake_write.close()
                self.changed.notify_all()

    def publish(self, session, window, peer, generation):
        identity = dict(window=window.id, generation=generation)
        peer.write(event="ready", **identity)
        # Like the native reader, wait for a picture or for the client to leave.
        ready = select.poll()
        ready.register(peer.connection, select.POLLIN)
        ready.register(peer.wake_read, select.POLLIN)
        while True:
            with self.changed:
                if window.peer is not peer or not session.alive:
                    return
                idle = window.sent == window.version
                if idle:
                    peer.idle = True
                    self.changed.notify_all()
                else:
                    window.sent = sent = window.version
                    size = window.width, window.height
                    window.sequence += 1
                    sequence = window.sequence
            if idle:
                if any(fd == peer.connection.fileno() for fd, _ in ready.poll()):
                    return
                peer.wake_read.recv(1)
                continue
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
