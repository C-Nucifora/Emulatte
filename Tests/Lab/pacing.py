"""Compare physical panel changes and Android game interventions on a headless guest."""

import argparse
from contextlib import ExitStack
import math
import os
from pathlib import Path
import selectors
import socket
import subprocess
import sys
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from device_suite import displays
from footprint_metrics import counters
from frames import Unavailable
from lab import Lab, emit
from lab_cases import PACKAGE
from launch import adb
from protocol import Rejected, command, connect, receive, require

GAME = PACKAGE + ".game"
STEPS = (120, 30, 60, 120)
INTERVALS = 4
TOLERANCE = 0.10
LOG = ("logcat", "-b", "main", "-v", "raw", "-T", "1", "-s", "EmulattePacing:I")


def near(value, expected):
    return abs(value - expected) <= expected * TOLERANCE


def verdict(rows):
    start, low, middle, end = rows
    keys = ("callbacks_s", "posts_s", "engine_fps")
    stable = all(near(end[k], start[k]) for k in keys)
    results = {}
    for row in (low, middle):
        target = row["target"]
        # A 60 fps game can demonstrate a 30 cap but can't establish a 60 cap.
        higher = all(min(start[k], end[k]) * (1 - TOLERANCE) > target * (1 + TOLERANCE)
                     for k in keys)
        unchanged = [near(row[k], start[k]) for k in keys]
        # Only panel steps request a new physical mode at 30 and 60.
        if row["override"] is None and round(row["panel_hz"]) != target:
            result = "panel didn't change"
        elif not stable:
            result = "baseline did not recover"
        elif row["override"] == "refused":
            result = "no effect" if all(unchanged) else "mixed measurements"
        elif not higher:
            result = "insufficient headroom"
        elif all(near(row[k], target) for k in keys):
            result = "caps rendering"
        elif all(unchanged[:2]) and near(row["engine_fps"], target):
            result = "drops frames after rendering"
        elif all(unchanged):
            result = "no effect"
        else:
            result = "mixed measurements"
        results[target] = result
    supported = set(results.values()) - {"insufficient headroom"}
    label = next(iter(supported)) if len(supported) == 1 else None
    if label in ("baseline did not recover", "mixed measurements"):
        label = None
    return dict(verdict=label, by_fps=results, tolerance=TOLERANCE)


def reports(selector, session, timeout):
    pending = b""
    deadline = time.monotonic() + timeout
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError("Waiting for EmulattePacing on the app display")
        for key, _ in selector.select(left):
            chunk = os.read(key.fd, 65536)
            require(chunk, f"{key.data} closed during the measurement")
            if key.data == "subscription":
                # Frame notifications may coalesce. Read engine counters at tick boundaries.
                continue
            pending += chunk
            while b"\n" in pending:
                line, pending = pending.split(b"\n", 1)
                if line.startswith(session.encode() + b" "):
                    yield line.decode().split()[1:]
                    deadline = time.monotonic() + timeout


def sample(lab, args, screen, package, session, subscription):
    prefix = f"display{screen['port']}."
    ticks = []
    with ExitStack() as stack:
        reader = stack.enter_context(subprocess.Popen(["adb", "-s", args.adb, *LOG],
                                                     stdout=subprocess.PIPE))
        stack.callback(reader.terminate)
        selector = stack.enter_context(selectors.DefaultSelector())
        selector.register(reader.stdout, selectors.EVENT_READ, "logcat")
        selector.register(subscription, selectors.EVENT_READ, "subscription")
        stream = reports(selector, session, args.timeout)
        next(stream)  # -T 1 can replay the last line.
        next(stream)  # The next live tick can still span the mode change.
        for _ in range(INTERVALS + 1):
            seq, ns, calls, posts, display, game, panel, app, control = next(stream)
            require(int(display) == screen["id"] and game == str(package == GAME).lower(),
                    "Pacing activity is on the wrong display or has the wrong category")
            require(float(panel) > 0 and round(float(control)) == 120,
                    f"Expected two active panels, got {panel} and {control} Hz")
            stats = counters(lab.send("stats"))
            require(prefix + "published" in stats and prefix + "read" in stats,
                    f"Missing engine counters for {prefix}")
            ticks.append(dict(seq=int(seq), ns=int(ns), callbacks=int(calls), posts=int(posts),
                              panel_hz=float(panel), app_hz=float(app), control_hz=float(control),
                              published=stats[prefix + "published"], read=stats[prefix + "read"],
                              host_ns=time.monotonic_ns()))
    return summarize(ticks)


