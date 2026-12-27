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
import json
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
    stream = sock.makefile("rb")
    sock.sendall(f"subscribe {display}\n".encode())
    reply = stream.readline().decode().strip()
    if reply != "ok":
        raise ConnectionError(f"The engine answered {reply!r} to subscribe")
    started = now()
    launch()
    times = []
    while True:
        left = seconds - (now() - started)
        if left <= 0:
            return times
        sock.settimeout(left)
        try:
            line = stream.readline()
        except (socket.timeout, TimeoutError):
            return times
        if not line:
            return times
        words = line.decode(errors="replace").split()
        if words[:2] == ["frame", str(display)]:
            times.append(now() - started)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--runtime", required=True, type=Path, help="the folder with control.sock")
    parser.add_argument("--display", type=int, default=0)
    parser.add_argument("--seconds", type=float, default=90)
    parser.add_argument("launch", nargs="*", help="a command that starts the app, after --")
    args = parser.parse_args(argv)

    def launch():
        if args.launch:
            subprocess.run(args.launch, check=True, stdout=subprocess.DEVNULL)
    with socket.socket(socket.AF_UNIX) as sock:
        sock.connect(str(args.runtime / "control.sock"))
        times = frame_times(sock, args.display, args.seconds, launch)
    print(json.dumps(dict(display=args.display, seconds=args.seconds, **summary(times, args.seconds))))
    return 0


if __name__ == "__main__":
    sys.exit(main())
