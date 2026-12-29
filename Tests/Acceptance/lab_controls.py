"""Check a Mac joystick and a simultaneous skill tap in the Android test game."""

from contextlib import ExitStack
import os
import select
import subprocess
import time
import uuid

from lab_cases import PACKAGE
from launch import adb
from protocol import require

GAME = PACKAGE + ".game"
ACTIVITY = f"{GAME}/{PACKAGE}.ControlsActivity"
STEPS = ("down", "move", "press", "release", "lift", "down", "move", "press", "focus-lost", "instant", "lift")
DOWN, UP, MOVE, POINTER_DOWN, POINTER_UP = 0, 1, 2, 5, 6
START = (158.4, 1100)
FORWARD = (158.4, 1013.6)
SKILL = (525.6, 1100)


def preview():
    print("Check private developer sockets, Android build, adb and disposable user 0.")
    print(f"Create a 720 × 1280 panel and start {ACTIVITY} there with a fresh session.")
    print("GameControlsProbe holds W, moves the joystick, presses and releases K, then releases W.")
    print("Repeat the gesture and signal focus loss while both keys are down.")
    print("Set travel time to zero and check that W still touches the centre before moving forward.")
    print("Check the game's pointer IDs and coordinates after every step, before disconnecting.")
    print("Stop the test game and remove the same panel.")


def near(actual, expected):
    # The engine quantizes each axis and Android maps it back to display pixels.
    return all(abs(a - b) <= 2 for a, b in zip(actual, expected))


def host_contacts(line, step, stick):
    """Check what the Mac sent even when Android delivers two releases separately."""
    fields = line.split()
    expected = {"down": (START,), "move": (FORWARD,), "press": (FORWARD, SKILL),
                "release": (FORWARD,), "lift": (), "focus-lost": ()}[step]
    require(len(fields) == 1 + 3 * len(expected) and fields[0] == "contacts",
            f"Unexpected contact count at {step}")
    if not expected:
        return None
    ids = list(map(int, fields[1::3]))
    require(ids == sorted(set(ids)) and all(2 <= i <= 11 for i in ids), "Invalid game contact IDs")
    points = {i: (float(x) * 720, float(y) * 1280) for i, x, y in zip(ids, fields[2::3], fields[3::3])}
    if step == "down":
        stick = ids[0]
    require(stick in points and near(points[stick], expected[0]), f"Joystick changed at {step}")
    if step == "press":
        skill = next(i for i in ids if i != stick)
        require(near(points[skill], SKILL), "Wrong skill position")
    return stick


def observed(rows, display, expected=None):
    """Replay this session's events. Android assigns its own pointer IDs."""
    if not rows:
        return -1
    require(rows[0] == f"ready {display} 720 1280", "Unexpected game display or size")
    # Each two-finger gesture has five milestones. The last joystick press has three.
    stage = last = 0
    for seq, row in enumerate(rows[1:], 1):
        fields = row.split()
        require(len(fields) >= 7 and fields[0] == "touch", "Unexpected activity restart or event")
        number, screen, stamp, action, index, count = map(int, fields[1:7])
        require(number == seq and screen == display and stamp >= last, "Missing or misplaced touch")
        last = stamp
        require(0 <= index < count and len(fields) == 7 + count * 3, "Malformed touch")
        require(index == 0 or action in (POINTER_DOWN, POINTER_UP), "Unexpected pointer index")
        ids = list(map(int, fields[7::3]))
        points = dict(zip(ids, zip(map(float, fields[8::3]), map(float, fields[9::3]))))
        require(len(points) == count and min(ids) >= 0, "Invalid pointer IDs")
        require(stage < 13, "Extra touch after release")
        phase = stage % 5
        if phase == 0:
            require(action == DOWN and count == 1 and near(points[ids[0]], START), "Expected joystick")
            stick = ids[0]
            stage += 1
            continue
        if phase == 4:
            require(count == 1 and ids[0] == remaining and near(points[remaining], position),
                    "The remaining finger moved or changed identity")
            require(action in (MOVE, UP), "Expected the last finger to lift")
            if action == UP:
                stage += 1
            continue
        require(stick in points, "Joystick lifted or replaced early")
        if action == MOVE and phase == 1:
            x, y = points[stick]
            if stage == expected:
                require(near(points[stick], START), "Joystick moved before the move command")
            require(count == 1 and abs(x - START[0]) <= 2 and FORWARD[1] - 2 <= y <= START[1] + 2,
                    "Joystick left its path")
            if near((x, y), FORWARD):
                stage += 1
            continue
        require(near(points[stick], FORWARD), "Joystick left its forward position")
        if stage == 12:
            require(count == 1 and action in (MOVE, UP), "Expected the joystick to lift")
            if action == UP:
                stage += 1
            continue
        if phase == 2 and action == POINTER_DOWN:
            skill = ids[index]
            require(count == 2 and skill != stick and near(points[skill], SKILL), "Expected skill")
            stage += 1
        elif phase == 3:
            require(count == 2 and skill in points and near(points[skill], SKILL), "Skill changed")
            if action == POINTER_UP:
                # Focus loss lifts both together. Android can report either one first.
                require(stage >= 5 or ids[index] == skill, "Joystick lifted before the skill")
                remaining = ids[1 - index]
                position = FORWARD if remaining == stick else SKILL
                stage += 1
            else:
                require(action == MOVE, "Expected a finger to lift")
        else:
            require(action == MOVE and count == 1, "Unexpected touch or cancellation")
    return stage


