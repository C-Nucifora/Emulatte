"""Read the guest draft's dedicated capture socket without retaining any pictures."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from dataclasses import asdict
import json
import re
import socket
import struct
import threading
import time

from accessibility import text_session
from mirror import cleanup
from protocol import receive, require, send_json
from transition_report import Frame, exposed, scan


def read_frame(stream, sequence, size, pause=None):
    # EOF can fall anywhere in a header or pixel row. Never analyse partial data.
    prefix = stream.read(4)
    if not prefix:
        return None
    if len(prefix) != 4:
        raise EOFError("header length")
    length, = struct.unpack(">I", prefix)
    require(0 < length <= 1 << 20, "Bad frame header length")
    payload = stream.read(length)
    if len(payload) < length:
        raise EOFError("header")
    header = json.loads(payload)
    width, height = size
    require(header.get("v") == 1 and header.get("ok") is True and header.get("event") == "FRAME"
            and header["sequence"] == sequence and header["format"] == "RGBX8888"
            and (header["width"], header["height"]) == size
            and header["bytes"] == width * height * 4 and type(header["timestampNs"]) is int,
            f"Unexpected header {header}")
    count = header["bytes"]
    if pause:
        data = stream.read(4096)
        require(len(data) == 4096, "Stream ended before pause")
        pause()
        data += stream.read(count - len(data))
    else:
        data = stream.read(count)
    if len(data) != count:
        raise EOFError(f"pixels {len(data)}/{count}")
    now = time.monotonic_ns()
    region, hits = scan(data, width, height)
    return Frame(sequence, header["timestampNs"], now, region, hits)


class Capture:
    def __init__(self, guest, row, folder, duration, pause=False, stall_seconds=0):
        self.guest = guest
        self.request = dict(display=row["id"], uniqueID=row["uniqueID"], durationMs=duration)
        self.size = row["width"], row["height"]
        if row["rotation"] % 180:
            self.size = self.size[::-1]
        self.folder = folder
        self.frames = []
        self.partial = None
        self.stall_seconds = stall_seconds
        self.pause = pause
        self.paused = threading.Event()
        self.resume = threading.Event()
        self.started = threading.Event()

    def block(self):
        self.paused.set()
        if not self.resume.wait(self.guest.timeout + self.stall_seconds + 5):
            raise TimeoutError("Reader was never resumed")

    def read(self):
        with self.guest.request("capture.frames", **self.request) as (sock, stream), \
                (self.folder / "frames.jsonl").open("w") as log:
            self.socket = sock
            ready = receive(stream)
            require(ready["event"] == "ready" and ready["display"] == self.request["display"]
                    and ready["session"], "Bad capture identity")
            self.token = ready["session"]
            while True:
                sequence = len(self.frames) + 1
                try:
                    frame = read_frame(stream, sequence, self.size,
                                       self.block if self.pause and sequence == 4 else None)
                except EOFError as error:
                    self.partial = str(error)
                    return
                if frame is None:
                    return
                # Keep colour evidence even if a source change also broke the image clock.
                log.write(json.dumps(asdict(frame)) + "\n")
                self.frames.append(frame)
                if len(self.frames) > 1:
                    require(frame.image_ns > self.frames[-2].image_ns, "Image clock went backwards")
                self.started.set()

    def pending(self, condition, start):
        last = self.frames[-1] if self.frames else None
        return (f"waiting for {condition} in {self.folder} elapsed_ms={(time.monotonic() - start) * 1000:.1f} "
                f"sequence={last.sequence if last else 'none'} region={last.region if last else 'none'}")

    def wait(self, predicate, condition):
        start = time.monotonic()
        while not predicate():
            if self.task.done():
                try:
                    self.task.result()
                except TimeoutError as error:
                    raise TimeoutError(f"Reader timed out {self.pending(condition, start)}") from error
                if predicate():
                    return
                raise ValueError(f"Capture ended {self.pending(condition, start)}")
            if time.monotonic() - start >= self.guest.timeout:
                raise TimeoutError(f"Timed out {self.pending(condition, start)}")
            time.sleep(0.01)

    def wait_end(self, condition):
        start = time.monotonic()
        try:
            self.task.result(timeout=self.guest.timeout)
        except TimeoutError as error:
            raise TimeoutError(f"Timed out {self.pending(condition, start)}") from error

    def stop(self):
        self.guest.call("capture.stop", display=self.request["display"], session=self.token)

    @contextmanager
    def running(self):
        with ThreadPoolExecutor() as pool:
            self.task = pool.submit(self.read)
            try:
                self.wait(self.started.is_set, "first complete frame")
                yield self
            finally:
                self.resume.set()
                try:
                    with cleanup("capture stop"):
                        if not self.task.done() and hasattr(self, "token"):
                            self.stop()
                        self.wait_end("EOF after stop")
                finally:
                    with cleanup("capture socket shutdown"):
                        if not self.task.done() and getattr(self, "socket", None):
                            self.socket.shutdown(socket.SHUT_RDWR)

    def report(self, scene=None):
        frames = self.frames
        gaps = [(b.image_ns - a.image_ns) / 1e6 for a, b in zip(frames, frames[1:])]
        span = (frames[-1].host_ns - frames[0].host_ns) / 1e9
        counts = {}
        for frame in frames:
            for name in frame.hits:
                counts[name] = counts.get(name, 0) + 1
        fps = (len(frames) - 1) / span if span else None
        size = self.size[0] * self.size[1] * 4
        return dict(frames=len(frames), fps=round(fps, 2) if fps else None,
                    mb_s=round(size * fps / 1e6, 2) if fps else None, payload_bytes=size * len(frames),
                    largest_gap_ms=max(gaps, default=None), partial=self.partial, colours=counts,
                    exposed_frames=sum(exposed(scene, f) for f in frames))


def memory(dump):
    found = re.search(r"TOTAL PSS:\s*([\d,]+)", dump)
    require(found, "Missing guest TOTAL PSS")
    return int(found[1].replace(",", ""))


def typing(guest, port):
    with ExitStack() as stack:
        sock, stream, state = text_session(stack, guest, port)
        editor = (state["event"] == "editor" and not state["password"]
                  and state["package"] == "org.local.emulatte.transitions")
        # Never send user text. When focus leaves the fixture, probe just the link.
        start = time.monotonic_ns()
        send_json(sock, "commit", seq=1, text="x" if editor else "")
        while True:
            reply = receive(stream)
            if reply["event"] == "applied":
                require(reply["seq"] == 1, "Wrong typing acknowledgement")
                return dict(commit_ms=(time.monotonic_ns() - start) / 1e6, editor=editor)
            require(reply["event"] in ("editor", "idle", "caret"), str(reply))


@contextmanager
def performance(lab, folder):
    stop = threading.Event()
    samples = []
    lab.sampling = threading.Event()

    def measure():
        lab.sampling.wait()
        with (folder / "performance.jsonl").open("w") as log:
            while not stop.is_set() or not samples:
                row = dict(host_ns=time.monotonic_ns())
                row.update(typing(lab.guest, lab.args.port))
                dump = lab.shell("dumpsys", "meminfo", "org.local.emulatte.guest")
                row["pss_kib"] = memory(dump)
                samples.append(row)
                print(json.dumps(row), file=log, flush=True)
                if stop.wait(1):
                    break

    with ThreadPoolExecutor() as pool:
        task = pool.submit(measure)
        try:
            yield samples
        finally:
            stop.set()
            lab.sampling.set()
            with cleanup("performance sampling"):
                task.result()
