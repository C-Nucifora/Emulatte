"""Post system events on the hosted Mac and check what reached the two sockets."""

import json
from pathlib import Path
import select
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from protocol import Guest


def install_profile(folder, package):
    folder.mkdir()
    file = folder / f"{package}.json"
    tap = dict(id="tap", label="Tap", type="tap", at=dict(x=0.25, y=0.75), bindings=[dict(key=0)])
    macro = dict(id="combo", label="Combo", type="macro", bindings=[dict(key=15)],
                 steps=[dict(type="tap", at=dict(x=0.5, y=0.5), duration=0.05)])
    file.write_text(json.dumps(dict(version=1, name="Smoke", controls=[tap, macro])))
    return file


def exercise_input(tool, wait, events, texts, running, guest, launch, window, width, height, profile):
    port = launch["port"]
    lift = f"touch {port}"
    driver = running["input"]

    def hid(*args):
        return tool("hid", *args)

    def focus(label):
        pid = running[label].pid
        hid("focus", pid)
        wait(f"{label} is key", lambda: hid("focused", pid) == "yes")

    def post(*fields):
        line = (" ".join(map(str, fields)) + "\n").encode()
        driver.stdin.write(line)
        driver.stdin.flush()
        return line

    def pointer(action, point):
        line = post(action, *point)
        if not select.select([driver.stdout], [], [], 30)[0]:
            raise TimeoutError(f"Posting {action} at {point}")
        # The driver writes one acknowledgement per pointer command in a single write.
        reply = driver.stdout.read1()
        if reply != line:
            raise RuntimeError(f"Expected pointer acknowledgement {line!r}, got {reply!r}")
        print(f"Posted HID {action} at {point}")

    def tap(code, *flags):
        post("press", code, *flags)
        post("release", code, *flags)

    def move(point):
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
    def inputs():
        result = []
        for event in events():
            if event.get("command", "").startswith(("key ", "touch ")):
                result.append(event["command"])
            if "text" in event:
                result.append((event["port"], event["text"]))
        return result

    def take(description, count):
        nonlocal cursor

        def received():
            found = inputs()[cursor:]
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
    cursor = len(inputs())
    center = point(0.5, 0.5)
    move(center)
    pointer("scroll", center)
    tap(0)  # Bound A
    tap(1)  # Unbound S
    wait("Plum asks for a click", lambda: "Click inside this window to type" in texts("Plum"))
    # If the wheel or either key sent input, it will appear before this click.
    click(point(0.27, 0.31))
    wait("Plum kept focus after the click",
         lambda: hid("focused", running["Plum"].pid) == "yes" and
         "Click inside this window to type" not in texts("Plum"))
    tap(0)
    expect("A tapped the profile target", f"{lift} 2:8192:24575", lift)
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
    post("press", 1)
    try:
        post("press", 2)
        expect("Two keys held", "key 31 1", "key 32 1")
        focus("Lime")
        released = take("Plum released both before physical key up", 2)
        if sorted(released) != ["key 31 0", "key 32 0"]:
            raise RuntimeError(f"Wrong releases on focus loss {released}")
    finally:
        post("release", 2)
        post("release", 1)

    focus("Plum")
    tap(0)
    wait("Plum needs another click", lambda: "Click inside this window to type" in texts("Plum"))
    click(point(0.6, 0.36))

    # Record before the guest opens its text editor, while R can play a macro.
    pid = running["Plum"].pid

    def buttons():
        return json.loads(tool("buttons", pid))

    tool("command", pid, "Game", "Edit Game Controls…")
    wait("Macro on the canvas", lambda: "Combo step 1" in buttons())
    tool("click", pid, "Combo step 1")
    wait("Macro inspector", lambda: "Record macro" in buttons())
    tool("click", pid, "Record macro")
    wait("Recording in Plum", lambda: "Stop recording" in buttons())
    # Stop is available before the newly uncovered picture accepts touches.
    location = wait("Recording ready for touches", lambda: hid("text-point", pid, "Recording"))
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
    tool("click", pid, "Stop recording")
    wait("Swipe in the editor", lambda: "End of Combo step 3" in buttons())
    tool("click", pid, "Save")

    def saved_steps():
        controls = json.loads(profile.read_text())["controls"]
        steps = next(c["steps"] for c in controls if c["id"] == "combo")
        return steps if len(steps) == 3 else None

    steps = wait("Saved macro", saved_steps)
    if [s["type"] for s in steps] != ["tap", "wait", "swipe"] or any(
            s["duration"] <= 0 for s in steps):
        raise RuntimeError(f"Unexpected recorded steps {steps}")
    for position, expected in [(steps[0]["at"], target), (steps[2]["from"], start),
                               (steps[2]["to"], end)]:
        if point(position["x"], position["y"]) != expected:
            raise RuntimeError(f"Recorded {position} instead of {expected}")
    tap(13, "command")
    wait("Closed the macro editor", lambda: json.loads(tool("state", pid))["titles"] == ["Plum"])
    # Closing the editor can uncover Plum a second time. This command
    # becomes available once the first frame restores the input size.
    wait("Plum ready for playback",
         lambda: tool("command-enabled", pid, "Game", "Edit Game Controls…") == "enabled")
    click(center)  # Select this display for keyboard input again.
    tap(15)

    def playback():
        sent = inputs()[cursor:]
        return sent if sent.count(lift) >= 2 else None

    # The pointer uses finger 1. The first game control finger is 2.
    def finger(at):
        return contact(at).replace(" 1:", " 2:")

    sent = wait("Played both recorded gestures", playback)
    if (sent[:3] != [finger(target), lift, finger(start)] or sent[-2:] != [finger(end), lift]
            or any(not event.startswith(f"{lift} 2:") for event in sent[3:-2])):
        raise RuntimeError(f"Wrong macro playback {sent}")
    cursor += len(sent)

    def editor(password):
        guest.call("test.editor", port=port, password=password)
        state = "yes" if password else "no"
        wait(f"Secure event input {state}", lambda: hid("secure") == state)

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

    wait("Plum has a text session", lambda: any(e.get("attached") == port for e in events()))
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
    margin = round((window["corner"][0] + left) / 2), center[1]
    move(margin)
    pointer("down", margin)
    pointer("up", margin)
    tap(0, "substitute")
    wait("Plum still needs a picture click",
         lambda: "Click inside this window to type" in texts("Plum"))

    # The first click must both activate Plum and reach Android.
    focus("Lime")
    move(center)
    pointer("down", center)
    try:
        expect("Activating click began", contact(center))
    finally:
        pointer("up", center)
    expect_settled("Activating click ended", [], [contact(center), lift], [settle(10)])
    tap(1)
    expect("Only S reached the editor", commit(11, "s"))

    # Removing the selected control leaves no inspector field to take Undo.
    # Exercise AppKit's real target lookup, then leave the saved profile intact.
    tool("command", pid, "Game", "Edit Game Controls…")

    wait("Editor shows the saved control", lambda: "Tap" in buttons())
    tool("click", pid, "Tap")
    wait("Caret after Ta", lambda: hid("label-caret", pid) == "Tap")
    tap(51, "command")
    wait("Command-Delete kept the suffix", lambda: hid("label-text", pid) == "p")
    tap(6, "command")
    wait("Field Undo restored Tap", lambda: hid("label-text", pid) == "Tap")
    tool("click", pid, "Delete")
    wait("Deleted the control", lambda: "Tap" not in buttons() and "Save" in buttons())
    tool("command", pid, "Edit", "Undo")
    wait("Edit > Undo restored the control", lambda: "Tap" in buttons())
    tool("command", pid, "Edit", "Redo")
    wait("Edit > Redo removed the control", lambda: "Tap" not in buttons())
    tap(6, "command")
    wait("Command-Z restored the control", lambda: "Tap" in buttons())
    post("press", 56)
    try:
        tap(6, "command")
    finally:
        post("release", 56)
    wait("Shift-Command-Z removed the control", lambda: "Tap" not in buttons())
    tap(6, "command")
    wait("Restored the saved profile", lambda: "Tap" in buttons())
    tap(13, "command")  # Command-W closes just the editor.
    wait("Closed the editor", lambda: json.loads(tool("state", pid))["titles"] == ["Plum"])

    # Both launchers are already open. Return should bring the selected one
    # forward without starting another activity on its display.
    manager = running["manager"].pid
    tool("menu", manager, "Open Library")
    wait("Applications page", lambda: tool("select-row", manager, "Applications"))
    location = wait("Lime tile", lambda: hid("button-point", manager, "Lime"))
    lime = tuple(map(int, location.split()))
    move(lime)
    pointer("down", lime)
    pointer("up", lime)
    wait("Click selected Lime", lambda: hid("selected-app", manager, "Lime"))
    tap(124)  # Right arrow selects Plum.
    wait("Right arrow selected Plum", lambda: hid("selected-app", manager, "Plum"))
    tap(36)  # Return
    wait("Return opened Plum from the grid", lambda: hid("focused", pid) == "yes")
    # Leaving the pointer over Lime can show a help tag when the library
    # reopens. AppKit includes that window in the later window count.
    move(center)
    tool("menu", manager, "Open Library")
    wait("Library still selects Plum", lambda: hid("selected-app", manager, "Plum"))
    tool("command", manager, "File", "Uninstall…")

    def confirming():
        return "Uninstall" in json.loads(tool("buttons", manager))

    wait("Uninstall confirmation", confirming)
    tap(49)  # Space must not start the uninstall. Escape also works without Keyboard navigation.
    tap(53)
    wait("Dismissed without opening Android System",
         lambda: not confirming() and json.loads(tool("state", manager))["titles"] == ["Applications"])
    tool("close", manager, "Applications")
    focus("Plum")