def summarize(ticks):
    first, last = ticks[0], ticks[-1]
    for a, b in zip(ticks, ticks[1:]):
        require(b["seq"] == a["seq"] + 1 and b["ns"] > a["ns"], "Missing or stale activity tick")
        require(a["panel_hz"] == b["panel_hz"], "Panel changed during the sample")
        require(all(b[k] >= a[k] for k in ("callbacks", "posts", "published", "read")),
                "A frame counter restarted")
    seconds = (last["ns"] - first["ns"]) / 1e9
    host = (last["host_ns"] - first["host_ns"]) / 1e9
    require(near(host, seconds), "Delayed logcat delivery, guest and host intervals disagree")
    frames = last["published"] - first["published"]
    require(frames > 0 and last["posts"] > first["posts"], "No drawing or engine output")
    return dict(panel_hz=last["panel_hz"], app_hz=last["app_hz"], control_hz=last["control_hz"],
                seconds=round(seconds, 3), host_seconds=round(host, 3),
                callbacks_s=round((last["callbacks"] - first["callbacks"]) / seconds, 2),
                posts_s=round((last["posts"] - first["posts"]) / seconds, 2),
                engine_frames=frames, engine_fps=round(frames / host, 2),
                gpu_readbacks=last["read"] - first["read"],
                # Keep raw per-second deltas to expose stalls hidden by a step mean.
                intervals=[[round((b["ns"] - a["ns"]) / 1e6), b["callbacks"] - a["callbacks"],
                            b["posts"] - a["posts"], b["published"] - a["published"]]
                           for a, b in zip(ticks, ticks[1:])])


def shell(args, *words):
    if args.dry_run:
        print("adb -s", args.adb, "shell", *words)
        return ""
    return adb(args, "shell", *words)


def override(args, package, fps):
    try:
        reply = shell(args, "cmd", "game", "set", "--fps", str(fps), package)
    except ValueError as error:
        if package == PACKAGE and str(error).startswith(f"Package {PACKAGE} is not of game type,"):
            return "refused"
        raise
    if not args.dry_run:
        require(f"fps-override: {fps}`" in reply, f"Unexpected game reply: {reply}")
    return "accepted"


def reset(args, package):
    shell(args, "cmd", "game", "reset", package)
    shell(args, "cmd", "game", "mode", "standard", package)


def route(lab, args, screen, package, session, subscription, method):
    rows = []
    port = screen["port"]
    changed = False
    try:
        for target in STEPS:
            intervention = None
            if method == "panel":
                line = f"display {port} 320 480 {target}"
                if args.dry_run:
                    print(line)
                else:
                    require(lab.screens().get(port, {}).get("id") == screen["id"],
                            "Target display changed")
                    lab.send(line)
            elif target != 120:
                # A lost game reply can still mean Android applied the override.
                changed = changed or package == GAME
                intervention = override(args, package, target)
                changed = changed or intervention == "accepted"
            elif changed:
                if args.dry_run and package == PACKAGE:
                    print("# Only if Android accepted the override")
                reset(args, package)
                changed = False
            if args.dry_run:
                print("adb -s", args.adb, *LOG)
                print(f"# {method} {target}: discard two reports, read stats at {INTERVALS + 1} ticks "
                      f"for {INTERVALS} full intervals, stop logcat")
                continue
            row = dict(target=target, override=intervention,
                       **sample(lab, args, screen, package, session, subscription))
            emit(event="step", route=method, package=package, port=port, **row)
            if method == "game" or target == 120:
                require(round(row["panel_hz"]) == 120, "Expected a 120 Hz panel")
            rows.append(row)
    finally:
        if changed:
            reset(args, package)
    if args.dry_run:
        print(f"# Compare callbacks, posts and engine fps to both 120 steps, ±{TOLERANCE:.0%}")
    else:
        emit(event="verdict", route=method, package=package, **verdict(rows))


