"""Engine command and event streams, plus one guest RPC per vsock connection."""

from contextlib import contextmanager, ExitStack
import json
import os
import queue
import re
import socket
import stat
import struct
import subprocess
import sys
import threading
import time

from frames import Layout, Ring, Unavailable


def require(condition, message):
    if not condition:
        raise ValueError(message)


def connect(stack, path, timeout):
    folder = path.parent.lstat()
    endpoint = path.lstat()
    require(stat.S_ISDIR(folder.st_mode) and folder.st_uid == os.getuid()
            and not folder.st_mode & 0o077, "Expected a private runtime directory")
    require(stat.S_ISSOCK(endpoint.st_mode) and endpoint.st_uid == os.getuid(),
            f"Expected a socket owned by this user at {path}")
    sock = stack.enter_context(socket.socket(socket.AF_UNIX))
    sock.settimeout(timeout)
    sock.connect(str(path))
    return sock


def read_exact(stream, size):
    data = stream.read(size)
    if len(data) != size:
        raise ConnectionError(f"Guest sent {len(data)} of {size} bytes")
    return data


def send_json(sock, op, **fields):
    data = json.dumps(dict(v=1, op=op, **fields)).encode()
    require(len(data) <= 1 << 20, "Request exceeds 1 MiB")
    sock.sendall(struct.pack(">I", len(data)) + data)


class Rejected(Exception):
    def __init__(self, reply):
        super().__init__(reply.get("error") or "Android declined the request.")
        self.code = reply.get("code")


def receive(stream):
    return receive_body(stream, reply_size(stream))


def reply_size(stream):
    size, = struct.unpack(">I", read_exact(stream, 4))
    require(0 < size <= 16 << 20, f"Invalid reply length {size}")
    return size


def receive_body(stream, size):
    reply = json.loads(read_exact(stream, size).decode("utf-8"))
    require(isinstance(reply, dict) and type(reply.get("v")) is int
            and reply["v"] == 1 and type(reply.get("ok")) is bool, "Invalid v1 reply")
    if not reply["ok"]:
        require(reply.get("error") is None or isinstance(reply["error"], str), "Invalid guest error")
        raise Rejected(reply)
    return reply


class Guest:
    def __init__(self, runtime, timeout, *, window_port=None):
        self.window_port = window_port
        self.path = runtime / "vsock.sock"
        self.timeout = timeout

    @contextmanager
    def connection(self):
        with ExitStack() as stack:
            sock = connect(stack, self.path, self.timeout)
            stream = stack.enter_context(sock.makefile("rb"))
            listener = 5701 if self.window_port is None else 5702
            sock.sendall(f"CONNECT {listener}\n".encode())
            line = stream.readline(14)
            if not re.fullmatch(rb"OK [0-9]{1,10}\n", line) or int(line[3:]) >= 2**32:
                raise ConnectionError(f"Guest service unavailable on port {listener}")
            if self.window_port is not None:
                # Only the developer engine lets the lab supply the trusted byte directly.
                sock.sendall(bytes([self.window_port]))
            yield sock, stream

    @contextmanager
    def request(self, op, **fields):
        with self.connection() as (sock, stream):
            send_json(sock, op, **fields)
            yield sock, stream

    def launch(self, *, on_start=None, **fields):
        with self.connection() as (sock, stream):
            start = time.monotonic()
            if on_start is not None:
                on_start(start)
            send_json(sock, "launch", **fields)
            receive(stream)
            return start

    def call(self, op, **fields):
        with self.request(op, **fields) as (_, stream):
            return receive(stream)

    def install(self, package, apk):
        with apk.open("rb") as source:
            size = os.fstat(source.fileno()).st_size
            self.install_parts(package, [("base.apk", size, source)])

    def install_parts(self, package, sources):
        """Stream open APK files in the order declared in the install request."""
        sources = list(sources)
        parts = [{"name": name, "size": size} for name, size, _ in sources]
        require(parts and all(part["size"] > 0 for part in parts), "Empty APK")
        require(len({part["name"] for part in parts}) == len(parts), "Duplicate APK name")
        with self.request("install", package=package, parts=parts) as (sock, stream):
            for _, size, source in sources:
                while size:
                    chunk = source.read(min(size, 1 << 20))
                    require(chunk, "APK ended early")
                    sock.sendall(chunk)
                    size -= len(chunk)
            sock.settimeout(None)
            receive(stream)

    def drain_log(self):
        """Discard all bytes and require final success before reporting a size."""
        with self.request("diagnostics.log") as (sock, stream):
            # The service waits up to a minute for the user to respond.
            sock.settimeout(None if self.timeout is None else 60 + self.timeout)
            receive(stream)
            total = 0
            while True:
                size, = struct.unpack(">I", read_exact(stream, 4))
                if not size:
                    break
                total += size
                require(size <= 32 * 1024 and total <= 512 * 1024, "Log too large")
                read_exact(stream, size)
            receive(stream)
            require(total > 0, "Empty log")
            return total

    def export(self, expected_name, digest):
        with self.request("file.export") as (sock, stream):
            sock.settimeout(None)
            reply = receive(stream)
            if reply.get("cancelled") is True:
                raise Unavailable("Picker cancelled")
            require(reply.get("name") == expected_name, "Pick the file imported by this run")
            sock.settimeout(self.timeout)
            send_json(sock, "file.accept")
            total = 0
            while True:
                count, = struct.unpack(">I", read_exact(stream, 4))
                if count == 0:
                    break
                require(count <= 1 << 20, "Export chunk exceeds 1 MiB")
                digest.update(read_exact(stream, count))
                total += count
            require(receive(stream) == {"v": 1, "ok": True}, "Invalid export completion")
            return total


