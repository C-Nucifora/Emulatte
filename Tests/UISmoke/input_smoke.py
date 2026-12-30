"""Post system events on the hosted Mac and check what reached the two sockets."""

from contextlib import ExitStack, contextmanager
import json
from pathlib import Path
import select
import subprocess
import sys
import time

import observations as obs

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from protocol import Guest


def install_profile(folder, package):
    folder.mkdir()
    file = folder / f"{package}.json"
    tap = dict(id="tap", label="Tap", type="tap", at=dict(x=0.25, y=0.75), bindings=[dict(key=0)])
    macro = dict(id="combo", label="Combo", type="macro", bindings=[dict(key=15)],
                 steps=[dict(type="tap", at=dict(x=0.5, y=0.5), duration=0.05)])
    # Keep Tap and Combo first for the placement walk. Each playback probe
    # has its own key and contact positions so they cannot pass for each other.
    trio = dict(id="trio", label="Trio", type="macro", bindings=[dict(key=18)],
                steps=[dict(type="tap", at=dict(x=0.75, y=0.5), duration=0.5)])
    loop = dict(id="loop", label="Loop", type="macro", bindings=[dict(key=19)],
                steps=[dict(type="tap", at=dict(x=0.25, y=0.5), duration=1.5)])
    pace = dict(id="pace", label="Pace", type="macro", bindings=[dict(key=20)],
                steps=[dict(type="tap", at=dict(x=0.25, y=0.25), duration=0.05),
                       dict(type="wait", duration=6),
                       dict(type="tap", at=dict(x=0.75, y=0.75), duration=0.05)])
    # Both taps stay down for the window switch without a playback timer.
    skill = dict(id="skill", label="Skill", type="tap", at=dict(x=0.75, y=0.125),
                 bindings=[dict(key=40)])
    controls = [tap, macro, trio, loop, pace, skill]
    file.write_text(json.dumps(dict(version=1, name="Smoke", controls=controls)))
    return file


def macro_settings(tool, wait, driver, pid, *, edit):
    """Select each seeded macro once. On reopening, only read its settings."""
    def fields():
        return json.loads(tool("macro-fields", pid))

    def select(name, count):
        with obs.pressed(tool, "click", pid, f"{name} step 1"):
            return obs.observe(wait, f"{name} repeat count", fields,
                               lambda row: row["name"] == name and row["count"] == str(count))

    for name, count, digit in [("Trio", 3, 20), ("Loop", 9, 25)]:
        row = select(name, 1 if edit else count)
        if not edit:
            continue
        if not row["focused"]:
            tool("focus-count", pid)
            row = obs.observe(wait, f"Editing {name} count", fields,
                              lambda item: item["name"] == name and item["focused"], before=row)
        if not row["selected"]:
            obs.delivered_tap(driver, pid, 0, "command")
            wait(f"Selected {name} count", lambda: fields()["selected"])
        obs.delivered_tap(driver, pid, digit)
        wait(f"Entered {count} for {name}", lambda: fields()["count"] == str(count))
        obs.delivered_tap(driver, pid, 48)  # Tab commits the number.

        def committed():
            item = fields()
            return item["name"] == name and not item["focused"] and item["count"] == str(count)

        wait(f"Committed {name} count", committed)

    def speed():
        return json.loads(tool("macro-speed-state", pid))

    select("Pace", 1)
    if edit:
        wait("Original speed", lambda: speed() == dict(enabled=True, value="1×"))
        tool("macro-speed", pid, "4×")
    wait("Pace at four times speed", lambda: speed() == dict(enabled=True, value="4×"))


def stopped_runs(sent, contact, lift):
    # A busy runner may deliver Stop after another run has started. It must
    # still interrupt playback and lift every finger, including the last.
    count = sent.count(contact)
    if not 2 <= count < 9 or sent != [contact, lift] * count:
        raise RuntimeError(f"Loop did not stop cleanly {sent}")
    return count


def check_pace(trace, first, second):
    # A late first receipt shortens the gap. A late second receipt lengthens it.
    # This checks for faster playback. Both 2× and 4× fit the window.
    taps = [event for event in trace if event.get("command") in (first, second)]
    if [event["command"] for event in taps] != [first, second]:
        raise RuntimeError(f"Wrong paced contacts {taps}")
    gap = (taps[1]["received_ns"] - taps[0]["received_ns"]) / 1e9
    if not 0.25 < gap < 4:
        raise RuntimeError(f"Six-second wait at 4× gave a gap of {gap}s")
    print("Pace tap gap at the simulated engine", gap)


def input_events(trace):
    return [event for event in trace
            if event.get("command", "").startswith(("key ", "touch ")) or "text" in event]


def window_command(event, port):
    # Raw key commands have no display number. Check which connection sent them.
    command = event.get("command")
    if command and command.startswith("key ") and event.get("window") != port:
        raise RuntimeError(f"Expected {command} from window {port}, got {event.get('window')}")
    return command


def window_inputs(trace, port, cursor):
    # Other windows and the manager wake Android before the input walk starts.
    # Only check senders after the cursor, including every unexpected key.
    return [window_command(event, port) if "command" in event else (event["port"], event["text"])
            for event in input_events(trace)[cursor:]]


def focus_released(sent, port, tap, skill):
    """Key releases can interleave with a joint lift or two individual lifts."""
    lift = f"touch {port}"
    keys = []
    touches = []
    for event in sent:
        command = window_command(event, port)
        if command in ("key 31 0", "key 32 0") and command not in keys:
            keys.append(command)
        elif command == lift and lift not in touches:
            touches.append(command)
        elif not touches and command in (tap, skill):
            touches.append(command)
        else:
            raise RuntimeError(f"Unexpected {command or 'text'} on focus loss")
    return len(keys) == 2 and lift in touches


