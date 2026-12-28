"""Time synthetic typing and tap markers at the headless engine's frame event."""

from contextlib import ExitStack, suppress
import socket
import threading
import time

from frames import BUFFERS, PAGE, Layout, Ring
from protocol import connect, require

PANEL = (720, 1280)  # DisplayManager.panel, in display pixels
BITS = {b"\0\0\0\xff": "0", b"\xff" * 4: "1"}  # Both BGRA and RGBA


def cells(ring, sequence, x, y, kind="typing"):
    """Like Ring.snapshot(exact=True), but read only the 40 cell centres."""
    before = ring.sequence
    require(before >= sequence, f"Unpublished {kind} frame")
    # The producer can already be writing the slot after the newest one.
    if before - sequence >= BUFFERS - 1:
        return None
    start = PAGE + sequence % BUFFERS * ring.layout.slot_size + y * ring.layout.stride + x * 4
    bits = "".join(BITS.get(ring.data[i:i + 4], "?") for i in range(start, start + 40 * 16, 16))
    after = ring.sequence
    require(after >= before, f"{kind.capitalize()} frame counter restarted")
    return bits if after - sequence < BUFFERS - 1 else None


def _number(bits, token, kind, field):
    require("?" not in bits, f"Invalid {kind} marker colour")
    require(int(bits[8:32], 2) == token, f"Stale {kind} marker")
    n = int(bits[32:36], 2)
    require(n <= 10 and int(bits[36:], 2) == (n ^ 0xf), f"Invalid {kind} {field}")
    return n


def prefix(bits, token):
    if not bits.startswith(f"{0xb6:08b}"):
        return None  # No marker on this frame.
    return _number(bits, token, "typing", "prefix")


class _MarkerFrames:
    def __init__(self, args, token):
        require(type(args.port) is int and 1 <= args.port <= 15
                and type(args.display) is int and args.display > 0, "Expected a lab app panel")
        require(type(token) is int and 0 < token < 1 << 24, f"Invalid {self.kind} session")
        self.token = token
        self.args = args
        self.port, self.display = args.port, args.display
        self.background = {}  # Port to sequence. None until we receive the layout.
        self.ring = None
        self.ready = threading.Event()
        self.done = threading.Event()
        self.changed = threading.Condition()
        self.error = None
        self.sequence = self.gaps = self.overtaken = self.repeated = 0
        self.last = -1
        self.arrivals = [None] * 11  # Index zero is the empty baseline.

    def __enter__(self):
        with ExitStack() as stack:
            sock = connect(stack, self.args.runtime / "control.sock", self.args.timeout)
            stream = stack.enter_context(sock.makefile("rb"))
            # A layout can precede the reply, so the reader handles both on this stream.
            ports = " ".join(map(str, (self.port, *self.background)))
            sock.sendall(f"subscribe {ports}\n".encode())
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
            self._wait(self.ready, f"empty {self.kind} marker and subscription reply")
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
                port = None
                if kind in ("frames", "frame", "frames-off"):
                    require(len(fields) >= 2 and fields[1].isascii() and fields[1].isdecimal()
                            and int(fields[1]) < 16, "Invalid frame port")
                    port = int(fields[1])
                    if port != self.port and port not in self.background:
                        continue
                    require(all(n.isascii() and n.isdecimal() for n in fields[2:7]), "Invalid frame number")
                if port in self.background:
                    self._background_frame(port, kind, fields)
                elif kind == "frames":
                    require(self.ring is None, f"{self.kind.capitalize()} frame layout changed")
                    layout = Layout.parse(fields)
                    require((layout.width, layout.height) == PANEL, f"Wrong {self.kind} panel size")
                    self.ring = Ring(layout)
                elif kind == "frames-off":
                    raise ValueError(f"{self.kind.capitalize()} panel disconnected")
                elif kind == "frame":
                    require(self.ring and len(fields) == 3, "Invalid frame or missing layout")
                    self._frame(int(fields[2]), when)
                elif kind == "ok":
                    require(not subscribed and len(fields) == 1, "Invalid subscription reply")
                    subscribed = True
                elif kind == "error":
                    raise ValueError(f"Engine rejected the {self.kind} frame subscription")
                if subscribed and self.last == 0 and all(self.background.values()):
                    self.ready.set()
                if self.last == 10:
                    return
            raise ConnectionError(f"Engine closed the {self.kind} frame subscription")
        except Exception as error:
            with self.changed:
                self.error = error
                self.changed.notify_all()
        finally:
            self.ready.set()
            self.done.set()

    def _frame(self, sequence, when):
        require(self.sequence < sequence < 1 << 64, f"Invalid or stale {self.kind} frame sequence")
        if self.sequence:
            self.gaps += sequence - self.sequence - 1
        self.sequence = sequence
        bits = cells(self.ring, sequence, self.x, self.y, self.kind)
        if bits is None:
            self.overtaken += 1
            return
        with self.changed:
            n = self._decode(bits, when)
            if n is None:
                return
            if n == self.last:
                self.repeated += 1
            else:
                self.last = n
                self.arrivals[n] = when
                self.changed.notify_all()

    def finish(self, sent_ns):
        """Time each send to its first matching event and the gaps between changes."""
        require(len(sent_ns) == 10 and all(type(t) is int for t in sent_ns)
                and self.arrivals[0] <= sent_ns[0] and all(a < b for a, b in zip(sent_ns, sent_ns[1:])),
                f"Expected ten ordered sends after the empty {self.kind} marker")
        self._wait(self.done, f"final {self.kind} marker")
        times = self.arrivals[1:]
        require(times[-1] is not None, f"Missing final {self.kind} marker")
        require(all(t is None or t > sent for t, sent in zip(times, sent_ns)),
                f"{self.kind.capitalize()} marker showed an unsent prefix")
        delays = [None if t is None else (t - sent) / 1_000_000 for t, sent in zip(times, sent_ns)]
        seen = [t for t in times if t is not None]
        return dict(port=self.port, display=self.display, generation=self.ring.layout.generation,
                    prefix_ms=delays, final_ms=delays[-1],
                    change_gap_ms=[(b - a) / 1_000_000 for a, b in zip(seen, seen[1:])],
                    sequence_gaps=self.gaps, overtaken=self.overtaken, repeated=self.repeated,
                    skipped=[i for i, t in enumerate(times, 1) if t is None])


