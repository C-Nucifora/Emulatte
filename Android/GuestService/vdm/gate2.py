#!/usr/bin/env python3
"""Gate 2 client for a running engine. No changes to the Mac app or renderer required."""

import argparse
import itertools
import json
from pathlib import Path
import re
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
import zlib

MARKOR = "net.gsantner.markor"
CROMITE = "org.cromite.cromite"
SETTINGS = "com.android.settings"


def read_exact(sock, count):
    result = bytearray()
    while len(result) < count:
        packet = sock.recv(count - len(result))
        if not packet:
            raise EOFError("guest disconnected")
        result.extend(packet)
    return result


def receive(sock):
    length, = struct.unpack(">I", read_exact(sock, 4))
    return json.loads(read_exact(sock, length))


def send(sock, op, **fields):
    payload = json.dumps(dict(v=1, op=op, **fields)).encode()
    sock.sendall(struct.pack(">I", len(payload)) + payload)


def connect(runtime, op, **fields):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.connect(str(runtime / "vsock.sock"))
    sock.sendall(b"CONNECT 5701\n")
    greeting = bytearray()
    while not greeting.endswith(b"\n"):
        greeting += read_exact(sock, 1)
    if not greeting.startswith(b"OK ") or not greeting[3:-1].isdigit():
        raise ConnectionError(greeting)
    send(sock, op, **fields)
    return sock


def launcher(apps, package):
    for app in apps:
        if app["package"] == package:
            return app["activity"]
    raise SystemExit(f"Install a launcher for {package} on user 0 first")


def probe(runtime):
    """Ask the running service whether it knows the virtual window streams.

    A frame request for a session that cannot exist creates nothing in Android.
    """
    try:
        with connect(runtime, "vdm.frames", session="probe", window=0, generation=0) as sock:
            reply = receive(sock)
    except (OSError, EOFError, ValueError) as error:
        print(f"probe: no answer from the guest service on {runtime}/vsock.sock: {error}")
        return 2
    error = reply.get("error")
    if error == "no matching session":
        print("probe: the running guest service has the virtual window streams")
        return 0
    if error == "locked":
        print("probe: Android is locked. Unlock display 0 and run again.")
        return 4
    if error in ("unavailable", "display asleep"):
        print(f"probe: {error}. Wake display 0 and check user 0.")
        return 4
    print(f"probe: the running guest service lacks the virtual window streams ({error}). "
          "Check the image option or the running version of the service.")
    return 3


def shutdown(sock):
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


def frames(sock, window, generation, show):
    identity = dict(window=window, generation=generation)
    try:
        with sock:
            first = True
            while True:
                frame = receive(sock)
                if not frame["ok"] or frame.get("event") == "ready" or first:
                    print(frame, flush=True)
                if not frame["ok"]:
                    return
                if frame["event"] == "ready":
                    continue
                if (frame["event"] != "FRAME" or frame["format"] != "RGBA8888"
                        or any(frame[k] != v for k, v in identity.items())):
                    raise ValueError("unexpected frame")
                first = False
                w, h = frame["width"], frame["height"]
                if frame["resource"]:
                    if frame["bytes"]:
                        raise ValueError("GPU frame with a payload")
                else:
                    if frame["bytes"] != w * h * 4:
                        raise ValueError("invalid CPU frame size")
                    pixels = read_exact(sock, frame["bytes"])
                    if show:
                        rgb = bytearray(w * h * 3)
                        for i in range(3):
                            rgb[i::3] = pixels[i::4]
                        show(window, generation, f"P6\n{w} {h}\n255\n".encode() + rgb)
                # CPU bytes are private now. In GPU mode this probe never reads the handle.
                send(sock, "vdm.release", **identity, sequence=frame["sequence"])
    except (OSError, EOFError) as error:
        print(f"frames {window}/{generation} ended: {error}", flush=True)