def exercise_input(tool, wait, events, texts, running, guest, launch, window, width, height, profile, output):
    port = launch["port"]
    lift = f"touch {port}"
    driver = running["input"]

    def hid(*args):
        return tool("hid", *args)

    elapsed = {}

    @contextmanager
    def measure(name):
        start = time.monotonic()
        yield
        elapsed[name] = round(time.monotonic() - start, 3)

    with measure("keyboard navigation setting"):
        navigation = hid("keyboard-navigation")
        print("AppKit keyboard navigation", navigation)

    last_focus = {}

    def responder(target):
        item = obs.focus(tool, target)
        if target not in last_focus or last_focus[target] != item:
            print("Keyboard focus", target, item)
            last_focus[target] = item
        return item

    def display_focus(label):
        target = running[label].pid
        if hid("focused", target) != "yes":
            return None
        # With guest accessibility off, the input view can be represented
        # by its containing window. Never accept a field, toolbar or sheet.
        item = responder(target)
        if item and (item[0] == "AXGroup" or (item[0] == "AXWindow" and item[3] == label)):
            return item
        return None

    def focus(label):
        hid("focus", running[label].pid)
        wait(f"{label} has keyboard focus", lambda: display_focus(label))

    def post(*fields):
        line = (" ".join(map(str, fields)) + "\n").encode()
        driver.stdin.write(line)
        driver.stdin.flush()
        return line

    def acknowledged(action, *fields):
        line = post(action, *fields)
        if not select.select([driver.stdout], [], [], 30)[0]:
            raise TimeoutError(f"Posting {action} at {point}")
        reply = driver.stdout.read1()
        if reply != line:
            raise RuntimeError(f"Expected HID acknowledgement {line!r}, got {reply!r}")

    def pointer(action, point):
        acknowledged(action, *point)
        print(f"Posted HID {action} at {point}")

    def tap(code, *flags):
        post("press", code, *flags)
        post("release", code, *flags)

    def move(point):
        # A move can target the current point. The acknowledgement proves
        # posting, and each subsequent click or drag has its own receipt.
        pointer("move", point)
        x, y = point
        wait(f"HID pointer at {x} {y}", lambda: hid("pointer") == f"{x} {y}")

    # WindowServer includes the title bar. The old portrait picture now fits by
    # height, with equal margins. Work in screen points from its top left.
    scale = window["scale"]
    left, top = window["corner"]
    top += (window["frame"][1] - height) / scale
    picture_height = height / scale
    picture_width = picture_height * launch["width"] / launch["height"]
    if picture_width >= width / scale:
        raise RuntimeError(f"Expected side margins in {window}")
    left += (width / scale - picture_width) / 2

    def point(x, y):
        return round(left + x * picture_width), round(top + y * picture_height)

    def contact(at):
        x, y = at
        u = int((x - left) * 32767 / picture_width + 0.5)
        v = int((y - top) * 32767 / picture_height + 0.5)
        return f"{lift} 1:{u}:{v}"

    # Keep one cursor across the whole test. Extra contacts on either port,
    # duplicate releases and raw keys leaking from text or controls all count.
    def inputs(start):
        return window_inputs(events(), port, start)

    def take(description, count):
        nonlocal cursor

        def received():
            found = inputs(cursor)
            return found if len(found) >= count else None

        actual = wait(description, received)
        cursor += count
        return actual

    def expect(description, *expected):
        actual = take(description, len(expected))
        if actual != list(expected):
            raise RuntimeError(f"{description} expected {expected}, got {actual}")

    def click(at):
        move(at)
        pointer("down", at)
        try:
            expect("Click began", contact(at))
        finally:
            pointer("up", at)
        expect("Click ended", contact(at), lift)

    focus("Lime")
    focus("Plum")
    plum = running["Plum"].pid

    def buttons(*, presence=False):
        return json.loads(tool("buttons", plum, presence=presence))

    def require_state(description, read, expected):
        # The mode is already established. Retry an unavailable read, but
        # a readable command in the wrong state is a failure immediately.
        def check():
            actual = read()
            if actual and actual != expected:
                raise RuntimeError(f"{description} expected {expected}, got {actual}")
            return actual

        wait(description, check)

    def placing(with_tap=True):
        names = buttons()
        return "Combo step 1" in names and ("Tap" in names) == with_tap

    wait("Saved game controls are active",
         lambda: obs.command_state(tool, plum, "Game", "Enable Game Controls") == "enabled on")
    wait("Plum ready after the Game menu", lambda: display_focus("Plum"))
    cursor = len(input_events(events()))
    center = point(0.5, 0.5)
    move(center)
    pointer("scroll", center)
    obs.delivered_tap(driver, plum, 0)  # Bound A
    obs.delivered_tap(driver, plum, 1)  # Unbound S
    prompt = "Click inside this window to type"
    wait("Plum asks for a click", lambda: display_focus("Plum") and prompt in texts("Plum", presence=True))
    # If the wheel or either key sent input, it will appear before this click.
    click(point(0.27, 0.31))
    wait("Plum kept focus after the click",
         lambda: display_focus("Plum") and prompt not in texts("Plum"))
    tap_down = f"{lift} 2:8192:24575"
    tap(0)
    expect("A tapped the profile target", tap_down, lift)
    tap(1)
    post("press", 56)  # Left Shift
    try:
        tap(2)
        expect("S then Shift D", "key 31 1", "key 31 0", "key 42 1", "key 32 1", "key 32 0")
    finally:
        post("release", 56)
    tap(3)
    expect("Shift released before F", "key 42 0", "key 33 1", "key 33 0")

    def shortcut(mac, android, modifier=29):
        tap(mac, "command")
        expect(f"Android shortcut {mac}", f"key {modifier} 1", f"key {android} 1",
               f"key {android} 0", f"key {modifier} 0")

    shortcut(1, 31)  # Command-S
    shortcut(51, 14, 56)  # Command-Delete becomes Alt-Backspace
    shortcut(34, 23)  # Command-I
    shortcut(3, 33)  # Command-F
    shortcut(6, 44)  # Command-Z
    post("press", 56)
    try:
        expect("Shift before Redo", "key 42 1")
        shortcut(6, 44)  # Shift-Command-Z
    finally:
        post("release", 56)
    expect("Shift after Redo", "key 42 0")
    # Start with keyboard focus in Android. Keep the same input cursor through
    # placement so any stray key, scroll, touch or text fails the next click.
    tool("command", plum, "Game", "Place Game Controls…")
    wait("Editing on Plum", placing)
    for menu, title in (("Android", "Back"), ("Edit", "Copy Mac Text to Android Clipboard"),
                        ("Edit", "Copy Android Text to Mac Clipboard")):
        require_state(f"{title} disabled during placement",
                      lambda: obs.command_state(tool, plum, menu, title), "disabled off")
    move(center)
    pointer("scroll", center)
    pointer("down", center)
    pointer("up", center)
    obs.delivered_tap(driver, plum, 0)  # Bound A
    obs.delivered_tap(driver, plum, 1)  # Unbound S
    obs.delivered_tap(driver, plum, 48)  # Tab selects the next handle.
    obs.delivered_tap(driver, plum, 124)  # Right arrow
    wait("Placement changed the draft",
         lambda: obs.command_state(tool, plum, "Edit", "Undo") == "enabled off")
    obs.delivered_tap(driver, plum, 6, "command")
    wait("Placement undo restored the draft",
         lambda: obs.command_state(tool, plum, "Edit", "Redo") == "enabled off")

    def tap_selection():
        return tool("button-selection", plum, "Tap")

    before = wait("Tap selection before the click", tap_selection)
    if before == "selected":
        # Undo restores the position but can leave Tap selected. Tab moves
        # to the next handle in the profile, the first step of Combo.
        obs.delivered_tap(driver, plum, 48)
        wait("Tab moved selection to Combo", lambda: tool("button-selection", plum, "Combo step 1") == "selected"
             and tap_selection() in ("unselected", "unsupported"))
    with obs.pressed(tool, "click", plum, "Tap") as uncertain:
        if uncertain and before == "unsupported":
            raise RuntimeError("Cannot confirm Tap selection without AXSelected")
        if before != "unsupported":
            wait("Tap selected before Command-Delete", lambda: tap_selection() == "selected")
    obs.delivered_tap(driver, plum, 51, "command")
    wait("Command-Delete removed Tap", lambda: placing(with_tap=False))
    obs.delivered_tap(driver, plum, 6, "command")
    wait("Undo restored Tap", placing)
    obs.delivered_tap(driver, plum, 53)  # Escape
    wait("Placement closed", lambda: display_focus("Plum") and "Combo step 1" not in buttons())
    obs.delivered_tap(driver, plum, 0)
    wait("Placement did not grant typing focus", lambda: prompt in texts("Plum"))

    # Compare the handle's AX centre with the letterboxed picture after resize.
    # Allow for rounding the pointer and truncating the AX centre to points.
    def near(actual, expected):
        return abs(actual[0] - expected[0]) <= 2 and abs(actual[1] - expected[1]) <= 2

    def tap_at(expected):
        location = hid("button-point", plum, "Tap")
        if location:
            return near(tuple(map(int, location.split())), expected)

    def saved_tap():
        controls = json.loads(profile.read_text())["controls"]
        return next(c["at"] for c in controls if c["id"] == "tap")

    tool("command", plum, "Game", "Enable Game Controls")
    wait("Mapping switched off",
         lambda: obs.command_state(tool, plum, "Game", "Enable Game Controls") == "enabled off")
    tool("command", plum, "Game", "Place Game Controls…")
    wait("Placing with mapping off", placing)
    original = saved_tap()
    origin = point(original["x"], original["y"])
    destination = point(0.38, 0.65)
    wait("Tap aligned with the resized picture", lambda: tap_at(origin))
    move(origin)
    pointer("down", origin)
    try:
        pointer("drag", destination)
    finally:
        pointer("up", destination)
    wait("Tap followed the drag", lambda: tap_at(destination))
    wait("Drag enabled Save", lambda: obs.command_state(tool, plum, "File", "Save") == "enabled off")
    obs.delivered_tap(driver, plum, 1, "command")
    wait("Command-S saved the drag", lambda: near(point(**saved_tap()), destination)
         and obs.command_state(tool, plum, "Edit", "Undo") == "enabled off")
    obs.delivered_tap(driver, plum, 6, "command")
    wait("Undo moved Tap back", lambda: tap_at(origin))
    obs.delivered_tap(driver, plum, 1, "command")
    wait("Command-S restored the original target", lambda: saved_tap() == original
         and obs.command_state(tool, plum, "Edit", "Redo") == "enabled off")
    with obs.pressed(tool, "click", plum, "Done editing game controls"):
        wait("Done closed placement", lambda: display_focus("Plum") and "Combo step 1" not in buttons())
    require_state("Placement saves kept mapping off",
                  lambda: obs.command_state(tool, plum, "Game", "Enable Game Controls"), "enabled off")
    tool("command", plum, "Game", "Enable Game Controls")
    wait("Mapping switched back on",
         lambda: obs.command_state(tool, plum, "Game", "Enable Game Controls") == "enabled on")
    click(point(0.27, 0.31))
    tap(0)
    expect("Mapping resumed after placement", tap_down, lift)
    skill_down = f"{lift} 3:24575:4096"
    with ExitStack() as cleanup:
        # S and D follow both mapped contacts on the same socket.
        for code in (0, 40, 1, 2):  # A, K, S, D
            cleanup.callback(acknowledged, "release-ack", code)
            post("press", code)
        expect("Plum holds two mapped touches and two raw keys", tap_down, f"{tap_down} 3:24575:4096",
               "key 31 1", "key 32 1")
        if not display_focus("Plum") or inputs(cursor):
            raise RuntimeError("Plum lost the held controls before the window switch")
        focus("Lime")

        def released():
            sent = input_events(events())[cursor:]
            return len(sent) if focus_released(sent, port, tap_down, skill_down) else None

        cursor += wait("Plum released both touches and both keys before physical key up", released)

    focus("Plum")
    wait("Prompt cleared on focus loss", lambda: prompt not in texts("Plum"))
    obs.delivered_tap(driver, plum, 0)
    wait("Plum needs another click", lambda: display_focus("Plum") and prompt in texts("Plum", presence=True))
    click(point(0.6, 0.36))

    # Record before the guest opens its text editor, while R can play a macro.
    pid = running["Plum"].pid

    # This editor covers Plum on the hosted desktop. See the stream go away
    # before each handoff so neither read can accept the preceding layout.
    def covered(offset):
        return obs.since(events, offset, lambda e: e.get("unsubscribed") == [port])

    def uncovered(offset):
        return obs.since(events, offset, lambda e: e.get("command") == f"subscribe {port}")

    opening = len(events())
    tool("command", pid, "Game", "Edit Game Controls…")
    wait("Macro on the canvas", lambda: "Combo step 1" in buttons(presence=True))
    wait("Place in Game available before recording",
         lambda: tool("button-state", pid, "Place in Game…") == "enabled")
    inspector = wait("Inspector before selecting Combo", buttons)
    with obs.pressed(tool, "click", pid, "Combo step 1") as uncertain:
        if uncertain and "Record macro" in inspector:
            raise RuntimeError("The macro inspector was already open")
        wait("Macro inspector", lambda: "Record macro" in buttons(presence=True))
    wait("Editor covered Plum", lambda: covered(opening))
    recording = len(events())
    with obs.pressed(tool, "click", pid, "Record macro"):
        wait("Recording in Plum", lambda: "Stop recording" in buttons(presence=True))
        wait("Plum subscribed for recording", lambda: uncovered(recording))
    # Recording replaces Waiting for Android only when the input size is back.
    location = wait("Recording ready for touches", lambda: hid("text-point", pid, "Recording"))
    # This SwiftUI button updates a moment after recording starts.
    wait("Recording disables Place in Game",
         lambda: tool("button-state", pid, "Place in Game…") == "disabled")
    require_state("Recording disables placement in the Game menu",
                  lambda: obs.command_state(tool, pid, "Game", "Place Game Controls…"), "disabled off")
    target = tuple(map(int, location.split()))
    # Move two backing pixels before releasing. Android sees the drift, but
    # the macro should store a single tap at the original press.
    drift = target[0] + round(2 / scale), target[1]
    start, middle, end = point(0.7, 0.3), point(0.5, 0.5), point(0.3, 0.7)
    move(target)
    pointer("down", target)
    try:
        expect("Click through the recording label", contact(target))
        pointer("drag", drift)
        expect("Small movement reached Android", contact(drift))
    finally:
        pointer("up", drift)
    expect("Click through the label ended", contact(drift), lift)
    move(start)
    pointer("down", start)
    try:
        expect("Recorded drag began", contact(start))
        pointer("drag", middle)
        expect("Recorded drag moved", contact(middle))
    finally:
        pointer("up", end)
    expect("Recorded drag ended", contact(end), lift)
    stopping = len(events())
    with obs.pressed(tool, "click", pid, "Stop recording"):
        wait("Swipe in the editor", lambda: "End of Combo step 3" in buttons(presence=True))
        wait("Editor covered Plum after recording", lambda: covered(stopping))

    expected_profile = json.loads(profile.read_text())
    macro_settings(tool, wait, driver, pid, edit=True)

    def saved_steps():
        controls = json.loads(profile.read_text())["controls"]
        steps = next(c["steps"] for c in controls if c["id"] == "combo")
        return steps if len(steps) == 3 else None

    if saved_steps():
        raise RuntimeError("Macro saved before Save")
    with obs.pressed(tool, "click", pid, "Save"):
        steps = wait("Saved macro", saved_steps)
    if [s["type"] for s in steps] != ["tap", "wait", "swipe"] or any(
            s["duration"] <= 0 for s in steps):
        raise RuntimeError(f"Unexpected recorded steps {steps}")
    for position, expected in [(steps[0]["at"], target), (steps[2]["from"], start),
                               (steps[2]["to"], end)]:
        if point(position["x"], position["y"]) != expected:
            raise RuntimeError(f"Recorded {position} instead of {expected}")
    # Changing speed must leave the six-second wait and all bindings intact.
    expected_profile["version"] = 3
    macros = {c["id"]: c for c in expected_profile["controls"] if c["type"] == "macro"}
    macros["combo"]["steps"] = steps
    macros["trio"]["repeatCount"] = 3
    macros["loop"]["repeatCount"] = 9
    macros["pace"]["speed"] = 4
    saved = json.loads(profile.read_text())
    if saved != expected_profile:
        raise RuntimeError(f"Expected {expected_profile}, saved {saved}")
    guest.call("test.hold", port=port, subscription=True)
    closing = len(events())
    obs.delivered_tap(driver, pid, 13, "command")
    wait("Closed the macro editor", lambda: json.loads(tool("state", pid))["titles"] == ["Plum"])
    wait("Plum subscribed after closing the editor", lambda: uncovered(closing))
    wait("Plum is key after closing the editor", lambda: hid("focused", pid) == "yes")
    message = "Waiting for Android…"
    retry = message + "\nClick again when the window is ready."
    wait_messages = {message, retry}
    # Click without waiting for the ordinary half-second warning.
    # The following playback check counts every touch, including any queued
    # click that might leak through when the layout arrives.
    ignored = point(0.7, 0.3)
    move(ignored)
    pointer("down", ignored)
    pointer("up", ignored)
    held = obs.observe(wait, "Plum explains the ignored click",
                       lambda: texts("Plum", presence=True), lambda labels: retry in labels)
    guest.call("test.release", port=port)
    obs.observe(wait, "Plum cleared the message after the editor closed",
                lambda: texts("Plum"), wait_messages.isdisjoint, before=held)
    # The subscription precedes layout delivery. The command needs a nonzero
    # input size, which the window restores on the first presented frame.
    wait("Plum ready for playback",
         lambda: obs.command_state(tool, pid, "Game", "Edit Game Controls…") == "enabled off")
    # Check that menu tracking has ended and the input view itself handles a
    # fresh key. It must ask for a click without sending anything to Android.
    prompt = "Click inside this window to type"
    wait("No click prompt before the key", lambda: prompt not in texts("Plum"))
    obs.delivered_tap(driver, pid, 0)
    wait("Plum asks for the playback click",
         lambda: hid("focused", pid) == "yes" and prompt in texts("Plum", presence=True))
    click(point(0.6, 0.36))  # Clear of the prompt in the middle of the picture.
    tap(15)

    def playback():
        sent = inputs(cursor)
        return sent if sent.count(lift) >= 2 else None

    # The pointer uses finger 1. The first game control finger is 2.
    def finger(at):
        return contact(at).replace(" 1:", " 2:")

    sent = wait("Played both recorded gestures", playback)
    if (sent[:3] != [finger(target), lift, finger(start)] or sent[-2:] != [finger(end), lift]
            or any(not event.startswith(f"{lift} 2:") for event in sent[3:-2])):
        raise RuntimeError(f"Wrong macro playback {sent}")
    cursor += len(sent)

    def exercise_macro_playback():
        # Read the settings in a new editor, after the original recording
        # has played. The saved file alone cannot prove the editor loaded it.
        opening = len(events())
        tool("command", pid, "Game", "Edit Game Controls…")
        wait("Reopened recorded macro", lambda: covered(opening)
             and "End of Combo step 3" in buttons(presence=True))
        macro_settings(tool, wait, driver, pid, edit=False)
        closing = len(events())
        obs.delivered_tap(driver, pid, 13, "command")
        wait("Closed the reopened editor", lambda: json.loads(tool("state", pid))["titles"] == ["Plum"]
             and uncovered(closing))
        if json.loads(profile.read_text()) != saved:
            raise RuntimeError("Reopening changed the saved controls")
        wait("Plum ready again", lambda: display_focus("Plum")
             and obs.command_state(tool, pid, "Game", "Edit Game Controls…") == "enabled off")
        click(point(0.6, 0.36))

        # The single input cursor catches extras even between assertions.
        trio = f"{lift} 2:24575:16384"
        obs.delivered_tap(driver, pid, 18)  # 1
        expect("Trio made exactly three taps", *([trio, lift] * 3))
        obs.delivered_tap(driver, pid, 1)  # S brackets the end on the same socket.
        expect("Trio finished before S", "key 31 1", "key 31 0")

        loop = f"{lift} 2:8192:16384"
        start = cursor
        obs.delivered_tap(driver, pid, 19)  # 2
        wait("Loop shows remaining runs", lambda: any(
            t.endswith(" · Loop") for t in texts("Plum", presence=True)))
        wait("Loop began its second tap", lambda: inputs(start)[:3] == [loop, lift, loop])
        obs.delivered_tap(driver, pid, 50)  # Key above Tab turns mapping off.
        wait("Loop progress disappeared", lambda: not any(
            t.endswith(" · Loop") for t in texts("Plum")))
        wait("Stopping Loop lifted its finger", lambda: inputs(start)[-1:] == [lift])
        stopped = stopped_runs(inputs(start), loop, lift)
        expect("Loop stopped early", *([loop, lift] * stopped))
        obs.delivered_tap(driver, pid, 1)
        expect("Engine answered S after stopping Loop", "key 31 1", "key 31 0")
        if inputs(start).count(loop) != stopped:
            raise RuntimeError("Loop kept tapping after Stop")
        wait("Stop switched mapping off", lambda: obs.command_state(
            tool, pid, "Game", "Enable Game Controls") == "enabled off")

        # Reading the check mark opens Game. Let the Android view get the
        # keyboard back, then keep the menu closed through both taps.
        wait("Plum has focus after Stop", lambda: display_focus("Plum"))
        first, second = f"{lift} 2:8192:8192", f"{lift} 2:24575:24575"
        offset = len(events())
        obs.delivered_tap(driver, pid, 50)
        obs.delivered_tap(driver, pid, 20)  # 3
        expect("Pace made two distinct taps", first, lift, second, lift)
        check_pace(events()[offset:], first, second)
        wait("Mapping restored", lambda: obs.command_state(
            tool, pid, "Game", "Enable Game Controls") == "enabled on")

    exercise_macro_playback()

    def text_connection():
        session = guest.call("test.text-session", port=port)
        if session["display"] == launch["id"]:
            return session["connection"]

    connection = wait("Plum has a current text session", text_connection)

    def editor(password):
        state = "yes" if password else "no"
        previous = "no" if password else "yes"
        wait("Plum owns the keyboard before changing editors",
             lambda: display_focus("Plum") and hid("secure") == previous)
        start = len(events())
        guest.call("test.editor", port=port, display=launch["id"],
                   connection=connection, password=password)

        def changed():
            sent = obs.since(events, start, lambda e: e.get("editor") == launch["id"]
                             and e["connection"] == connection and e["password"] is password)
            return (sent and text_connection() == connection and display_focus("Plum")
                    and hid("secure") == state)

        wait(f"Secure event input {state} in Plum", changed)

    def commit(sequence, text):
        return port, dict(v=1, op="commit", seq=sequence, text=text)

    def settle(sequence, key=None):
        frame = dict(v=1, op="finish", seq=sequence, settle=True)
        if key is not None:
            frame["keys"] = [key]
        return port, frame

    def expect_settled(description, commits, commands, questions):
        # Keys wait for earlier text. The engine and guest use separate sockets,
        # so a key and the question that names it can arrive in either order.
        actual = take(description, len(commits) + len(commands) + len(questions))
        rest = actual[len(commits):]
        if (actual[:len(commits)] != commits or
                [event for event in rest if isinstance(event, str)] != commands or
                [event for event in rest if isinstance(event, tuple)] != questions):
            raise RuntimeError(f"{description} expected {commits} then {commands} and "
                               f"{questions}, got {actual}")

    editor(True)
    tap(0, "substitute")
    expect("Password used the layout", commit(1, "a"))
    editor(False)
    tap(0, "substitute")
    tap(123)  # Left arrow
    expect_settled("Mac text before Left", [commit(2, "q")], ["key 105 1", "key 105 0"],
                   [settle(3, 105), settle(4, -105)])
    tap(0)
    tap(1)
    tap(124)  # Right arrow
    expect_settled("Mac text before Right", [commit(5, "a"), commit(6, "s")],
                   ["key 106 1", "key 106 0"], [settle(7, 106), settle(8, -106)])

    start, middle, end = point(0.71, 0.25), point(0.42, 0.58), point(0.33, 0.79)
    move(start)
    pointer("down", start)
    try:
        expect("Drag began", contact(start))
        pointer("drag", middle)
        print(f"Waiting for {contact(middle)} before mouse up at {end}")
        expect("Drag moved before mouse up", contact(middle))
    finally:
        pointer("up", end)
    expect_settled("Drag ended", [], [contact(end), lift], [settle(9)])

    move(center)
    pointer("scroll", center)
    first, second, last = take("Scroll stroke", 3)
    if (first != contact(center) or last != lift or first == second
            or first.rpartition(":")[0] != second.rpartition(":")[0]):
        raise RuntimeError(f"Expected a vertical stroke on Plum, got {first}, {second}, {last}")

    # The editor stays open. Neither activation nor the left margin selects it.
    focus("Lime")
    focus("Plum")
    wait("No stale prompt on returning to Plum", lambda: prompt not in texts("Plum"))
    margin = round((window["corner"][0] + left) / 2), center[1]
    move(margin)
    pointer("down", margin)
    pointer("up", margin)
    tap(0, "substitute")
    wait("Plum still needs a picture click",
         lambda: display_focus("Plum") and prompt in texts("Plum", presence=True))

    # The first click must both activate Plum and reach Android.
    focus("Lime")
    move(center)
    pointer("down", center)
    try:
        expect("Activating click began", contact(center))
    finally:
        pointer("up", center)
    expect_settled("Activating click ended", [], [contact(center), lift], [settle(10)])
    wait("Activating click focused Plum", lambda: display_focus("Plum") and prompt not in texts("Plum"))
    tap(1)
    expect("Only S reached the editor", commit(11, "s"))

    # Removing the selected control leaves no inspector field to take Undo.
    # Exercise AppKit's real target lookup, then leave the saved profile intact.
    tool("command", pid, "Game", "Edit Game Controls…")

    # Wait steps have no handles. Check both ends of the recorded swipe.
    macro_handles = {"Combo step 1", "Combo step 3", "End of Combo step 3",
                     "Trio step 1", "Loop step 1", "Pace step 1", "Pace step 3"}

    def canvas():
        names = set(buttons())
        if {"Save", "Skill"} <= names and macro_handles <= names:
            return "Tap" in names
        return None

    def check_history(description, present):
        obs.observe(wait, description, canvas, lambda found: found == present, before=not present)
        command = "Redo" if present else "Undo"
        wait(f"{command} is available for the control",
             lambda: obs.command_state(tool, pid, "Edit", command) == "enabled off")

    obs.observe(wait, "Editor shows the saved control", canvas, bool)
    # Only live placement marks a selected handle. In the editor a selection
    # enables Delete and puts the control's label in the inspector.
    before = wait("Delete before selecting Tap", lambda: tool("button-state", pid, "Delete"))
    with obs.pressed(tool, "click", pid, "Tap") as uncertain:
        if uncertain and before != "disabled":
            raise RuntimeError("A control was already selected")
        wait("Label is enabled", lambda: hid("label-ready", pid) == "ready"
             and tool("button-state", pid, "Delete") == "enabled")
    hid("label-focus", pid)
    wait("Label has focus", lambda: hid("label-text", pid) == "Tap")
    hid("label-caret", pid)
    wait("Caret after Ta", lambda: hid("label-range", pid) == "2 0")
    obs.delivered_tap(driver, pid, 51, "command")
    wait("Command-Delete kept the suffix", lambda: hid("label-text", pid) == "p")
    obs.delivered_tap(driver, pid, 6, "command")
    wait("Field Undo restored Tap", lambda: hid("label-text", pid) == "Tap")
    with measure("delete selection and undo"):
        hid("label-selection", pid)
        wait("Selected the a in Tap", lambda: hid("label-range", pid) == "1 1")
        obs.delivered_tap(driver, pid, 51, "command")
        wait("Command-Delete kept both sides", lambda: hid("label-text", pid) == "Tp")
        obs.delivered_tap(driver, pid, 6, "command")
        wait("Field Undo restored the selection text", lambda: hid("label-text", pid) == "Tap")
    with obs.pressed(tool, "click", pid, "Delete"):
        check_history("Deleted the control", False)
    tool("command", pid, "Edit", "Undo")
    check_history("Edit > Undo restored the control", True)
    tool("command", pid, "Edit", "Redo")
    check_history("Edit > Redo removed the control", False)
    obs.delivered_tap(driver, pid, 6, "command")
    check_history("Command-Z restored the control", True)
    post("press", 56)
    try:
        obs.delivered_tap(driver, pid, 6, "command")
    finally:
        post("release", 56)
    check_history("Shift-Command-Z removed the control", False)
    obs.delivered_tap(driver, pid, 6, "command")
    check_history("Restored the saved profile", True)

    # Start from a known tab stop. Keyboard navigation changes which other
    # controls are in the loop. Observe each move before posting another Tab.
    wait("No selection before layout traversal", lambda: tool("button-state", pid, "Delete") == "disabled")
    with obs.pressed(tool, "click", pid, "Tap"):
        wait("Tap selected for layout traversal", lambda: hid("label-ready", pid) == "ready"
             and tool("button-state", pid, "Delete") == "enabled")
    hid("label-focus", pid)
    wait("Tab traversal starts in Tap", lambda: hid("label-text", pid) == "Tap")
    starter = "Starting Layout…"

    def editor_stop():
        item = responder(pid)
        if item and item[0] not in ("AXWindow", "AXApplication", "AXGroup"):
            return item

    def previous_stop(current):
        post("press", 56)
        try:
            obs.delivered_tap(driver, pid, 48)
        finally:
            acknowledged("release-ack", 56)
        return obs.observe(wait, "Shift-Tab moved editor focus", editor_stop, bool, before=current)

    def starting_layout_button(item):
        return item and item[0] == "AXButton" and starter in item

    current = wait("Control label has focus", editor_stop)
    visited = set()
    while not starting_layout_button(current):
        if tuple(current) in visited:
            raise RuntimeError(f"Tab skipped {starter}: {current}")
        visited.add(tuple(current))
        current = previous_stop(current)
    previous = previous_stop(current)
    obs.delivered_tap(driver, pid, 48)
    obs.observe(wait, "Tab reached the named Starting Layout button", editor_stop,
                starting_layout_button, before=previous)

    def chooser():
        return ({"Cancel", "Replace Controls"} <= set(buttons(presence=True))
                and tool("row-state", pid, "Movement and Mouse Look") == "selected")

    before_layout = profile.read_bytes()
    obs.delivered_tap(driver, pid, 49)  # Space
    wait("Space opened the layout chooser", chooser)
    obs.delivered_tap(driver, pid, 36)  # Return defaults to Cancel.
    wait("Cancel kept the draft", lambda: "Replace Controls" not in buttons() and canvas())
    wait("Cancel returned focus to Starting Layout", lambda: starting_layout_button(editor_stop()))
    obs.delivered_tap(driver, pid, 49)
    wait("Space reopened the layout chooser", chooser)
    obs.delivered_tap(driver, pid, 53)  # Escape
    wait("Escape kept the draft", lambda: "Replace Controls" not in buttons() and canvas())
    wait("Escape returned focus to Starting Layout", lambda: starting_layout_button(editor_stop()))
    with obs.pressed(tool, "click", pid, starter):
        wait("Reopened the layout chooser", chooser)
    obs.delivered_tap(driver, pid, 125)
    wait("Down selected the pad",
         lambda: tool("row-state", pid, "Direction Pad and Two Buttons") == "selected")

    def pad_on_canvas():
        names = set(buttons())
        return ({"Up", "Down", "Left", "Right", "Button 1", "Button 2"} <= names
                and names.isdisjoint({"Replace Controls", "Tap", "Skill"} | macro_handles))

    with obs.pressed(tool, "click", pid, "Replace Controls"):
        wait("The pad replaced the old controls", pad_on_canvas)
    wait("Replace Controls returned focus to Starting Layout",
         lambda: starting_layout_button(editor_stop()))
    if profile.read_bytes() != before_layout:
        raise RuntimeError("Choosing a layout changed the saved profile")
    wait("No pad marker is selected", lambda: tool("button-state", pid, "Delete") == "disabled")
    with obs.pressed(tool, "click", pid, "Button 1"):
        wait("Button 1 selected", lambda: hid("label-value", pid) == "Button 1"
             and tool("button-state", pid, "Delete") == "enabled")

    def pad_centers():
        first = hid("button-point", pid, "Button 1")
        second = hid("button-point", pid, "Button 2")
        if first and second:
            return tuple(map(int, first.split())), tuple(map(int, second.split()))

    unaligned = wait("Both pad button centers", pad_centers)
    (x, y), reference = unaligned
    if y == reference[1]:
        raise RuntimeError(f"Pad buttons already on the same row: {unaligned}")
    aligned = ((x, reference[1]), reference)
    with obs.pressed(tool, "command", pid, "Game", "Align Controls", "Match Row With", "Button 2"):
        obs.observe(wait, "Button 1 moved to Button 2’s row and Button 2 stayed put",
                    pad_centers, lambda centers: centers == aligned, before=unaligned)
    obs.delivered_tap(driver, pid, 6, "command")
    obs.observe(wait, "Undo restored both pad button centers",
                pad_centers, lambda centers: centers == unaligned, before=aligned)
    if profile.read_bytes() != before_layout:
        raise RuntimeError("Matching a row changed the saved profile")
    obs.delivered_tap(driver, pid, 6, "command")
    check_history("One undo restored both taps and all four macros", True)
    obs.delivered_tap(driver, pid, 13, "command")
    wait("Closed the editor", lambda: json.loads(tool("state", pid))["titles"] == ["Plum"])

    # Both launchers are already open. Return should bring the selected one
    # forward without starting another activity on its display.
    manager = running["manager"].pid
    apps = {"Apple", "Berry", "Lime", "Plum"}

    def library_focused():
        return hid("focused", manager) == "yes"

    def applications_page():
        return json.loads(tool("state", manager))["titles"] == ["Applications"]

    def library():
        return library_focused() and applications_page()

    def selected(label):
        return hid("selected-app", manager, label) == label

    def focused_item():
        return responder(manager)

    def tile(item):
        return item[2] in ("app", "selected-app")

    def focused_tile(label):
        item = focused_item()
        if item and tile(item) and label in item and selected(label):
            return item

    def visible_apps():
        return obs.app_names(tool, manager)

    tool("menu", manager, "Open Library")
    wait("Applications row", lambda: tool("row-state", manager, "Applications"))
    tool("select-row", manager, "Applications")

    def grouped_rows():
        points = json.loads(tool("app-grid", manager, *sorted(apps)))
        if points.keys() != apps:
            return
        left, top = points["Apple"]
        right, bottom = points["Plum"]
        if (left < right and top < bottom and points["Berry"] == [right, top]
                and points["Lime"] == [left, bottom]):
            return points

    try:
        points = wait("Games and Other each have two tiles", grouped_rows, requires=(
            ("Library window has keyboard focus", library_focused),
            ("Applications is the only library window", applications_page),
            ("Apple, Berry, Lime and Plum buttons are visible", lambda: visible_apps() == apps),
        ))
    finally:
        # Learn how SwiftUI exposes the group headers, even on a grid timeout.
        try:
            elements = tool("library-elements", manager)
            print("Applications accessibility elements", elements)
            (output / "library-elements.json").write_text(elements + "\n", encoding="utf-8")
        except (OSError, subprocess.SubprocessError, obs.Unavailable) as error:
            print("Cannot record Applications accessibility elements", error)
    lime = tuple(points["Lime"])
    wait("Lime at the start of Other",
         lambda: hid("button-point", manager, "Lime") == f"{lime[0]} {lime[1]}")
    move(lime)
    pointer("down", lime)
    pointer("up", lime)
    wait("Click selected Lime", lambda: focused_tile("Lime"))

    def library_key(code, *flags):
        obs.delivered_tap(driver, manager, code, *flags)

    with measure("category arrows"):
        library_key(126)
        wait("Up crossed into Games", lambda: focused_tile("Apple"))
        library_key(125)
        wait("Down crossed into Other", lambda: focused_tile("Lime"))
    library_key(124)
    plum_tile = wait("Right arrow selected Plum", lambda: focused_tile("Plum"))
    with measure("tab traversal"):
        # One Tab per confirmed change. A stale AX read cannot post another.
        def tab_stop():
            item = focused_item()
            if not item or item[0] in ("AXWindow", "AXApplication"):
                return None
            if tile(item):
                return item if item[2] == "selected-app" else None
            if any(item[1:]) and selected("Plum"):
                return item

        library_key(48)
        current = obs.observe(wait, "Tab left the grid", tab_stop, lambda item: not tile(item),
                              before=plum_tile)
        visited = set()
        deadline = time.monotonic() + 30

        def next_stop():
            if time.monotonic() >= deadline:
                raise TimeoutError("Tab did not return to the grid")
            return tab_stop()

        while not tile(current):
            if tuple(current) in visited:
                raise RuntimeError(f"Tab cycled outside the grid: {current}")
            visited.add(tuple(current))
            library_key(48)
            current = obs.observe(wait, "Tab moved focus", next_stop, bool, before=current)
        if "Apple" not in current:
            raise RuntimeError(f"Tab missed the first tile: {current}")
        wait("Tab entered the grid at Apple", lambda: focused_tile("Apple"))
        library_key(124)
        wait("Right confirmed keyboard focus on Berry", lambda: focused_tile("Berry"))
        library_key(125)
        wait("Down reached the last app in Other", lambda: focused_tile("Plum"))
    tap(36)  # Return on the last tile of the row.
    wait("Return opened Plum from the grid", lambda: display_focus("Plum"))
    # Leaving the pointer over Lime can show a help tag when the library
    # reopens. AppKit includes that window in the later window count.
    move(center)
    tool("menu", manager, "Open Library")
    wait("Library still selects Plum", lambda: library() and selected("Plum"))
    with measure("search"):
        def search_focused():
            item = focused_item()
            if item and "AXSearchField" in item and library() and selected("Plum"):
                return item

        library_key(3, "command")
        wait("Command-F focused Search apps", search_focused)
        for code in (123, 126, 124, 125):
            library_key(code)
            wait(f"Arrow {code} stayed in Search apps", search_focused)
        library_key(37)  # l
        library_key(32)  # u
        wait("Typing lu left only Plum", lambda: visible_apps() == {"Plum"})
        library_key(36)
        # A pending launch disables Open even before Plum takes focus.
        wait("Return left the library ready to open Plum",
             lambda: library() and selected("Plum") and visible_apps() == {"Plum"} and
             obs.command_state(tool, manager, "File", "Open") == "enabled off")
        # If Return left the field focused, move away so the next Find has
        # to bring focus back. Only Plum is in the grid.
        current = wait("Focus after Return", focused_item)
        if "AXSearchField" in current:
            library_key(48)
            obs.observe(wait, "Left Search apps", focused_item,
                        lambda item: "AXSearchField" not in item, before=current)
        library_key(3, "command")
        wait("Find returned to Search apps", search_focused)
        library_key(0, "command")
        library_key(51)
        wait("Clearing search restored the grid", lambda: visible_apps() == apps and selected("Plum"))

    with measure("File > Open"):
        tool("command", manager, "File", "Open")
        wait("File > Open activated Plum", lambda: display_focus("Plum"))
        hid("focus", manager)
        wait("Plum remains selected in the library", lambda: library() and selected("Plum"))

    def check_cancel(action):
        tool("command", manager, "File", action + "…")

        def confirmation_focus():
            sheets = json.loads(tool("sheets", manager, presence=True))
            if not any({"Cancel", action} <= set(buttons) for buttons in sheets):
                return None
            item = focused_item()
            if not item:
                return None
            if action in item:
                raise RuntimeError(f"Destructive button has focus: {item}")
            if (item[0] == "AXButton" and "Cancel" in item
                    or navigation == "off" and item[0] == "AXSheet"):
                return item

        item = wait(f"{action} confirmation focus", confirmation_focus)
        library_key(49)  # Space presses the focused button.
        if item[0] == "AXSheet":
            library_key(53)  # A sheet without keyboard focus still needs Escape.

        def dismissed():
            return (library() and json.loads(tool("sheets", manager)) == []
                    and {"Cancel", action}.isdisjoint(json.loads(tool("buttons", manager))))

        wait(f"Dismissed {action} without opening Android System", dismissed)

    with measure("Cancel data removal"):
        tool("command", manager, "Emulatte", "Remove All Emulatte Data…")

        def removal_sheet(*, presence=False):
            return {"Stop Android", "Cancel"} <= set(json.loads(tool("buttons", manager, presence=presence)))

        wait("Data removal asks to stop Android", lambda: removal_sheet(presence=True))
        library_key(53)
        wait("Escape dismissed data removal and left Android running",
             lambda: not removal_sheet() and selected("Plum") and hid("focused", manager) == "yes")

    check_cancel("Uninstall")
    with measure("force stop"):
        check_cancel("Force Stop")
    close_start = time.strftime("%Y-%m-%d %H:%M:%S")
    tool("close", manager, "Applications")
    wait("Closed Applications", lambda: json.loads(tool("state", manager))["titles"] == [])
    # A focused window can still be showing the old picture. Absence of
    # the delayed message does not mean its coordinates are ready.
    hid("focus", pid)
    last = {}

    def ready_after_close():
        last["subscribed"] = next(
            ("subscribed" in e for e in reversed(events())
             if [port] in (e.get("subscribed"), e.get("unsubscribed"))), None)
        last["key"] = bool(display_focus("Plum"))
        last["waiting"] = not wait_messages.isdisjoint(texts("Plum"))
        if not last["key"]:
            last["input size from menu"] = "unavailable"
            return None
        # On this running, unpaused display the command requires a nonzero
        # input size. The simulator still holds the original portrait mode.
        enabled = obs.command_state(tool, pid, "Game", "Edit Game Controls…") == "enabled off"
        last["input size from menu"] = "nonzero" if enabled else "zero or unavailable"
        last["key"] = bool(display_focus("Plum"))
        return last if last["subscribed"] and last["key"] and not last["waiting"] and enabled else None

    try:
        wait("Plum accepts input after closing Applications", ready_after_close)
        print("Additional keyboard checks in seconds", elapsed, "total", round(sum(elapsed.values()), 3))

        # The resize was held while the pointer tests used the old coordinates.
        # Give Plum typing focus once, then keep Shift down across the new layout.
        before = obs.observe(wait, "Plum ready before the new layout", lambda: texts("Plum"),
                             wait_messages.isdisjoint)
        cursor = len(input_events(events()))
        move(center)
        pointer("down", center)
        pointer("up", center)
        wait("Plum got the focus click", lambda: contact(center) in inputs(cursor))
    finally:
        print("Last Plum state after closing Applications", last)
        # Read before teardown, even on timeout. Use the launcher's clock
        # for the gap itself, excluding AX polling and menu tracking.
        print("Plum input gaps during Applications close since", close_start, flush=True)
        subprocess.run([
            "/usr/bin/log", "show", "--start", close_start, "--style", "compact", "--predicate",
            f'processIdentifier == {pid} AND subsystem == "org.local.emulatte" AND category == "InputWait"'
        ], check=False)
    prior = wait("Plum text session before resize", text_connection)
    start = len(events())

    def keys():
        return [window_command(e, port) for e in events()[start:] if e.get("command", "").startswith("key ")]

    post("press", 56)
    try:
        wait("Shift is held before resizing", lambda: keys() == ["key 42 1"])
        guest.call("test.resize", sameDisplay=True)
        if text_connection() != prior:
            raise RuntimeError("Resize replaced the display or text connection")
        held = obs.observe(wait, "Plum explains why input is waiting", lambda: texts("Plum", presence=True),
                           lambda labels: message in labels, before=before)
        guest.call("test.present", port=port)
        obs.observe(wait, "Plum removed the message after presentation", lambda: texts("Plum"),
                    wait_messages.isdisjoint, before=held)
        if keys() != ["key 42 1"]:
            raise RuntimeError(f"Resize released Shift early: {keys()}")
    finally:
        acknowledged("release-ack", 56)
    wait("Shift released after presentation", lambda: keys() == ["key 42 1", "key 42 0"])
    # Android can accept S as either a text commit or a raw key.
    typed = len(events())
    obs.delivered_tap(driver, pid, 1)

    def received_s():
        commits = [e["text"]["text"] for e in events()[typed:] if e.get("port") == port
                   and e.get("text", {}).get("op") == "commit"]
        return (keys()[2:], commits) in [([], ["s"]), (["key 31 1", "key 31 0"], [])]

    wait("Typed S after resize without clicking again", received_s)

    # Now replace the Android target. The new display needs a fresh text
    # connection, and Reopen App must use its new logical ID.
    guest.call("test.replace", port=port)

    def replaced():
        state = guest.call("test.text-session", port=port)
        return (state["display"] != launch["id"] and state["connection"] not in (None, prior)
                and state)

    wait("Plum attached to the replacement display", replaced)