class Unsupported(Unavailable):
    """The engine explicitly rejected an unknown control command."""


def command(sock, stream, line):
    sock.sendall((line + "\n").encode())
    reply = stream.readline()
    if not reply:
        raise ConnectionError(f"Engine closed during {line}")
    if reply == b"error simulator lacks shared memory\n":
        raise Unavailable("Simulator cannot create shared memory")
    if re.match(rb"error (?:unknown|unsupported|unrecognized|unrecognised|not supported)\b",
                reply, re.I):
        raise Unsupported(f"{line}: not supported by this engine ({reply.decode().strip()})")
    if line in ("stats", "features") and reply.startswith(b"ok "):
        return reply[3:].decode().strip()
    require(reply == b"ok\n", f"{line} returned {reply.decode().strip()}")


class Engine:
    def __init__(self, runtime, port, timeout):
        self.port = port
        self.timeout = timeout
        self.events = queue.Queue()
        self.ring = None
        self.layout = None
        self.sequence = 0
        path = runtime / "control.sock"
        with ExitStack() as stack:
            self.control = connect(stack, path, timeout)
            self.replies = stack.enter_context(self.control.makefile("rb"))
            sock = connect(stack, path, timeout)
            stream = stack.enter_context(sock.makefile("rb"))
            command(sock, stream, "subscribe")
            sock.settimeout(None)
            reader = threading.Thread(target=self._listen, args=(stream,), daemon=True)
            reader.start()
            stack.callback(reader.join)
            stack.callback(self._stop, sock)
            self.stack = stack.pop_all()

    @staticmethod
    def _stop(sock):
        try:
            sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def close(self):
        self.stack.close()
        if self.ring:
            self.ring.close()

    def pid(self):
        if sys.platform == "darwin":
            # SOL_LOCAL, LOCAL_PEERPID from sys/un.h.
            return self.control.getsockopt(0, 2)
        if hasattr(socket, "SO_PEERCRED"):
            return struct.unpack("3i", self.control.getsockopt(socket.SOL_SOCKET,
                                                               socket.SO_PEERCRED, 12))[0]
        raise Unavailable("Control peer PID unavailable on this host")

    def vmm_pid(self, pid=None, *, timeout=None):
        # A passed connection can identify the starter. On macOS this
        # can change after a reply, and on Linux the starter stays the peer.
        try:
            if pid is None:
                pid = self.pid()
            if pid <= 1 or pid == os.getpid():
                raise Unavailable(f"Invalid VMM PID {pid}")
            process = subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True,
                                     text=True, timeout=timeout, check=True)
        except (OSError, struct.error, subprocess.SubprocessError, UnicodeError) as error:
            raise Unavailable(f"Cannot identify the VMM ({error})") from error
        names = process.stdout.splitlines()
        if len(names) != 1 or os.path.basename(names[0]) not in ("avo-vmm", "avo-vmm-dev"):
            raise Unavailable(f"PID {pid} is not a known VMM executable")
        return pid

    def send(self, line):
        return command(self.control, self.replies, line)

    def _listen(self, stream):
        # Timestamp events while launch and display requests are still in flight.
        try:
            for line in stream:
                when = time.monotonic()
                if not line.endswith(b"\n"):
                    raise ValueError("Incomplete engine event")
                fields = line[:-1].decode().split(" ", 7)
                if fields[0] in ("frame", "frames", "frames-off"):
                    require(len(fields) >= 2 and 0 <= int(fields[1]) < 16, "Bad display")
                    if int(fields[1]) != self.port:
                        continue
                elif fields[0] not in ("paused", "resumed"):
                    continue
                self.events.put((when, fields))
            raise ConnectionError("Engine event socket closed")
        except (OSError, ValueError) as error:
            self.events.put(error)

    def event(self, deadline):
        try:
            item = self.events.get(timeout=max(0, deadline - time.monotonic()))
        except queue.Empty:
            raise TimeoutError("Waiting for engine event") from None
        if isinstance(item, Exception):
            raise item
        when, fields = item
        kind = fields[0]
        if kind in ("frames", "frames-off"):
            self.sequence = 0
            if self.ring:
                self.ring.close()
                self.ring = None
            self.layout = Layout.parse(fields) if kind == "frames" else None
            if self.layout:
                try:
                    self.ring = Ring(self.layout)
                except FileNotFoundError:
                    pass  # A newer layout may already have replaced it.
            else:
                require(len(fields) == 2, "Invalid frames-off")
        elif kind == "frame":
            require(len(fields) == 3 and 0 < int(fields[2]) < 2**64, "Invalid frame")
            require(int(fields[2]) > self.sequence, "Frame sequence did not advance")
            self.sequence = int(fields[2])
        elif kind == "paused":
            require(len(fields) == 1, "Invalid pause event")
        elif kind == "resumed":
            require(len(fields) == 2 and 0 <= int(fields[1]) < 2**63, "Invalid resume event")
        return when, fields

    def wait(self, kind, since):
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            when, fields = self.event(deadline)
            if when >= since and fields[0] == kind:
                return fields
        raise TimeoutError(f"Waiting for {kind}")