class Gate:
    def __init__(self, args, control, apps, root):
        self.args, self.control, self.apps, self.root = args, control, apps, root
        self.numbers = itertools.count(1)
        self.new_windows = itertools.count(43)
        self.generations = {}
        self.labels = {}
        self.streams = {}
        self.ending = False
        self.pending = {}

    def issue(self, op, window, **fields):
        request = next(self.numbers)
        if op != "open":
            fields["generation"] = self.generations[window]
        send(self.control, "vdm." + op, window=window, request=request, **fields)
        return request

    def open(self, window, package, ticket=None):
        request = self.issue("open", window, package=package, mode="gpu" if self.args.gpu else "cpu",
                             width=540, height=900, density=240, ime="hide")
        self.pending[request] = (package, ticket)

    def handle(self, message):
        print(json.dumps(message), flush=True)
        event = message.get("event")
        request = message.get("request")
        window = message.get("window")
        if not message["ok"]:
            self.pending.pop(request, None)
            return
        if event == "ready":
            self.session = message["session"]
            self.open(17, MARKOR)
            self.open(42, CROMITE)
        elif event == "blocked" and "ticket" in message:
            if window == 17 and message["package"] == CROMITE:
                self.open(next(self.new_windows), CROMITE, message["ticket"])
            else:
                send(self.control, "vdm.dismiss", request=next(self.numbers),
                     ticket=message["ticket"])
        elif event in ("empty", "stopped") and window in self.generations:
            self.close(window, event == "empty")
        elif request in self.pending:
            package, ticket = self.pending.pop(request)
            self.generations[window] = message["generation"]
            if self.root:
                self.preview(window, package)
            stream = connect(self.args.runtime, "vdm.frames", session=self.session,
                             window=window, generation=message["generation"])
            self.streams[window] = stream
            threading.Thread(target=frames, args=(stream, window, message["generation"],
                                                  self.show if self.root else None)).start()
            if ticket:
                self.issue("replay", window, ticket=ticket)
            else:
                self.issue("launch", window, activity=self.apps[package])

    def close(self, window, notify=True):
        if notify:
            self.issue("close", window)
        shutdown(self.streams.pop(window))
        del self.generations[window]
        if self.root:
            self.labels.pop(window).winfo_toplevel().destroy()

    def stop(self):
        self.ending = True
        shutdown(self.control)
        for stream in self.streams.values():
            shutdown(stream)

    def post(self, callback, *args):
        if not self.ending:
            try:
                self.root.after(0, callback, *args)
            except RuntimeError:
                if not self.ending:
                    raise

    def show(self, window, generation, ppm):
        def update():
            if self.generations.get(window) == generation:
                label = self.labels[window]
                label.image = tk.PhotoImage(data=ppm, format="PPM")
                label.configure(image=label.image)
        self.post(update)

    def preview(self, window, package):
        view = tk.Toplevel(self.root)
        view.title(f"{window} {package}")
        view.protocol("WM_DELETE_WINDOW", lambda: self.close(window))
        label = tk.Label(view, borderwidth=0, highlightthickness=0)
        label.pack()
        self.labels[window] = label

        def touch(event, action):
            self.issue("touch", window, action=action, pointer=0,
                       x=max(0, min(539, event.x)), y=max(0, min(899, event.y)))

        def key(event, action):
            codes = {"Escape": 4, "Return": 66, "BackSpace": 67, "space": 62,
                     "period": 56, "slash": 76, "Shift_L": 59, "Shift_R": 60,
                     "semicolon": 74, "colon": 74}
            codes.update({chr(97 + n): 29 + n for n in range(26)})
            codes.update({str(n): 7 + n for n in range(10)})
            code = codes.get(event.keysym) or codes.get(event.keysym.lower())
            if code is not None:
                self.issue("key", window, action=action, keyCode=code)

        label.bind("<ButtonPress-1>", lambda e: touch(e, "down"))
        label.bind("<B1-Motion>", lambda e: touch(e, "move"))
        label.bind("<ButtonRelease-1>", lambda e: touch(e, "up"))
        view.bind("<KeyPress>", lambda e: key(e, "down"))
        view.bind("<KeyRelease>", lambda e: key(e, "up"))
        view.bind("<F2>", lambda e: self.issue("ime", window, ime="local"))
        view.bind("<F3>", lambda e: self.issue("ime", window, ime="hide"))

    def listen(self):
        try:
            while True:
                message = receive(self.control)
                if self.root:
                    self.post(self.handle, message)
                else:
                    self.handle(message)
        except (EOFError, OSError) as error:
            print(error, file=sys.stderr)
        finally:
            if self.root:
                self.post(self.root.quit)


WIDTH, HEIGHT, DENSITY = 540, 900, 240
BACK = 4
# A caret or a spinner stays below this share of the picture. Typed text and scrolling do not.
NOTICEABLE = WIDTH * HEIGHT // 500
BACK_PRESSES = 8
SETTLE_LIMIT, REACTION = 6.0, 4.0


def write_png(path, width, height, rgba):
    """Save RGBA bytes as an opaque PNG with the standard library only."""
    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data)))

    rows = bytearray()
    for y in range(height):
        row = rgba[y * width * 4:(y + 1) * width * 4]
        rgb = bytearray(width * 3)
        for channel in range(3):
            rgb[channel::3] = row[channel::4]
        rows.append(0)
        rows += rgb
    path.write_bytes(b"\x89PNG\r\n\x1a\n"
                     + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b""))


def colours(rgba):
    return len(set(memoryview(rgba).cast("I")))


def changed(before, after):
    """Count the pixels that differ between two frames, or None when they cannot be compared."""
    before, after = (frame and frame.pixels for frame in (before, after))
    if before is None or after is None or len(before) != len(after):
        return None
    return sum(a != b for a, b in zip(memoryview(before).cast("I"), memoryview(after).cast("I")))


class Frame:
    def __init__(self, header, pixels):
        self.sequence, self.resource = header["sequence"], header["resource"]
        self.width, self.height, self.pixels = header["width"], header["height"], pixels