def receive(process, timeout):
    deadline = time.monotonic() + timeout
    line = bytearray()
    while True:
        left = deadline - time.monotonic()
        require(left > 0 and select.select([process.stdout], [], [], left)[0],
                "Incomplete reply from GameControlsProbe")
        byte = process.stdout.read(1)
        require(byte, "GameControlsProbe closed early")
        if byte == b"\n":
            return line.decode()
        line.extend(byte)


def run(lab, args, emit):
    probe = args.controls_probe.resolve(strict=True)
    require(probe.is_file() and os.access(probe, os.X_OK), "Expected an executable GameControlsProbe")
    require(adb(args, "shell", "am", "get-current-user") == "0", "Use the disposable guest's user 0")
    require(set(lab.screens()) == {0}, "Close all app windows first")
    require(not adb(args, "shell", f"pidof {GAME} || true"), "The test game is already running")
    session = uuid.uuid4().hex
    port = 1
    with ExitStack() as stack:
        display = lab.panel(stack, port)
        panel = lab.screens().get(port)
        require(panel and panel["id"] == display and panel["rotation"] == 0, "Unexpected test panel")
        stack.callback(adb, args, "shell", "am", "force-stop", "--user", "0", GAME)
        start = adb(args, "shell", "am", "start", "-W", "--user", "0", "--display", str(display),
                    "-n", ACTIVITY, "--es", "session", session)
        require("Status: ok" in start, "Install the matching EmulattePacingGame.apk for this case")

        def confirm(expected):
            deadline = time.monotonic() + args.timeout
            while True:
                log = adb(args, "logcat", "-b", "main", "-d", "-v", "raw", "-s", "EmulatteControls:I")
                rows = [line[len(session) + 1:] for line in log.splitlines() if line.startswith(session + " ")]
                stage = observed(rows, display, expected)
                require(stage <= expected, "Touch arrived before the Mac sent it")
                if stage == expected:
                    require(lab.screens().get(port) == panel, "Test panel changed")
                    return rows
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"Game reached step {stage}, expected {expected}")
                time.sleep(0.05)

        confirm(0)
        with subprocess.Popen([probe, args.runtime / "control.sock", str(port)],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as child:
            try:
                stick = None
                stage = 0
                for step in STEPS:
                    child.stdin.write((step + "\n").encode())
                    # An instant press sends two positions from a single key event.
                    frames = ("down", "move") if step == "instant" else (step,)
                    for frame in frames:
                        contacts = receive(child, args.timeout)
                        stick = host_contacts(contacts, frame, stick)
                    require(receive(child, args.timeout) == step, "Unexpected gesture from GameControlsProbe")
                    # Android reports two lifts for the single focus loss command.
                    stage += 2 if step == "focus-lost" else len(frames)
                    rows = confirm(stage)
                    emit(event="controls", step=step, host=contacts, android=rows[-1])
                child.stdin.write(b"done\n")
                require(receive(child, args.timeout) == "done" and child.wait(args.timeout) == 0,
                        "GameControlsProbe did not finish")
            finally:
                child.stdin.close()
                try:
                    child.wait(args.timeout)
                except subprocess.TimeoutExpired:
                    child.kill()
                    raise
        rows = confirm(stage)
    emit(event="complete", case="controls", display=display, touches=rows[1:])
