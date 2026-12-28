"""Measure touch releases in the game fixture without an accessibility session."""

from argparse import Namespace
from contextlib import ExitStack
import secrets
import time
import uuid

from lab_cases import PACKAGE, launch_command
from lab_controls import GAME
from lab_frames import PANEL, TapFrames
from launch import adb
from protocol import require


ACTIVITY = f"{GAME}/{PACKAGE}.PacingActivity"


def preview():
    print("Check the developer engine, adb, unlocked user 0 and idle test packages.")
    print("Start the game on port 1, first alone, then with 14 animated lab panels.")
    print("Subscribe to every app panel. Check the game's empty marker before tapping.")
    print("Send ten centre taps through the engine. Wait for the matching frame after each lift.")
    print("Report timings and check background frames between the first and last responses.")
    print("Stop the fixtures and remove their panels after each run.")


def check_panels(lab, panels):
    screens = lab.screens()
    require(set(screens) == {0, *panels}, "Unexpected app panels")
    require(len(set(panels.values())) == len(panels), "Duplicate app display")
    for port, display in panels.items():
        screen = screens[port]
        require(screen["id"] == display and screen["rotation"] == 0
                and (screen["width"], screen["height"]) == PANEL, "Test panel changed")


def measure(lab, probe):
    presses, lifts = [], []
    for n in range(1, 11):
        # A fixed minimum spacing spans the animated fixture's one-second quiet period.
        if presses:
            left = 200_000_000 - (time.monotonic_ns() - presses[-1])
            if left > 0:
                time.sleep(left / 1_000_000_000)
        presses.append(time.monotonic_ns())
        try:
            lab.send("touch 1 1:16384:16384")
            probe.arm(n)
        finally:
            lifts.append(time.monotonic_ns())
            lab.send("touch 1")
        probe.wait(n, lifts[-1])
    result = probe.finish(lifts)
    result["up_to_frame_ms"] = result.pop("prefix_ms")
    result["down_to_up_ms"] = [(up - down) / 1_000_000 for down, up in zip(presses, lifts)]
    result["press_gap_ms"] = [(b - a) / 1_000_000 for a, b in zip(presses, presses[1:])]
    return result


def trial(lab, args, windows):
    require(adb(args, "shell", "am", "get-current-user") == "0"
            and adb(args, "shell", "cmd", "activity", "get-started-user-state", "0") == "RUNNING_UNLOCKED",
            "Use an unlocked disposable guest with user 0")
    require(set(lab.screens()) == {0}, "Close all app windows first")
    for package in (GAME, PACKAGE):
        require(not adb(args, "shell", f"pidof {package} || true"), "Test fixture already running")
    with ExitStack() as stack:
        panels = {port: lab.panel(stack, port, report=False) for port in range(1, windows + 1)}
        check_panels(lab, panels)
        background = range(2, windows + 1)
        if background:
            stack.callback(adb, args, "shell", "am", "force-stop", "--user", "0", PACKAGE)
            for port in reversed(background):
                launch = launch_command(panels[port], "views", animated=True)
                require("Status: ok" in adb(args, *launch), "Could not start the animated lab fixture")
        stack.callback(adb, args, "shell", "am", "force-stop", "--user", "0", GAME)
        token = secrets.randbelow(0xffffff) + 1
        start = adb(args, "shell", "am", "start", "-W", "--user", "0", "--display", str(panels[1]),
                    "-n", ACTIVITY, "--es", "session", uuid.uuid4().hex, "--ei", "control", "0",
                    "--ei", "tapToken", str(token))
        require("Status: ok" in start, "Install the matching EmulattePacingGame.apk")
        target = Namespace(port=1, display=panels[1], runtime=args.runtime, timeout=args.timeout)
        with TapFrames(target, token, background) as probe:
            check_panels(lab, panels)
            row = measure(lab, probe)
            check_panels(lab, panels)
    require(set(lab.screens()) == {0}, "App panels remain after the tap check")
    return row


def run(lab, args, emit):
    for windows in (1, 15):
        emit(event="tap-frames", windows=windows, **trial(lab, args, windows))
    emit(event="complete", case="tap-frames")
