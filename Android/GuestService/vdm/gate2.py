#!/usr/bin/env python3
"""Gate 2 client for a running engine. No changes to the Mac app or renderer required."""

import argparse
import itertools
import json
from pathlib import Path
import socket
import struct
import sys
import threading

MARKOR = "net.gsantner.markor"
CROMITE = "org.cromite.cromite"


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--view", action="store_true", help="click and type in Tk CPU previews")
    modes.add_argument("--gpu", action="store_true", help="print first resource IDs, no readback")
    args = parser.parse_args()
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