def create_panel(stack, lab, args, port):
    line = f"display {port} 320 480 120"
    if args.dry_run:
        print(line)
        stack.callback(print, f"display {port} off  # pending or Android ID still matches")
        return dict(port=port, id=f"<id-{port}>")

    screen = None

    def remove():
        if screen is None:
            # The engine can own the port before Android reports an ID. The
            # interrupted control stream may still have an unread reply.
            with ExitStack() as pending:
                sock = connect(pending, args.runtime / "control.sock", args.timeout)
                stream = pending.enter_context(sock.makefile("rb"))
                command(sock, stream, f"display {port} off")
        else:
            lab.change(argparse.Namespace(command="remove", port=port, display=screen["id"],
                                          timeout=args.timeout))

    with lab.guest.request("displays.watch") as (sock, stream):
        require(port not in displays(receive(stream)), "That port is already in use")
        emit(event="creating", port=port)
        stack.callback(remove)
        lab.send(line)
        deadline = time.monotonic() + args.timeout
        while screen is None:
            left = deadline - time.monotonic()
            try:
                if left <= 0:
                    raise TimeoutError
                sock.settimeout(left)
                screen = displays(receive(stream)).get(port)
            except (TimeoutError, socket.timeout) as error:
                raise TimeoutError(f"Waiting for Android on port {port}") from error
        require(lab.screens().get(port) == screen, "Stale display event")
        emit(port=port, display=screen)
        return screen


def run(args):
    with ExitStack() as stack:
        if args.dry_run:
            print("# Check private developer sockets, features, image.info and adb fingerprint")
            for prop in ("ro.debuggable", "ro.build.type", "ro.build.fingerprint"):
                shell(args, "getprop", prop)
            print("# Choose two unused app ports 1–15 (shown as 1 and 2)")
            lab, ports = None, [1, 2]
        else:
            lab = Lab(stack, args)
        user = shell(args, "am", "get-current-user")
        require(args.dry_run or user == "0", "Use the disposable guest's user 0")

        # Register each action separately so failure of one cannot skip the rest.
        stack.callback(shell, args, "pm", "uninstall", PACKAGE)
        stack.callback(shell, args, "pm", "uninstall", GAME)
        stack.callback(shell, args, "cmd", "game", "reset", GAME)
        if not args.dry_run:
            screens = lab.screens()
            ports = [p for p in range(1, 16) if p not in screens]
            require(0 in screens and len(ports) >= 2, "Need primary display and two free app ports")
        screen = create_panel(stack, lab, args, ports[0])
        control = create_panel(stack, lab, args, ports[1])
        line = f"subscribe {screen['port']}"
        if args.dry_run:
            print(line)
            subscription = None
            stack.callback(print, "# Close subscription")
        else:
            subscription = connect(stack, args.runtime / "control.sock", args.timeout)
            stream = stack.enter_context(subscription.makefile("rb", buffering=0))
            command(subscription, stream, line)
        for package in (GAME, PACKAGE):
            session = "<session>" if args.dry_run else uuid.uuid4().hex
            if package == GAME:
                reset(args, package)
            try:
                component = f"{package}/{PACKAGE}.PacingActivity"
                result = shell(args, "am", "start", "-W", "-S", "--user", "0",
                               "--display", str(screen["id"]), "-n", component, "--es", "session", session,
                               "--ei", "control", str(control["id"]))
                require(args.dry_run or "Status: ok" in result, f"Could not launch {package}: {result}")
                for method in ("panel", "game"):
                    route(lab, args, screen, package, session, subscription, method)
            finally:
                shell(args, "am", "force-stop", "--user", "0", package)
    if not args.dry_run:
        emit(event="complete", case="pacing")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--runtime", type=Path)
    parser.add_argument("--adb", metavar="SERIAL")
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not args.dry_run and not (args.runtime and args.adb):
        parser.error("Specify --runtime and --adb for a live session")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Use a positive finite timeout")
    args.adb = args.adb or "<serial>"
    run(args)


if __name__ == "__main__":
    try:
        main()
    except (EOFError, OSError, ValueError, Unavailable, Rejected, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
