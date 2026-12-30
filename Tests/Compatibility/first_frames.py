#!/usr/bin/env python3
"""When a display's picture changes after a launch, from the engine's event stream.

The engine sends a `frame` event for a display only when its pixels changed. This program
subscribes to one display, runs a launch command if it is given one, and notes when each
event comes. It prints one JSON line: when the first changed frame came, and every time of
more than a second without one, with when it began and ended.

    python3 -B Tests/Compatibility/first_frames.py --runtime "$RUNTIME" --display 0 \\
        --seconds 90 -- adb -s "$SERIAL" shell monkey -p com.example.game 1

It reads no pixels and keeps no picture. It cannot tell a menu that stands still from a
display that waits for the compiler: both send no frames. So it lists every gap and picks
none. The engine's log says which of them was the compiler's (see shader-start.md)."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
import json
import math
from pathlib import Path
import socket
import subprocess
import sys
import time


# A shorter time without a frame is no gap: a menu that moves slowly has those.
GAP = 1.0


def summary(times, seconds):
    """What a list of frame times says, in seconds from the launch: every gap of more than
    GAP seconds, in order, as [began, ended, length]. The window is closed at `seconds`. A
    gap that reaches the window's end has no end of its own (None): the display stood still
    from then on, which a menu does too."""
    times = sorted(time for time in times if 0 <= time <= seconds)
    edges = [0.0, *times, float(seconds)]
    gaps = [[round(earlier, 3), round(later, 3) if later < seconds else None, round(later - earlier, 3)]
            for earlier, later in zip(edges, edges[1:]) if later - earlier > GAP]
    return {"frames": len(times), "first": round(times[0], 3) if times else None, "gaps": gaps}


def frame_times(sock, display, seconds, launch, now=time.monotonic):
    """Subscribes, launches, and gives the times of the display's frame events."""
    with sock.makefile("rb") as stream:
        sock.sendall(f"subscribe {display}\n".encode())
        reply = stream.readline()
        if not reply.endswith(b"\n"):
            raise ConnectionError("The engine closed the frame stream")
        if reply.strip() != b"ok":
            raise ConnectionError(f"The engine answered {reply!r} to subscribe")
        started = now()
        launch()
        return _observe(sock, stream, display, seconds, started, now)


def _observe(sock, stream, display, seconds, started, now):
    times = []
    port = str(display).encode()
    pending = bytearray()
    while True:
        left = seconds - (now() - started)
        if left <= 0:
            break
        sock.settimeout(left)
        try:
            # Recheck the deadline between reads, even for a fragmented line.
            chunk = stream.read1()
        except (socket.timeout, TimeoutError):
            break
        if not chunk:
            raise ConnectionError("The engine closed the frame stream")
        when = now() - started
        pending.extend(chunk)
        lines = pending.split(b"\n")
        pending = lines.pop()
        for line in lines:
            words = line.split()
            if words == [b"frames-off", port]:
                raise ConnectionError(f"Display {display} disconnected during the measurement")
            if len(words) != 3 or words[:2] != [b"frame", port]:
                continue
            # The engine numbers frames with a positive UInt64 for each layout.
            sequence = words[2]
            if sequence.isdigit() and len(sequence) <= 20 and 0 < int(sequence) < 2**64:
                times.append(when)
    if pending:
        raise ConnectionError("The measurement ended with an incomplete engine event")
    return times


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--runtime", required=True, type=Path, help="the folder with control.sock")
    parser.add_argument("--display", type=int, default=0)
    parser.add_argument("--seconds", type=float, default=90)
    parser.add_argument("launch", nargs="*", help="a command that starts the app, after --")
    args = parser.parse_args(argv)
    if not math.isfinite(args.seconds) or args.seconds <= 0:
        parser.error("--seconds must be finite and positive")

    with socket.socket(socket.AF_UNIX) as sock, ThreadPoolExecutor() as executor:
        sock.connect(str(args.runtime / "control.sock"))
        command = None

        def run_command():
            try:
                subprocess.run(args.launch, check=True, stdout=subprocess.DEVNULL)
            except (OSError, subprocess.CalledProcessError):
                # Wake the reader so a failed launch does not wait for the whole sample.
                with suppress(OSError):
                    sock.shutdown(socket.SHUT_RD)
                raise

        def launch():
            nonlocal command
            if args.launch:
                # Keep reading while adb is still waiting for the launch to finish.
                command = executor.submit(run_command)

        try:
            times = frame_times(sock, args.display, args.seconds, launch)
        finally:
            if command is not None:
                command.result()
    print(json.dumps(dict(display=args.display, seconds=args.seconds, **summary(times, args.seconds))))
    return 0


if __name__ == "__main__":
    sys.exit(main())