class Stream:
    """One frame connection. Its thread releases each frame as soon as the bytes are private."""

    def __init__(self, runtime, session, window, generation, log, quiet):
        self.identity = dict(window=window, generation=generation)
        self.log, self.quiet, self.changed = log, quiet, threading.Condition()
        self.ready = self.ended = False
        self.count, self.frame, self.error, self.note = 0, None, None, ""
        self.base, self.most, self.shown = None, 0, None
        self.sock = connect(runtime, "vdm.frames", session=session, **self.identity)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        try:
            while True:
                header = receive(self.sock)
                self.log("frame", header)
                if not header.get("ok"):
                    self.error = header
                    return
                if header.get("event") == "ready":
                    with self.changed:
                        self.ready = True
                        self.changed.notify_all()
                    continue
                if (header.get("event") != "FRAME" or header.get("format") != "RGBA8888"
                        or any(header.get(k) != v for k, v in self.identity.items())):
                    self.error = dict(error="unexpected frame header", header=header)
                    return
                size = header["width"] * header["height"] * 4
                if header["bytes"] != (0 if header["resource"] else size):
                    self.error = dict(error="frame byte count does not match", header=header)
                    return
                pixels = bytes(read_exact(self.sock, size)) if header["bytes"] else None
                send(self.sock, "vdm.release", **self.identity, sequence=header["sequence"])
                frame = Frame(header, pixels)
                delta = changed(self.base, frame)
                with self.changed:
                    self.frame, self.count = frame, self.count + 1
                    if delta is not None and delta > self.most:
                        self.most, self.shown = delta, frame
                    self.changed.notify_all()
        except (OSError, EOFError, ValueError, KeyError, TypeError, struct.error) as error:
            self.note = f"{type(error).__name__}: {error}"
        finally:
            with self.changed:
                self.ended = True
                self.changed.notify_all()

    def wait_ready(self, timeout):
        with self.changed:
            return self.changed.wait_for(lambda: self.ready or self.ended, timeout) and self.ready

    def wait_frame(self, after, timeout):
        """Return the newest frame once more than `after` frames have arrived."""
        with self.changed:
            self.changed.wait_for(lambda: self.count > after or self.ended, timeout)
            return self.frame if self.count > after else None

    def wait_end(self, timeout):
        with self.changed:
            return self.changed.wait_for(lambda: self.ended, timeout)

    def watch(self, base):
        """Measure every later frame against this one. A reaction can come and go."""
        with self.changed:
            self.base, self.most, self.shown = base, 0, None

    def watched(self, timeout):
        """Wait for a noticeable change. Returns the largest change and the frame showing it."""
        with self.changed:
            self.changed.wait_for(lambda: self.most > NOTICEABLE or self.ended, timeout)
            return self.most, self.shown

    def settle(self):
        """Return the newest frame once the window has been quiet for a moment."""
        deadline = time.monotonic() + SETTLE_LIMIT
        while time.monotonic() < deadline:
            with self.changed:
                count = self.count
                if not self.changed.wait_for(lambda: self.count > count or self.ended,
                                             self.quiet) or self.ended:
                    break
        return self.frame

    def picture(self, timeout):
        """Return the settled frame. A display that is still blank gets more time to draw."""
        deadline = time.monotonic() + timeout
        while True:
            frame = self.settle()
            if frame is None or frame.pixels is None or colours(frame.pixels) > 1:
                return frame
            with self.changed:
                if not self.changed.wait_for(lambda: self.frame is not frame or self.ended,
                                             max(0, deadline - time.monotonic())) or self.ended:
                    return self.frame

    def state(self):
        if self.error:
            return f"error {json.dumps(self.error, sort_keys=True)[:300]}"
        return f"ended ({self.note or 'closed'})" if self.ended else f"open, {self.count} frames"

    def close(self):
        shutdown(self.sock)


class Control:
    """The control connection. A thread files every reply and event in arrival order."""

    def __init__(self, runtime, log):
        self.log, self.changed = log, threading.Condition()
        self.messages, self.ended, self.requests = [], False, itertools.count(1)
        self.sock = connect(runtime, "vdm.session")
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        try:
            while True:
                message = receive(self.sock)
                if message.get("event") == "pending":
                    print("Confirm streaming to Emulatte Mac on Android display 0.", flush=True)
                self.log("control", message)
                with self.changed:
                    self.messages.append(message)
                    self.changed.notify_all()
        except (OSError, EOFError, ValueError, struct.error):
            pass
        finally:
            with self.changed:
                self.ended = True
                self.changed.notify_all()

    def mark(self):
        with self.changed:
            return len(self.messages)

    def find(self, match, start=0):
        return next((m for m in self.messages[start:] if match(m)), None)

    def wait(self, match, timeout, start=0):
        """Return the first message from `start` on that matches, or None."""
        with self.changed:
            self.changed.wait_for(lambda: self.find(match, start) or self.ended, timeout)
            return self.find(match, start)

    def wait_end(self, timeout):
        with self.changed:
            return self.changed.wait_for(lambda: self.ended, timeout)

    def command(self, op, timeout, **fields):
        request = next(self.requests)
        self.log("sent", dict(op="vdm." + op, request=request, **fields))
        try:
            send(self.sock, "vdm." + op, request=request, **fields)
        except OSError:
            return None
        return self.wait(lambda m: m.get("request") == request, timeout)

    def close(self):
        shutdown(self.sock)


class Adb:
    def __init__(self, path, folder):
        self.path, self.folder = path, folder

    def run(self, *args, save=None):
        """Return the exit status and combined output of one adb command."""
        try:
            done = subprocess.run([self.path, *args], capture_output=True, text=True,
                                  errors="replace", timeout=60)
            status, text = done.returncode, done.stdout + done.stderr
        except (OSError, subprocess.TimeoutExpired) as error:
            status, text = -1, f"{type(error).__name__}: {error}"
        if save:
            (self.folder / save).write_text(text)
        return status, text

    def shell(self, *args, save=None):
        # adb joins its arguments with spaces, so quote them for the shell in the guest.
        return self.run("shell", shlex.join(args), save=save)