class TypingFrames(_MarkerFrames):
    """Subscribe before the first commit. Keep the first event for each exact prefix."""

    kind = "typing"

    def __init__(self, args, bounds, token):
        super().__init__(args, token)
        require(isinstance(bounds, (list, tuple)) and len(bounds) == 4
                and all(type(n) is int for n in bounds), "Invalid lab field bounds")
        left, top, right, bottom = bounds
        require(0 <= left <= right - 168 and right <= PANEL[0] and 0 <= top <= bottom - 12
                and bottom <= PANEL[1], "Typing marker outside the field or panel")
        self.x, self.y = right - 168 + 2, top + 8 + 2

    def _decode(self, bits, when):
        length = prefix(bits, self.token)
        if length is not None:
            require(length == 0 or self.ready.is_set(), "Expected an empty typing marker before typing")
            require(length >= self.last, "Typing prefix regressed")
        return length


class TapFrames(_MarkerFrames):
    """Arm one up event at a time. Its frame can arrive before the sender calls wait."""

    kind = "tap"
    x, y = 282, 482

    def __init__(self, args, token, background=()):
        super().__init__(args, token)
        for port in background:
            require(type(port) is int and 1 <= port <= 15 and port != self.port
                    and port not in self.background, "Invalid background port")
            self.background[port] = None
        self.events = dict.fromkeys(self.background, 0)
        self.armed = self.armed_at = None
        self.sent = []

    def _background_frame(self, port, kind, fields):
        # Keep the other panels rendering. Never open their shared memory.
        previous = self.background[port]
        if kind == "frames":
            require(previous is None, "Background layout changed")
            layout = Layout.parse(fields)
            require((layout.width, layout.height) == PANEL, "Wrong background panel size")
            self.background[port] = 0
        elif kind == "frames-off":
            raise ValueError("Background panel disconnected")
        else:
            require(previous is not None and len(fields) == 3 and previous < int(fields[2]) < 1 << 64,
                    "Invalid background frame or missing layout")
            self.background[port] = int(fields[2])
            if self.last >= 1:
                self.events[port] += 1

    def _decode(self, bits, when):
        if not bits.startswith(f"{0xd2:08b}"):
            require(self.last < 0, "Tap marker disappeared")
            return None
        n = _number(bits, self.token, self.kind, "count")
        if n != self.last:
            require(n == self.last + 1, "Tap count skipped or regressed")
            if n:
                require(n == self.armed and when > self.armed_at, "Tap marker advanced before arming")
        return n

    def arm(self, n):
        """Call before taking the monotonic timestamp for the up event."""
        with self.changed:
            if self.error:
                raise self.error
            require(self.ready.is_set() and self.armed is None and type(n) is int
                    and n == self.last + 1 and 1 <= n <= 10, "Arm one tap at a time in order")
            self.armed, self.armed_at = n, time.monotonic_ns()

    def wait(self, n, sent_ns):
        """Return milliseconds from the up event to the first frame showing this count."""
        with self.changed:
            require(type(n) is int and n == self.armed and n == len(self.sent) + 1, "Expected the armed tap")
            require(type(sent_ns) is int and sent_ns >= self.armed_at, "Tap sent before arming")
            self.sent.append(sent_ns)
            if not self.changed.wait_for(lambda: self.error or self.last == n, self.args.timeout):
                raise TimeoutError(f"Waiting for tap marker {n}")
            if self.error:
                raise self.error
            when = self.arrivals[n]
            require(when > sent_ns, "Tap marker advanced before the up event")
            self.armed = None
            return (when - sent_ns) / 1_000_000

    def finish(self, sent):
        require(self.armed is None and len(self.sent) == 10 and sent == self.sent,
                "Expected the up times of ten completed taps")
        result = super().finish(sent)
        if self.background:
            require(all(self.events.values()), "Background panel stalled between first and last tap")
            result["background_frames"] = self.events
        return result
