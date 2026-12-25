"""Check Android's output on a disposable Gate 2 CPU display. Never save frame bytes."""

import argparse
from pathlib import Path
import select
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/GuestService/vdm"))
from gate2 import Control, DENSITY, HEIGHT, WIDTH, connect, read_exact, receive, send

PACKAGE = "org.local.emulatte.redaction"
ACTIVITY = PACKAGE + ".Main"
WINDOW = 17
KEYCODE_A = 29
SCENES = (
    ("window.control", "green", "blue"),
    ("window.secure", "green", "black"),
    ("window.replaced", "green", "yellow"),
    ("child.control", "cyan", "blue"),
    ("child.secure", "cyan", "black"),
    ("child.replaced", "cyan", "yellow"),
)
RGB = dict(green=b"\x00\xff\x00", cyan=b"\x00\xff\xff", blue=b"\x00\x00\xff",
           black=b"\x00\x00\x00", yellow=b"\xff\xff\x00")


def matches(pixels, outside, centre):
    # Look for either reserved colour anywhere, even on a transition frame.
    # Ignore alpha and avoid matching RGB bytes across pixel boundaries.
    if any(r == 255 and g == 0 and b in (0, 255)
           for r, g, b in zip(pixels[0::4], pixels[1::4], pixels[2::4])):
        raise ValueError("protected test colour reached the CPU stream")

    # Inspect solid interiors, away from window edges, system bars and shadows.
    # Ignore alpha. The two outside strips distinguish redaction from a blank display.
    def solid(left, right, colour):
        row = RGB[colour] * (right - left)
        for y in range(HEIGHT * 3 // 8, HEIGHT * 5 // 8):
            line = pixels[(y * WIDTH + left) * 4:(y * WIDTH + right) * 4]
            del line[3::4]
            if line != row:
                return False
        return True

    return (solid(WIDTH // 8, WIDTH * 3 // 16, outside)
            and solid(WIDTH * 13 // 16, WIDTH * 7 // 8, outside)
            and solid(WIDTH * 5 // 16, WIDTH * 11 // 16, centre))


def expect(message, **fields):
    expected = dict(v=1, ok=True, **fields)
    if not isinstance(message, dict) or any(type(message.get(k)) is not type(v) or message[k] != v
                                            for k, v in expected.items()):
        raise ValueError("missing or unexpected Gate 2 reply")
    return message


def observe(sock, identity, previous, scene, args):
    name, outside, centre = scene
    deadline = time.monotonic() + args.timeout
    matched = None
    while True:
        now = time.monotonic()
        if now >= deadline:
            raise ValueError(f"{name} did not settle on {outside} around {centre}")
        # We release before scanning, so a new frame can be waiting when the
        # interval ends. Gate 2 allows one outstanding frame. Check that one
        # without waiting for a continuously publishing stream to go quiet.
        until = min(deadline, matched + args.settle) if matched is not None else deadline
        settled = now >= until
        if not select.select([sock], [], [], max(0, until - now))[0]:
            if settled:
                break
            continue
        sock.settimeout(max(0, deadline - time.monotonic()))
        header = expect(receive(sock), event="FRAME", format="RGBA8888", resource=0,
                        width=WIDTH, height=HEIGHT, bytes=WIDTH * HEIGHT * 4, **identity)
        sequence = header.get("sequence")
        if type(sequence) is not int or sequence <= previous:
            raise ValueError("stale frame sequence")
        pixels = read_exact(sock, header["bytes"])
        send(sock, "vdm.release", sequence=sequence, **identity)
        previous = sequence
        if matches(pixels, outside, centre):
            if settled and time.monotonic() < deadline:
                break
            if matched is None:
                matched = time.monotonic()
        else:
            matched = None
    print(f"PASS {name}: {outside} around {centre}, sequence {previous}", flush=True)
    return previous


def run(args):
    control = Control(args.runtime, lambda *_: None)
    try:
        ready = control.wait(lambda m: m.get("event") == "ready" or not m.get("ok"), args.timeout)
        session = expect(ready, event="ready")["session"]
        if not isinstance(session, str) or not session:
            raise ValueError("missing session")
        opened = expect(control.command("open", args.timeout, window=WINDOW, package=PACKAGE,
                                        width=WIDTH, height=HEIGHT, density=DENSITY,
                                        mode="cpu", ime="hide"), window=WINDOW)
        identity = dict(window=WINDOW, generation=opened["generation"])
        display = opened["display"]
        if any(type(n) is not int or n <= 0 for n in (display, identity["generation"])):
            raise ValueError("invalid virtual display or generation")

        def command(op, **fields):
            expect(control.command(op, args.timeout, **identity, **fields), display=display, **identity)

        with connect(args.runtime, "vdm.frames", session=session, **identity) as sock:
            sock.settimeout(args.timeout)
            expect(receive(sock), event="ready", **identity)
            command("launch", activity=ACTIVITY)
            top = control.wait(lambda m: "event" in m and m.get("window") == WINDOW, args.timeout)
            expect(top, event="top", package=PACKAGE, activity=ACTIVITY, display=display, **identity)
            previous = 0
            for scene in SCENES:
                if previous:
                    if control.ended or control.find(lambda m: m.get("window") == WINDOW
                                                     and "event" in m and m != top):
                        raise ValueError("test activity no longer alone on the display")
                    command("key", action="down", keyCode=KEYCODE_A)
                    command("key", action="up", keyCode=KEYCODE_A)
                previous = observe(sock, identity, previous, scene, args)
            command("close")
    finally:
        control.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("--timeout", type=float, default=20.0, help="Gate 2 response or scene timeout")
    parser.add_argument("--settle", type=float, default=1.0, help="seconds of matching frames")
    args = parser.parse_args()
    if not 0 < args.settle < args.timeout:
        parser.error("use a positive settle time shorter than the timeout")
    try:
        run(args)
    except (OSError, EOFError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"FAIL redaction: {error}")
