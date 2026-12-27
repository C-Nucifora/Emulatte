"""Check engine_starter.py --window 3 on an unlocked, disposable Android 17 release.

Keep other display managers closed and leave the selected app port free.
"""

import argparse
from contextlib import ExitStack
import math
from pathlib import Path
import select
import socket
import time

from accessibility import event
from device_common import checked_reply
from device_suite import displays
from engine_starter import sockets
from frames import Unavailable
from lab import DisplayManager, emit
from lab_window import denied
from protocol import Guest, Rejected, command, connect, require


def check_lease(args, screen, leave_early):
    port = args.window
    prefix = f"window-{port}-"
    window = Guest(args.runtime, args.timeout)
    # The starter selects 5702 by role. Only the engine writes the port byte.
    window.path = args.runtime / (prefix + "vsock.sock")
    with ExitStack() as stack:
        control = connect(stack, args.runtime / (prefix + "control.sock"), args.timeout)
        events = stack.enter_context(control.makefile("rb"))
        try:
            # Losing the last control connection also ends the guest streams.
            command(control, events, f"subscribe {port}")
            if not leave_early:
                denied(window, "install")  # No package, parts or bytes.
                emit(event="install-refused", error="unknown operation")
            expected = {port: screen}
            require(displays(window.call("displays")) == expected, "Wrong window display list")
            guest, watch = stack.enter_context(window.request("displays.watch"))
            require(displays(event(watch, "displays")) == expected, "Wrong window display watch")
            for sock in select.select([control, guest], [], [], 0)[0]:
                require(sock.recv(1, socket.MSG_PEEK), "Window stream closed before lease end")
        finally:
            with ExitStack() as end:
                sock = connect(end, args.runtime / (prefix + "end.sock"), args.timeout)
                if not leave_early:
                    reply = end.enter_context(sock.makefile("rb")).readline()
                    require(reply == b"accepted\n", f"Lease end returned {reply!r}")

        # A subscription can still have frames buffered when the engine answers.
        for name, sock, stream in (("subscribe", control, events), ("displays.watch", guest, watch)):
            deadline = time.monotonic() + args.timeout
            try:
                while True:
                    left = deadline - time.monotonic()
                    if left <= 0:
                        raise TimeoutError
                    sock.settimeout(left)
                    if not stream.read1():
                        break
            except (TimeoutError, socket.timeout) as error:
                raise TimeoutError(f"{name} stayed open after lease end") from error


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--disposable-runtime", dest="runtime", type=Path, required=True)
    parser.add_argument("--window", type=int, choices=range(1, 16), default=3)
    parser.add_argument("--timeout", type=float, default=10)
    args = parser.parse_args(argv)
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Use a positive finite timeout")
    port = args.window
    for name, _ in sockets([port]):
        require((args.runtime / name).is_socket(), f"Missing {name}. Start with --window {port}")
    with ExitStack() as stack:
        manager = DisplayManager(stack, args)
        features = manager.send("features")
        required = {"verified-boot", "passed-connections", "subscribe-displays"}
        require(required <= set((features or "").split()),
                "Expected a release engine with passed connections")
        image = checked_reply("image.info", manager.guest.call("image.info"))["image"]
        require(image["type"] == "user" and image["release"] == "17", "Expected an Android 17 release")
        require("window-port" in image["features"], "Guest lacks window-port")
        before = manager.screens()
        require(0 in before and port not in before, f"Expected Android System and a free port {port}")
        with ExitStack() as panel:
            display = manager.panel(panel, port)
            current = manager.screens()
            screen = current.get(port)
            require(screen and screen["id"] == display > 0
                    and (screen["width"], screen["height"]) == (720, 1280),
                    f"Unexpected panel {screen}")
            require(current == {**before, port: screen}, "Other displays changed during attachment")
            for leave_early in (False, True):
                check_lease(args, screen, leave_early)
                require(manager.send("features") == features, "Manager changed after lease end")
                require(manager.screens() == current, "Displays changed after lease end")
                emit(event="lease-ended", port=port, display=display, left_before_reply=leave_early)
        require(manager.screens() == before, "Display list did not return to its initial state")
    emit(event="complete", port=port)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, Unavailable, Rejected) as error:
        raise SystemExit(str(error)) from error
