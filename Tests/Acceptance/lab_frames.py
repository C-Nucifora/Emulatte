"""Time the synthetic typing marker at the headless engine's frame event."""

from contextlib import ExitStack, suppress
import socket
import threading
import time

from frames import BUFFERS, PAGE, Layout, Ring
from protocol import connect, require

PANEL = (720, 1280)  # DisplayManager.panel, in display pixels
BITS = {b"\0\0\0\xff": "0", b"\xff" * 4: "1"}  # Both BGRA and RGBA


def cells(ring, sequence, x, y):
    """Like Ring.snapshot(exact=True), but read only the 40 cell centres."""
    before = ring.sequence
    require(before >= sequence, "Unpublished typing frame")
    # The producer can already be writing the slot after the newest one.
    if before - sequence >= BUFFERS - 1:
        return None
    start = PAGE + sequence % BUFFERS * ring.layout.slot_size + y * ring.layout.stride + x * 4
    bits = "".join(BITS.get(ring.data[i:i + 4], "?") for i in range(start, start + 40 * 16, 16))
    after = ring.sequence
    require(after >= before, "Typing frame counter restarted")
    return bits if after - sequence < BUFFERS - 1 else None


def prefix(bits, token):
    if not bits.startswith(f"{0xb6:08b}"):
        return None  # No marker on this frame.
    require("?" not in bits, "Invalid typing marker colour")
    require(int(bits[8:32], 2) == token, "Stale typing marker")
    length = int(bits[32:36], 2)
    require(length <= 10 and int(bits[36:], 2) == (length ^ 0xf), "Invalid typing prefix")
    return length


class TypingFrames:
    """Subscribe before the first commit. Keep the first event for each exact prefix."""

    def __init__(self, args, bounds, token):
        require(type(args.port) is int and 1 <= args.port <= 15
                and type(args.display) is int and args.display > 0, "Expected a lab app panel")
        require(type(token) is int and 0 < token < 1 << 24, "Invalid typing session")
        require(isinstance(bounds, (list, tuple)) and len(bounds) == 4
                and all(type(n) is int for n in bounds), "Invalid lab field bounds")
        left, top, right, bottom = bounds
        require(0 <= left <= right - 168 and right <= PANEL[0] and 0 <= top <= bottom - 12
                and bottom <= PANEL[1], "Typing marker outside the field or panel")
        self.x, self.y = right - 168 + 2, top + 8 + 2
        self.token = token
        self.args = args
        self.port, self.display = args.port, args.display
        self.ring = None
        self.ready = threading.Event()
        self.done = threading.Event()
        self.error = None
        self.sequence = self.gaps = self.overtaken = self.repeated = 0
        self.last = -1
        self.arrivals = [None] * 11  # Index zero is the empty baseline.

    def __enter__(self):
        with ExitStack() as stack:
            sock = connect(stack, self.args.runtime / "control.sock", self.args.timeout)
            stream = stack.enter_context(sock.makefile("rb"))
            # A layout can precede the reply, so the reader handles both on this stream.
            sock.sendall(f"subscribe {self.port}\n".encode())
            sock.settimeout(None)
            reader = threading.Thread(target=self._read, args=(stream,))

            def stop():
                with suppress(OSError):
                    sock.shutdown(socket.SHUT_RDWR)
                reader.join()
                if self.ring:
                    self.ring.close()

            reader.start()
            stack.callback(stop)
            self._wait(self.ready, "empty typing marker and subscription reply")
            self.stack = stack.pop_all()
        return self

    def __exit__(self, *exc):
        self.stack.close()

    def _wait(self, event, expected):
        if not event.wait(self.args.timeout):
            raise TimeoutError(f"Waiting for {expected}")
        if self.error:
            raise self.error

    def _read(self, stream):
        subscribed = False
        try:
            for line in stream:
                when = time.monotonic_ns()
                require(line.endswith(b"\n"), "Incomplete engine event")
                fields = line[:-1].decode().split(" ", 7)
                kind = fields[0]
                if kind in ("frames", "frame", "frames-off"):
                    require(len(fields) >= 2 and fields[1].isascii() and fields[1].isdecimal()
                            and int(fields[1]) < 16, "Invalid frame port")
                    if int(fields[1]) != self.port:
                        continue
                    require(all(n.isascii() and n.isdecimal() for n in fields[2:7]), "Invalid frame number")
                if kind == "frames":
                    require(self.ring is None, "Typing frame layout changed")
                    layout = Layout.parse(fields)
                    require((layout.width, layout.height) == PANEL, "Wrong typing panel size")
                    self.ring = Ring(layout)
                elif kind == "frames-off":
                    raise ValueError("Typing panel disconnected")
                elif kind == "frame":
                    require(self.ring and len(fields) == 3, "Invalid frame or missing layout")
                    self._frame(int(fields[2]), when)
                elif kind == "ok":
                    require(not subscribed and len(fields) == 1, "Invalid subscription reply")
                    subscribed = True
                elif kind == "error":
                    raise ValueError("Engine rejected the typing frame subscription")
                if subscribed and self.last == 0:
                    self.ready.set()
                if self.last == 10:
                    return
            raise ConnectionError("Engine closed the typing frame subscription")
        except Exception as error:
            self.error = error
        finally:
            self.ready.set()
            self.done.set()

    def _frame(self, sequence, when):
        require(self.sequence < sequence < 1 << 64, "Invalid or stale typing frame sequence")
        if self.sequence:
            self.gaps += sequence - self.sequence - 1
        self.sequence = sequence
        bits = cells(self.ring, sequence, self.x, self.y)
        if bits is None:
            self.overtaken += 1
            return
        length = prefix(bits, self.token)
        if length is None:
            return
        require(length == 0 or self.ready.is_set(), "Expected an empty typing marker before typing")
        require(length >= self.last, "Typing prefix regressed")
        if length == self.last:
            self.repeated += 1
        else:
            self.last = length
            self.arrivals[length] = when

    def finish(self, sent_ns):
        """Time each send to its first matching event, and gaps between observed nonempty prefixes."""
        require(len(sent_ns) == 10 and all(type(t) is int for t in sent_ns)
                and self.arrivals[0] <= sent_ns[0] and all(a < b for a, b in zip(sent_ns, sent_ns[1:])),
                "Expected ten ordered sends after the empty typing marker")
        self._wait(self.done, "final typing marker")
        times = self.arrivals[1:]
        require(times[-1] is not None, "Missing final typing marker")
        require(all(t is None or t > sent for t, sent in zip(times, sent_ns)),
                "Typing marker showed an unsent prefix")
        delays = [None if t is None else (t - sent) / 1_000_000 for t, sent in zip(times, sent_ns)]
        seen = [t for t in times if t is not None]
        return dict(port=self.port, display=self.display, generation=self.ring.layout.generation,
                    prefix_ms=delays, final_ms=delays[-1],
                    change_gap_ms=[(b - a) / 1_000_000 for a, b in zip(seen, seen[1:])],
                    sequence_gaps=self.gaps, overtaken=self.overtaken, repeated=self.repeated,
                    skipped=[i for i, t in enumerate(times, 1) if t is None])
