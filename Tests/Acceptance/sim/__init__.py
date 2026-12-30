"""A local Emulatte peer for protocol tests. No VM or Android image required."""

from contextlib import ExitStack
import hashlib
import json
import math
import mmap
import os
from pathlib import Path
import re
import secrets
import socketserver
import struct
import threading
import time

from .connections import Connections, may_ask, may_run
from .guest import Android
from .vdm import PACKAGES, Session, VirtualWindows
from frames import Unavailable, open_shm, shm_library
import passed


class Screen:
    """Publish one flat frame, then a pattern which changes on touch."""

    def __init__(self, port, generation, width, height, hz):
        self.port = port
        self.display = 7 * port + generation
        self.width, self.height = width, height
        self.hz = hz
        self.name = "/emu-" + secrets.token_hex(8)
        self.sequence = 0
        self.next_frame = 0
        self.pattern = False
        self.touched = False
        self.transition = False
        self.editor = False
        self.text = ""
        self.density = 320
        self.rotation = 0
        self.package = None
        self.behaviour = None
        self.slot = (width * height * 4 + 16383) & ~16383
        length = 16384 + 3 * self.slot
        fd = open_shm(self.name, os.O_RDWR | os.O_CREAT | os.O_EXCL)
        try:
            os.ftruncate(fd, length)
            self.data = mmap.mmap(fd, length)
        except BaseException:
            shm_library().shm_unlink(self.name.encode())
            raise
        finally:
            os.close(fd)
        fmt = generation % 2
        self.layout = (f"frames {port} {generation} {width} {height} "
                       f"{4 * width} {fmt} shm:{self.name}")
        struct.pack_into("<4s9I", self.data, 0, b"AVOF", 1, generation, width, height,
                         4 * width, fmt, 3, 16384, self.slot)
        self.background = b"\x10\x20\x30\0" * (width * height)

    def close(self):
        self.data.close()
        shm_library().shm_unlink(self.name.encode())

    def describe(self):
        return dict(port=self.port, id=self.display, width=self.width, height=self.height,
                    rotation=self.rotation, density=self.density, uniqueID=f"test:{self.port}")

    def paint(self):
        if self.behaviour == "changing":
            self.touched = not self.touched
        self.sequence += 1
        index = self.sequence % 3
        offset = 16384 + index * self.slot
        self.data[offset:offset + len(self.background)] = self.background
        if self.transition:
            # Grey launch surface with a bright system bar and a slight gradient.
            middle = len(self.background) // 8
            self.data[offset:offset + len(self.background)] = (
                b"\x80" * (4 * middle) + b"\x81" * (len(self.background) - 4 * middle))
            self.data[offset:offset + self.width * 4] = b"\xff" * (self.width * 4)
            self.transition = self.behaviour == "transition"
        elif self.pattern:
            center = offset + (self.width * (self.height // 2) + self.width // 2) * 4
            pixel = b"\x99\xaa\xbb\xff" if self.touched else b"\xff" * 4
            self.data[offset:offset+4] = pixel
            # The corner is cropped out. Give the app a visible stroke.
            self.data[center-4:center+8] = pixel * 3
            if self.behaviour == "exit":
                self.pattern = False
                self.package = None
        struct.pack_into("<I", self.data, 40, index)
        struct.pack_into("<Q", self.data, 48, self.sequence)
        self.next_frame = time.monotonic() + 1 / self.hz
        return f"frame {self.port} {self.sequence}"


class DropReply(Exception):
    """Close this control connection after handling a command, before sending its reply."""


class Control(socketserver.StreamRequestHandler):
    def handle(self):
        sim = self.server.sim
        # The display of the window this was passed for. None for everybody else.
        window = getattr(self.server, "window", None)
        if not hasattr(self.server, "window"):
            sim.named("control")
        if window is not None:
            with sim.lock:
                sim.windows[self.wfile] = window
        subscribed = False
        try:
            for line in self.rfile:
                if subscribed:
                    return  # A subscription accepts no more commands.
                with sim.lock:
                    try:
                        command = line.decode().strip()
                        if window is not None and not may_run(window, command):
                            self.wfile.write(b"error not allowed\n")
                        elif command.partition(" ")[0] in sim.unsupported:
                            self.wfile.write(b"error unknown command\n")
                        elif command.split()[:1] == ["subscribe"]:
                            subscribed = sim.subscribe(self.wfile, command)
                            if not subscribed:
                                return
                        else:
                            sim.received(command, window)
                            body = sim.command(command)
                            self.wfile.write(b"ok\n" if body is None else f"ok {body}\n".encode())
                    except Unavailable:
                        self.wfile.write(b"error simulator lacks shared memory\n")
                    except (ValueError, KeyError, OSError) as error:
                        self.wfile.write(f"error {error}\n".encode())
        except DropReply:
            return
        except ConnectionError:
            # A window can close its subscription with frames still in flight.
            return
        finally:
            with sim.lock:
                sim.unsubscribe(self.wfile)
                sim.windows.pop(self.wfile, None)


class Service(socketserver.StreamRequestHandler):
    def send(self, payload):
        self.wfile.write(struct.pack(">I", len(payload)) + payload)

    def read(self):
        length, = struct.unpack(">I", self.rfile.read(4))
        if not 0 < length <= 1 << 20:
            raise ValueError("Bad guest frame length")
        request = json.loads(self.rfile.read(length))
        if request["v"] != 1:
            raise ValueError("Expected protocol v1")
        return request

    def reply(self, fields):
        self.send(json.dumps({"v": 1, "ok": True, **fields}).encode())

    def stream(self, req):
        op = req["op"]
        sim = self.server.sim
        try:
            with sim.lock:
                failure = sim.watch(req, self)
                if failure:
                    self.reply(failure)
                    return
            if op == "text.attach":
                while True:
                    try:
                        operation = self.read()
                    except (struct.error, ValueError, KeyError):
                        return
                    with sim.lock:
                        if not sim.type_operation(self, operation):
                            return
            else:
                self.rfile.read(1)
        finally:
            with sim.lock:
                sim.watchers[op].discard(self)

    def handle(self):
        try:
            self.serve()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def serve(self):
        sim = self.server.sim
        window = getattr(self.server, "window", None)
        if not hasattr(self.server, "window"):
            sim.named("guest")
        if self.rfile.readline() != b"CONNECT 5701\n":
            return
        if sim.guest_closed:
            self.wfile.write(b"ERROR connect: connection refused\n")
            return
        self.wfile.write(b"OK 1024\n")
        try:
            req = self.read()
            op = req["op"]
            sim.operations.append(op)
            if window is not None:
                with sim.lock:
                    allowed = may_ask(sim, window, req)
                if not allowed:
                    # Match GuestAccess.denied(), including while a window is
                    # waiting for Android to discover its display.
                    self.reply(dict(ok=False, error="unknown operation"))
                    return
            if op in ("vdm.session", "vdm.frames"):
                if sim.vdm is None:
                    self.reply(dict(ok=False, error="unknown operation"))
                else:
                    sim.vdm.serve(Session(None, self.connection, self.rfile), req)
                return
            denial = sim.deny(op, req)
            if denial:
                self.reply(denial)
                return
            if op in ("clipboard.watch", "displays.watch", "notifications.watch",
                      "folder.attach", "text.attach", "a11y.connect", "a11y.watch"):
                self.stream(req)
                return
            if op == "install":
                if not req["parts"]:
                    raise ValueError("Empty parts")
                parts = []
                for part in req["parts"]:
                    data = self.rfile.read(part["size"])
                    if len(data) != part["size"]:
                        raise ValueError("Short install")
                    if req.get("package"):
                        parts.append((part["name"], hashlib.sha256(data).hexdigest()))
                if parts:
                    with sim.lock:
                        sim.installed[req["package"]] = parts
                reply = {}
            elif op in ("file.import", "obb.import"):
                if "/" in req["name"] or req["size"] < 0:
                    raise ValueError("Bad file")
                data = self.rfile.read(req["size"])
                if len(data) != req["size"]:
                    raise ValueError("Short file")
                if op == "obb.import":
                    reply = sim.request(op, dict(req, data=data))
                else:
                    sim.downloads[req["name"]] = data
                    sim.imported = (req["name"], data)
                    reply = dict(name=req["name"], size=len(data),
                                 sha256=hashlib.sha256(data).hexdigest())
            elif op == "diagnostics.log":
                if sim.log_clock() < sim.next_log:
                    self.reply(dict(ok=False, code="log_cooldown", error="Wait for the reader"))
                    return
                if "log_interrupted" in sim.faults:
                    sim.faults.remove("log_interrupted")
                    sim.next_log = sim.log_clock() + 360
                    self.reply(dict(ok=False, error="Android log unavailable."))
                    return
                self.reply({})
                self.send(b"2026-01-01T00:00:00Z system 42 42 I Test: ready\n")
                self.send(b"2026-01-01T00:00:01Z main 43 43 W Test: simulated warning\n")
                self.send(b"")
                if "log_no_final" in sim.faults:
                    return
                if "log_cooldown" in sim.faults:
                    sim.next_log = sim.log_clock() + 60
                reply = {}
            elif op == "file.export":
                name, data = sim.imported
                self.send(json.dumps(dict(v=1, ok=True, name=name)).encode())
                if self.read()["op"] != "file.accept":
                    return
                for i in range(0, len(data), 65536):
                    self.send(data[i:i+65536])
                self.send(b"")
                reply = {}
            else:
                with sim.lock:
                    reply = sim.request(op, req)
            result = {"v": 1, "ok": True, **reply}
        except (ValueError, KeyError, struct.error) as error:
            result = dict(v=1, ok=False, error=str(error))
        try:
            self.send(json.dumps(result).encode())
        except (BrokenPipeError, ConnectionResetError):
            pass  # The client cancelled while the guest was handling the request.


class Simulator(Android):
    app = dict(package="local.emulatte.lime", activity="local.emulatte.lime.DisplayActivity",
               label="Lime")

    def __init__(self, runtime, *, primary=False, icons=False, faults=(), unsupported=(), vdm=False):
        super().__init__()
        self.primary = primary
        # The UI smoke driver makes iconless launchers. Installing an icon
        # would replace their signed contents while the driver opens them.
        self.icons = icons
        self.faults = set(faults)
        self.unsupported = set(unsupported)
        self.operations = []
        self.inputs = {}
        self.runtime = Path(runtime)
        self.stack = ExitStack()
        self.lock = threading.RLock()
        self.stop = threading.Event()
        self.changed = threading.Event()
        self.subscribers = {}
        # The display of each control connection that belongs to a window.
        self.windows = {}
        self.guest_closed = False
        self.screens = {}
        self.generation = 0
        self.paused = None
        self.hold_launches = False
        self.locked = False
        self.commands = []
        self.clipboard = None
        self.launches = []
        self.log_clock = time.monotonic
        self.next_log = 0
        self.behaviours = {}
        self.vdm = VirtualWindows() if vdm else None
        self.installed = dict.fromkeys(PACKAGES, b"") if vdm else {}

    def __enter__(self):
        with ExitStack() as stack:
            for name, handler in (("control.sock", Control), ("vsock.sock", Service)):
                path = self.runtime / name
                server = socketserver.ThreadingUnixStreamServer(str(path), handler)
                server.sim = self
                stack.callback(path.unlink)
                stack.callback(server.server_close)
                thread = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
                thread.start()
                stack.callback(server.shutdown)
            if self.vdm:
                stack.callback(self.vdm.lock, True)
            painter = threading.Thread(target=self.publish, daemon=True)
            painter.start()
            stack.callback(painter.join)
            stack.callback(self.changed.set)
            stack.callback(self.stop.set)
            self.stack = stack.pop_all()
        return self

    def __exit__(self, *exc):
        self.stack.close()
        for screen in self.screens.values():
            screen.close()

    def serve_channel(self, channel):
        """Take connections from the app until it closes its end."""
        Connections(self, channel, Control, Service).run()

    def passed(self, kind, role, display, lease):
        """The app passed a connection. For tests that want to know."""

    def named(self, kind):
        """Somebody connected to a socket by name."""

    def received(self, command, window):
        """A control command arrived. Only a passed window connection has a display port."""

    def hears(self, stream, word):
        """A window only gets events about its display, and the pause."""
        return stream not in self.windows or word in passed.PASSED["windowEvents"]

    def subscribe(self, stream, command):
        args = command.split()[1:]
        displays = None if not args else set() if args == ["none"] else set(map(int, args))
        if displays and any(port not in range(16) for port in displays):
            raise ValueError("No such display")
        stream.write(b"ok\n")
        self.subscribers[stream] = displays
        for screen in self.screens.values():
            if screen.sequence and (displays is None or screen.port in displays):
                stream.write((screen.layout + "\n").encode())
        return True

    def unsubscribe(self, stream):
        self.subscribers.pop(stream, None)

    def event(self, line):
        words = line.split()
        port = int(words[1]) if words[0] in ("frame", "frames", "frames-off") else None
        for subscriber, displays in list(self.subscribers.items()):
            if port is not None and displays is not None and port not in displays:
                continue
            if not self.hears(subscriber, words[0]):
                continue
            try:
                subscriber.write((line + "\n").encode())
            except OSError:
                self.unsubscribe(subscriber)

    def paint(self, screen):
        frame = screen.paint()
        if screen.sequence == 1:
            self.event(screen.layout)
            self.changed.set()
        self.event(frame)

    def publish(self):
        while not self.stop.is_set():
            with self.lock:
                if self.stop.is_set():
                    return
                self.changed.clear()
                delay = None
                if self.paused is None and self.screens:
                    active = [s for s in self.screens.values() if s.next_frame is not None]
                    for screen in active:
                        if time.monotonic() >= screen.next_frame:
                            self.paint(screen)
                    if active:
                        delay = min(s.next_frame for s in active) - time.monotonic()
            self.changed.wait(delay)

    def set_input(self, op, args):
        if op == "gamepad":
            if len(args) != 9 or not all(re.fullmatch(r"-?[0-9]+", v) for v in args):
                raise ValueError("Bad gamepad report")
        elif op == "microphone":
            if args not in (["on"], ["off"]):
                raise ValueError("Bad microphone switch")
        elif args != ["off"]:
            values = list(map(float, args))
            if not all(map(math.isfinite, values)):
                raise ValueError("Non-finite input")
            if op == "motion":
                if len(values) != 9:
                    raise ValueError("Bad motion")
            elif not (2 <= len(values) <= 6 and abs(values[0]) <= 90 and abs(values[1]) <= 180):
                raise ValueError("Bad location")
        self.inputs[op] = " ".join(args)

    def command(self, line):
        self.commands.append(line)
        op, *args = line.split()
        if op == "features" and not args:
            words = {"motion": "motion", "stats": "stats", "subscribe-displays": "subscribe"}
            return " ".join(word for word, command in words.items() if command not in self.unsupported)
        if op == "stats" and not args:
            return "cpu0.mmio=1 disk.flushes=0 disk.flush_us=0 disk.syncs=0 net.tcp=0 net.udp=0"
        if op in ("motion", "location", "microphone", "gamepad"):
            self.set_input(op, args)
        elif op == "pause" and not args:
            if self.paused is None:
                self.paused = time.monotonic()
                self.changed.set()
                self.event("paused")
        elif op == "resume" and not args:
            if self.paused is not None:
                duration = time.monotonic() - self.paused
                self.paused = None
                self.changed.set()
                millis = 0 if "zero_pause" in self.faults else int(duration * 1000)
                self.event(f"resumed {millis}")
        elif op == "display" and args:
            port = int(args[0])
            if port not in range(16):
                raise ValueError("No such display")
            off = args[1:] == ["off"]
            if not off:
                if len(args) not in (3, 4):
                    raise ValueError("Bad display mode")
                width, height = map(int, args[1:3])
                hz = int(args[3]) if len(args) == 4 else 60
                if not (64 <= width <= 8192 and 64 <= height <= 8192 and 24 <= hz <= 240):
                    raise ValueError("Bad display mode")
            self.changed.set()
            previous = self.screens.pop(port, None)
            if previous:
                previous.close()
            if off:
                self.display_event()
                if previous and previous.sequence:
                    self.event(f"frames-off {port}")
                return
            self.generation += 1
            screen = Screen(port, self.generation, width, height, hz)
            self.screens[port] = screen
            self.display_event()
            if "idle" in self.faults and not (previous and previous.sequence):
                screen.next_frame = None
            else:
                self.paint(screen)
        elif op == "touch" and args:
            port = int(args[0])
            if port not in range(16) or any(not re.fullmatch(r"[0-9]+:[0-9]+:[0-9]+", point)
                                            for point in args[1:]):
                raise ValueError("Bad touch")
            # Launchers release stale contacts before plugging in a display.
            if len(args) > 1 and port in self.screens:
                screen = self.screens[port]
                screen.touched = not screen.touched
                screen.editor = True
                self.paint(screen)
        elif op == "key" and len(args) == 2 and args[1] in ("0", "1"):
            self.key(int(args[0]), args[1] == "1")
        else:
            raise ValueError("unknown command: " + line)

    def request(self, op, req):
        if op == "list":
            return dict(sdk=37, apps=self.launcher_entries(), fixture="acceptance")
        if op == "displays":
            return dict(displays=self.displays())
        if op == "launch":
            if self.locked:
                return dict(ok=False, code="locked", error="Unlock Android System to launch apps.")
            for screen in self.screens.values():
                package = req["package"]
                if screen.display != req["display"]:
                    continue
                if package in self.installed and req["activity"] == self.installed_activity(package):
                    behaviour = self.behaviours.get(package, "static")
                elif package == self.app["package"] and req["activity"] == self.app["activity"]:
                    behaviour = "transition" if "frozen" in self.faults else "static"
                else:
                    continue
                self.launches.append(screen.display)
                screen.package = package
                screen.behaviour = behaviour
                screen.pattern = behaviour != "blank"
                screen.transition = screen.pattern
                self.paint(screen)
                if self.hold_launches:
                    # The test paints the next frame itself, once this one has been read.
                    screen.next_frame = None
                self.changed.set()
                return {}
            raise ValueError("Unknown activity or display")
        if op == "test.lock":
            self.locked = req["locked"]
            if self.vdm:
                self.vdm.lock(self.locked)
            return dict(locked=self.locked)
        if op == "status":
            return dict(locked=self.locked)
        if op == "paint":
            for screen in self.screens.values():
                self.paint(screen)
            return {}
        return self.operation(op, req)