def brief(reply):
    """One line of evidence for a reply, an event or a missing answer."""
    return "no answer" if reply is None else json.dumps(reply, sort_keys=True)[:400]


class Script:
    """Runs every Gate 2 row that needs no person and prints one line per check."""

    def __init__(self, args):
        self.args, self.folder, self.rows = args, args.script, []
        self.folder.mkdir(parents=True, exist_ok=True)
        self.wire = (self.folder / "messages.jsonl").open("w")
        self.wire_lock, self.started = threading.Lock(), time.monotonic()
        path = None if args.no_adb else (args.adb or shutil.which("adb"))
        self.adb = Adb(path, self.folder) if path else None
        self.streams, self.generations, self.displays = {}, {}, {}

    # Evidence

    def log(self, kind, message):
        with self.wire_lock:
            self.wire.write(json.dumps(dict(t=round(time.monotonic() - self.started, 3),
                                            kind=kind, message=message)) + "\n")
            self.wire.flush()

    def row(self, status, name, evidence):
        line = f"{status} {name}: {evidence}"
        print(line, flush=True)
        self.rows.append(line)
        return status == "PASS"

    def check(self, name, passed, evidence):
        return self.row("PASS" if passed else "FAIL", name, evidence)

    def skip(self, name, reason):
        self.row("SKIP", name, reason)

    def save(self, name, frame):
        """Save a CPU frame as a PNG and describe it."""
        if frame is None:
            return "no frame"
        if frame.pixels is None:
            return (f"{frame.width}x{frame.height} sequence {frame.sequence} "
                    f"resource {frame.resource}")
        write_png(self.folder / name, frame.width, frame.height, frame.pixels)
        return (f"{frame.width}x{frame.height} sequence {frame.sequence}, "
                f"{colours(frame.pixels)} colours, saved {name}")

    # Building blocks

    def session(self, name):
        """Open a control connection and wait for its device."""
        control = Control(self.args.runtime, self.log)
        ready = control.wait(lambda m: m.get("event") == "ready" or not m.get("ok"),
                             self.args.timeout)
        pending = control.find(lambda m: m.get("event") == "pending") is not None
        good = bool(ready and ready.get("ok") and isinstance(ready.get("session"), str)
                    and isinstance(ready.get("association"), int)
                    and isinstance(ready.get("device"), int))
        evidence = brief(ready)
        if pending:
            evidence += ". Android asked for consent on display 0, so no association existed."
        elif ready is None and control.ended:
            evidence = "the guest closed the control stream without a reply"
        elif ready and ready.get("error") == "unknown operation":
            evidence += ". Check for an image without vdm or a process from before the update."
        self.check(name, good, evidence)
        if not good:
            control.close()
            return None, None
        return control, ready

    def open(self, control, ready, window, package, mode="cpu", prefix="open"):
        """Open a window and attach its frame stream. Returns the stream or None."""
        reply = control.command("open", self.args.timeout, window=window, package=package,
                                width=WIDTH, height=HEIGHT, density=DENSITY, mode=mode,
                                ime="hide")
        good = bool(reply and reply.get("ok") and reply.get("window") == window
                    and isinstance(reply.get("display"), int)
                    and isinstance(reply.get("generation"), int) and reply["generation"] > 0)
        if not self.check(f"{prefix}.{window}", good, brief(reply)):
            return None
        self.generations[window], self.displays[window] = reply["generation"], reply["display"]
        return self.attach(ready, window, f"{prefix}.{window}.stream")

    def attach(self, ready, window, name):
        try:
            stream = Stream(self.args.runtime, ready["session"], window,
                            self.generations[window], self.log, self.args.settle)
        except (OSError, EOFError) as error:
            self.check(name, False, f"could not connect the frame stream: {error}")
            return None
        self.streams[window] = stream
        attached = stream.wait_ready(self.args.timeout)
        self.check(name, attached, "frame stream ready" if attached else stream.state())
        return stream if attached else None

    def send(self, control, op, window, **fields):
        return control.command(op, self.args.timeout, window=window,
                               generation=self.generations[window], **fields)

    def launch(self, control, window, package, op, mark, prefix, **fields):
        """Start an app in a window, then wait for its top activity and a real picture."""
        stream = self.streams[window]
        reply = self.send(control, op, window, **fields)
        self.check(f"{prefix}.{window}", bool(reply and reply.get("ok")), brief(reply))
        top = control.wait(lambda m: m.get("event") == "top" and m.get("window") == window
                           and m.get("package") == package, self.args.timeout, mark)
        other = control.find(lambda m: m.get("event") == "top" and m.get("window") == window,
                             mark)
        self.check(f"top.{window}", top is not None, brief(top) if top else
                   f"no top event for {package}. Last top for this window: {brief(other)}")
        first = stream.wait_frame(0, self.args.timeout)
        self.check(f"frame.{window}", bool(first and (first.width, first.height)
                                           == (WIDTH, HEIGHT)),
                   self.save(f"{window}-first.png", first) if first else stream.state())
        if first is None:
            self.skip(f"pixels.{window}", "no frame arrived")
        else:
            frame = stream.picture(self.args.timeout)
            self.check(f"pixels.{window}", bool(frame.pixels) and colours(frame.pixels) > 1,
                       self.save(f"{window}-launched.png", frame))
        # Input, Back and replay still say something when the picture is missing or blank.
        return bool(reply and reply.get("ok"))

    def taps(self, control, window, points):
        """Send one contact through the given points. Returns the replies that failed."""
        steps = [("down", points[0])] + [("move", p) for p in points[1:]] + [("up", points[-1])]
        failed = []
        for action, (x, y) in steps:
            reply = self.send(control, "touch", window, action=action, pointer=0, x=x, y=y)
            if not (reply and reply.get("ok")):
                failed.append(brief(reply))
            time.sleep(0.02)
        return failed

    def keys(self, control, window, codes):
        failed = []
        for code in codes:
            for action in ("down", "up"):
                reply = self.send(control, "key", window, action=action, keyCode=code)
                if not (reply and reply.get("ok")):
                    failed.append(brief(reply))
            time.sleep(0.05)
        return failed

    def acted(self, name, window, failed, picture, final=False):
        """Pass when the commands were accepted and the watched window visibly reacted.

        The saved picture is the frame that changed most, or the settled one when the
        end state is what a person needs to see.
        """
        stream = self.streams[window]
        most, shown = stream.watched(REACTION)
        frame = stream.settle() if final else shown or stream.frame
        evidence = (f"at most {most} of {WIDTH * HEIGHT} pixels changed, "
                    + self.save(picture, frame))
        if failed:
            evidence = f"{len(failed)} commands failed, first {failed[0]}. " + evidence
        return self.check(name, not failed and most > NOTICEABLE, evidence)

    def listed(self, name, command, wanted, save):
        """Check that an adb dump names every wanted item."""
        _, text = self.adb.shell(*command, save=save)
        missing = [item for item in wanted if item not in text]
        self.check(name, not missing, f"found {', '.join(wanted)} in {save}" if not missing
                   else f"missing {', '.join(missing)} in {save}")

    def gone(self, name, command, save):
        """Check that an adb dump stops naming the displays or devices of the gate's windows."""
        ours = re.compile(r"Emulatte (17|42|43)\b")
        deadline = time.monotonic() + self.args.timeout
        while True:
            _, text = self.adb.shell(*command, save=save)
            left = sorted({line.strip()[:160] for line in text.splitlines() if ours.search(line)})
            if not left or time.monotonic() > deadline:
                break
            time.sleep(0.5)
        self.check(name, not left, f"none left in {save}" if not left
                   else f"{len(left)} lines still name a gate window, first: {left[0]}")

    def ended(self, name, streams):
        """Check that the guest ended every given frame stream."""
        deadline = time.monotonic() + self.args.timeout
        late = [w for w, stream in streams.items()
                if not stream.wait_end(max(0, deadline - time.monotonic()))]
        self.check(name, not late, "every frame stream reached EOF" if not late
                   else f"frame streams still open for windows {late}")

    # The gate

    def step(self, action, *args):
        """Run one part of the gate. A fault in it must not look like a pass or stop the rest."""
        try:
            return action(*args)
        except Exception as error:
            self.check(f"driver.{action.__name__}", False, f"{type(error).__name__}: {error}")
            return None

    def run(self):
        try:
            self.step(self.gate)
        finally:
            for stream in self.streams.values():
                stream.close()
            self.wire.close()
        failed = sum(row.startswith("FAIL") for row in self.rows)
        skipped = sum(row.startswith("SKIP") for row in self.rows)
        total = f"{len(self.rows) - failed - skipped} passed, {failed} failed, {skipped} skipped"
        print(f"Gate 2 scripted checks: {total}. Evidence is in {self.folder}", flush=True)
        (self.folder / "report.txt").write_text("\n".join(self.rows + [total]) + "\n")
        return 1 if failed else 0

    def gate(self):
        try:
            with connect(self.args.runtime, "list") as sock:
                apps = receive(sock).get("apps") or []
        except (OSError, EOFError, ValueError) as error:
            self.check("apps", False, f"no app list from {self.args.runtime}/vsock.sock: {error}")
            return
        self.launchers = {a["package"]: a["activity"] for a in apps
                          if a.get("package") in (MARKOR, CROMITE, SETTINGS)}
        missing = [p for p in (MARKOR, CROMITE) if p not in self.launchers]
        if not self.check("apps", not missing, f"launchers {json.dumps(self.launchers)}"
                          if not missing else f"no launcher on user 0 for {missing}"):
            return
        started = None
        if self.adb:
            status, text = self.adb.shell("date", "+%m-%d %H:%M:%S.000")
            started = text.strip() if status == 0 and text.strip() else None
            self.adb.shell("getprop", save="getprop.txt")
        first = self.step(self.windows)
        again = self.step(self.reconnect, first)
        self.step(self.lock, again)
        self.step(self.policy, started)

    def windows(self):
        """The first session: two CPU windows, input, Back, a blocked launch and a resize."""
        control, ready = self.session("session")
        if not control:
            return None
        mark = control.mark()
        editor = self.open(control, ready, 17, MARKOR)
        browser = self.open(control, ready, 42, CROMITE)
        if editor and browser:
            self.check("open.displays", self.displays[17] != self.displays[42],
                       f"window 17 on display {self.displays[17]}, "
                       f"window 42 on display {self.displays[42]}")
        if editor:
            editor = self.launch(control, 17, MARKOR, "launch", mark, "launch",
                                 activity=self.launchers[MARKOR])
        if browser:
            browser = self.launch(control, 42, CROMITE, "launch", mark, "launch",
                                  activity=self.launchers[CROMITE])
        if self.adb and (editor or browser):
            live = [w for w, ok in ((17, editor), (42, browser)) if ok]
            self.listed("routing.displays", ("dumpsys", "display"),
                        [f"Emulatte {w}" for w in live], "dumpsys-display.txt")
            self.listed("routing.devices", ("dumpsys", "input"),
                        [f"Emulatte {w} {kind}" for w in live for kind in ("touch", "keys")],
                        "dumpsys-input.txt")
            # Not checked. These explain a failure without a second device run.
            self.adb.shell("dumpsys", "virtualdevice", save="dumpsys-virtualdevice.txt")
            self.adb.shell("dumpsys", "window", "displays", save="dumpsys-window-displays.txt")
            self.adb.shell("dumpsys", "package", "org.local.emulatte.guest",
                           save="dumpsys-package.txt")
            self.adb.shell("cmd", "companiondevice", "list", "0", save="associations.txt")
        else:
            self.skip("routing.displays", "needs adb and a launched window")
            self.skip("routing.devices", "needs adb and a launched window")
        if browser:
            self.step(self.typing, control, bool(editor))
            self.step(self.ime, control)
            self.step(self.back, control)
        else:
            for name in ("keys.42", "keys.isolated", "ime.local", "ime.hide", "back.key",
                         "back.empty", "close.42", "close.42.stream"):
                self.skip(name, "window 42 did not launch")
        if editor:
            self.step(self.blocked, control, ready)
            self.step(self.resize, control, ready)
        else:
            for name in ("blocked.event", "resize.17"):
                self.skip(name, "window 17 did not launch")
        return control, ready

    def touch(self, control, ready, window):
        """Use a fresh Settings list. Neither app's initial page has to scroll."""
        name = f"touch.{window}"
        if SETTINGS not in self.launchers:
            self.skip(name, "no Settings launcher on user 0")
            return
        stream = self.open(control, ready, window, SETTINGS, prefix="scroll.open")
        try:
            if not stream:
                self.skip(name, "no Settings frame stream")
                return
            mark = control.mark()
            reply = self.send(control, "launch", window, activity=self.launchers[SETTINGS])
            if not reply or not reply.get("ok"):
                self.check(name, False, f"Settings launch failed: {brief(reply)}")
                return
            top = control.wait(lambda m: m.get("event") == "top" and m.get("window") == window
                               and m.get("generation") == self.generations[window]
                               and m.get("package") == SETTINGS, self.args.timeout, mark)
            if not top:
                self.check(name, False, "Settings did not reach the foreground")
                return
            before = stream.wait_frame(0, self.args.timeout)
            if before:
                before = stream.picture(self.args.timeout)
            if not before or not before.pixels or colours(before.pixels) <= 1:
                self.check(name, False, "No Settings picture. " + stream.state())
                return
            self.save(f"{window}-settings.png", before)
            stream.watch(before)
            x = WIDTH // 2
            failed = self.taps(control, window, [(x, y) for y in range(650, 240, -40)])
            self.acted(name, window, failed, f"{window}-touched.png")
        finally:
            # Release this package binding before another app reuses the ID.
            if window in self.generations:
                reply = self.send(control, "close", window)
                self.check(f"scroll.close.{window}", bool(reply and reply.get("ok")), brief(reply))
                if window in self.streams:
                    self.ended(f"scroll.close.{window}.stream", {window: self.streams.pop(window)})
                self.generations.pop(window)
                self.displays.pop(window)

    def typing(self, control, editor):
        """Tap the address bar at the top of the browser, then type a word."""
        failed = self.taps(control, 42, [(WIDTH // 2, 42)])
        self.streams[42].watch(self.streams[42].settle())
        other = self.streams[17].frame if editor else None
        failed += self.keys(control, 42, [29 + ord(c) - ord("a") for c in "emulatte"])
        self.acted("keys.42", 42, failed, "42-typed.png", final=True)
        if not editor:
            return self.skip("keys.isolated", "window 17 did not launch")
        delta = changed(other, self.streams[17].settle())
        self.check("keys.isolated", delta is not None and delta <= NOTICEABLE,
                   f"{delta} pixels of window 17 changed while window 42 received keys")

    def ime(self, control):
        for policy in ("local", "hide"):
            reply = self.send(control, "ime", 42, ime=policy)
            self.taps(control, 42, [(WIDTH // 2, 42)])
            frame = self.streams[42].settle()
            self.check(f"ime.{policy}", bool(reply and reply.get("ok")),
                       f"{brief(reply)}. Look for the keyboard in "
                       + self.save(f"42-ime-{policy}.png", frame))

    def back(self, control):
        """Press Back in the browser until its display is empty, then close the window."""
        mark, stream = control.mark(), self.streams[42]
        failed, empty, presses = [], None, 0
        stream.watch(stream.settle())
        while presses < BACK_PRESSES and not empty:
            presses += 1
            failed += self.keys(control, 42, [BACK])
            empty = control.wait(lambda m: m.get("event") == "empty" and m.get("window") == 42,
                                 1.5 * self.args.settle, mark)
        most, _ = stream.watched(0)
        top = control.find(lambda m: m.get("event") == "top" and m.get("window") == 42, mark)
        self.check("back.key", not failed and bool(empty or top or most > NOTICEABLE),
                   f"{presses} presses, {len(failed)} failed, {most} pixels changed, "
                   f"top change {brief(top) if top else 'none'}, "
                   + self.save("42-after-back.png", stream.frame))
        self.check("back.empty", empty is not None, brief(empty) if empty else
                   f"no empty event after {presses} presses. The app may keep its task in the "
                   "background. Gate2.md says to record that separately.")
        reply = self.send(control, "close", 42)
        self.check("close.42", bool(reply and reply.get("ok") and reply.get("window") == 42),
                   brief(reply))
        self.ended("close.42.stream", {42: stream})

    def blocked(self, control, ready):
        """Start the browser on the editor's display from adb. Android must block and hand over."""
        names = ("blocked.event", "replay.open.43", "replay.open.43.stream", "replay.43",
                 "top.43", "frame.43", "pixels.43", "replay.source")
        if not self.adb:
            for name in names:
                self.skip(name, "needs adb. Click a link in Markor with --view instead.")
            return
        mark = control.mark()
        _, text = self.adb.shell("am", "start", "--display", str(self.displays[17]), "-a",
                                 "android.intent.action.VIEW", "-d", "https://example.org/",
                                 "-p", CROMITE, save="am-start.txt")
        event = control.wait(lambda m: m.get("event") == "blocked" and m.get("window") == 17,
                             self.args.timeout, mark)
        good = bool(event and event.get("package") == CROMITE and event.get("ticket"))
        self.check("blocked.event", good, brief(event) if event else
                   f"no blocked event. am start said: {' '.join(text.split())[:300]}")
        if not good:
            for name in names[1:]:
                self.skip(name, "no ticket to replay")
            return
        if not self.open(control, ready, 43, CROMITE, prefix="replay.open"):
            for name in names[3:]:
                self.skip(name, "window 43 did not open")
            return
        self.launch(control, 43, CROMITE, "replay", control.mark(), "replay",
                    ticket=event["ticket"])
        moved = control.find(lambda m: m.get("window") == 17
                             and m.get("event") in ("empty", "stopped", "top")
                             and m.get("package") != MARKOR, mark)
        self.check("replay.source", moved is None, "window 17 kept its app" if moved is None
                   else f"window 17 changed: {brief(moved)}")

    def resize(self, control, ready):
        """Resize the editor window. A new generation must deliver frames at the new size."""
        old, width, height = self.streams[17], 720, 1000
        reply = self.send(control, "resize", 17, width=width, height=height, density=DENSITY)
        good = bool(reply and reply.get("ok") and isinstance(reply.get("generation"), int)
                    and reply["generation"] > self.generations[17])
        if not self.check("resize.17", good, brief(reply)):
            for name in ("resize.17.stream", "resize.17.frame", "resize.17.touch"):
                self.skip(name, "the resize was refused")
            return
        self.generations[17] = reply["generation"]
        stream = self.attach(ready, 17, "resize.17.stream")
        if not stream:
            for name in ("resize.17.frame", "resize.17.touch"):
                self.skip(name, "no frame stream for the new generation")
            return
        frame = stream.wait_frame(0, self.args.timeout)
        frame = stream.picture(self.args.timeout) if frame else None
        self.check("resize.17.frame", bool(frame and (frame.width, frame.height) == (width, height)
                                           and frame.pixels and colours(frame.pixels) > 1),
                   (self.save("17-resized.png", frame) if frame else stream.state())
                   + f". Old generation stream: {old.state()}")
        reply = self.send(control, "touch", 17, action="down", pointer=0, x=width - 1,
                          y=height - 1)
        lift = self.send(control, "touch", 17, action="cancel", pointer=0, x=width - 1,
                         y=height - 1)
        self.check("resize.17.touch", bool(reply and reply.get("ok") and lift and lift.get("ok")),
                   f"touch at the new corner {width - 1},{height - 1}: {brief(reply)}")

    def reconnect(self, first):
        """Use the second session for Settings drags and the GPU window."""
        names = ("disconnect.streams", "disconnect.displays", "disconnect.devices")
        if not first:
            for name in names + ("session.again", "session.association", "touch.17", "touch.42", "gpu.open.17"):
                self.skip(name, "the first session did not start")
            return None
        control, ready = first
        streams = {w: s for w, s in self.streams.items() if not s.ended}
        control.close()
        self.ended("disconnect.streams", streams)
        if self.adb:
            self.gone("disconnect.displays", ("dumpsys", "display"), "dumpsys-display-after.txt")
            self.gone("disconnect.devices", ("dumpsys", "input"), "dumpsys-input-after.txt")
        else:
            self.skip("disconnect.displays", "needs adb")
            self.skip("disconnect.devices", "needs adb")
        self.streams, self.generations, self.displays = {}, {}, {}
        control, again = self.session("session.again")
        if not control:
            for name in ("session.association", "touch.17", "touch.42", "gpu.open.17"):
                self.skip(name, "the second session did not start")
            return None
        self.check("session.association", again["association"] == ready["association"]
                   and again["session"] != ready["session"],
                   f"association {ready['association']} then {again['association']}, "
                   f"session {ready['session']} then {again['session']}")
        for window in (17, 42):
            self.step(self.touch, control, again, window)
        mark = control.mark()
        if self.open(control, again, 17, MARKOR, mode="gpu", prefix="gpu.open"):
            reply = self.send(control, "launch", 17, activity=self.launchers[MARKOR])
            self.check("gpu.launch.17", bool(reply and reply.get("ok")), brief(reply))
            top = control.wait(lambda m: m.get("event") == "top" and m.get("window") == 17,
                               self.args.timeout, mark)
            frame = self.streams[17].wait_frame(0, self.args.timeout)
            self.check("gpu.frame.17", bool(frame and frame.resource and frame.pixels is None),
                       (self.save("", frame) if frame else self.streams[17].state())
                       + f". Top activity: {brief(top) if top else 'none'}. The driver does "
                       "not read the resource, so only the engine can prove the handle.")
        return control, again

    def lock(self, session):
        """Put display 0 to sleep. The guest should end the session, then accept a new one."""
        names = ("lock.session", "lock.streams", "lock.displays", "unlock.session")
        if not session or not self.adb:
            if session:
                session[0].close()
            for name in names:
                self.skip(name, "needs adb and a running session")
            return
        control, ready = session
        self.adb.shell("input", "keyevent", "223")
        closed = control.wait_end(self.args.timeout)
        _, power = self.adb.shell("dumpsys", "power", save="dumpsys-power.txt")
        awake = next((line.strip() for line in power.splitlines() if "mWakefulness=" in line),
                     "no wakefulness line")
        self.check("lock.session", closed, f"control stream "
                   f"{'ended' if closed else 'stayed open'} after KEYCODE_SLEEP, {awake}")
        if closed:
            self.ended("lock.streams", dict(self.streams))
            self.gone("lock.displays", ("dumpsys", "display"), "dumpsys-display-locked.txt")
        else:
            self.skip("lock.streams", "the session did not end")
            self.skip("lock.displays", "the session did not end")
            control.close()
            self.ended("lock.cleanup", dict(self.streams))
        self.adb.shell("input", "keyevent", "224")
        self.adb.shell("wm", "dismiss-keyguard")
        time.sleep(1)
        self.streams = {}
        control, again = self.session("unlock.session")
        if control:
            self.check("unlock.association", again["association"] == ready["association"],
                       f"association {ready['association']} then {again['association']}")
            control.close()

    def policy(self, started):
        if not self.adb:
            self.skip("policy.node", "needs adb")
            self.skip("policy.denials", "needs adb")
            return
        _, node = self.adb.shell("ls", "-Z", "/dev/dri/renderD128")
        self.check("policy.node", "gpu_device" in node, " ".join(node.split()))
        since = ("-t", started) if started else ()
        status, text = self.adb.run("logcat", "-b", "all", "-d", *since, save="logcat.txt")
        wanted = ("EmulatteVDM", "EmulatteGuestService", "VirtualDevice", "CDM_", "avc: denied")
        kept = [line for line in text.splitlines() if any(w in line for w in wanted)]
        (self.folder / "logcat-vdm.txt").write_text("\n".join(kept) + "\n")
        denied = [line for line in kept if "avc: denied" in line and "player_guest_app" in line]
        self.check("policy.denials", status == 0 and not denied,
                   f"{len(denied)} denials for player_guest_app among {len(kept)} kept lines in "
                   f"logcat-vdm.txt" + (f", first: {denied[0][:300]}" if denied else "")
                   + ("" if status == 0 else ". logcat failed"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--view", action="store_true", help="click and type in Tk CPU previews")
    modes.add_argument("--gpu", action="store_true", help="print first resource IDs, no readback")
    modes.add_argument("--probe", action="store_true",
                       help="report whether the running service has the VDM streams, then exit")
    modes.add_argument("--script", type=Path, metavar="FOLDER",
                       help="run the scripted gate without a window and save evidence here")
    parser.add_argument("--adb", help="adb for the scripted checks that need it. "
                        "Defaults to adb on PATH. Select the guest with ANDROID_SERIAL.")
    parser.add_argument("--no-adb", action="store_true",
                        help="skip the scripted checks that need adb")
    parser.add_argument("--timeout", type=float, default=20.0, metavar="SECONDS",
                        help="longest wait for one scripted reply, event or frame (default 20)")
    parser.add_argument("--settle", type=float, default=1.0, metavar="SECONDS",
                        help="how long a window must stay still before the scripted gate "
                        "judges its picture (default 1)")
    args = parser.parse_args()
    if args.probe:
        raise SystemExit(probe(args.runtime))
    if args.script:
        raise SystemExit(Script(args).run())
    root = None
    if args.view:
        global tk
        import tkinter as tk
        root = tk.Tk()
        root.title("Gate 2")
        tk.Button(root, text="End session", command=root.quit).pack()
    with connect(args.runtime, "list") as sock:
        apps = receive(sock)["apps"]
    launchers = {p: launcher(apps, p) for p in (MARKOR, CROMITE)}
    with connect(args.runtime, "vdm.session") as control:
        gate = Gate(args, control, launchers, root)
        try:
            if root:
                threading.Thread(target=gate.listen).start()
                root.mainloop()
            else:
                gate.listen()
        finally:
            gate.stop()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
