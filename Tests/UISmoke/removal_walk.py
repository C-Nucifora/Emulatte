"""Cancel removal after the simulated engine returns an unreadable state."""

import fcntl
import json
import os
from pathlib import Path

import observations as obs

REMOVE = "Remove Emulatte data?"
PROGRESS = "Removing Emulatte data…"
KEEP = "Keep Android instances and remove the other data?"
COMMAND = "Remove All Emulatte Data…"


def walk(manager, tool, wait, trace, events, instance):
    record = instance / "Instance.json"
    folder = instance.stat()
    before = record.read_bytes()

    def texts():
        return json.loads(tool("texts", manager))

    def sheets():
        return json.loads(tool("sheets", manager))

    def question(title):
        shown = texts()
        if "Emulatte removed the selected data" in shown or "Some items remain" in shown:
            raise RuntimeError(f"Unexpected removal report before cancellation or retry: {shown}")
        if title not in shown:
            return False
        current = sheets()
        if (PROGRESS in shown or any("Please Wait" in buttons for buttons in current)
                or tool("button-state", manager, "Please Wait")):
            raise RuntimeError(f"Removal progress still visible with {title}")
        if title == KEEP:
            reason = "couldn’t check whether Android is using this folder"
            if not any(reason in text and instance.name in text for text in shown):
                return False
        return ({KEEP, REMOVE}.intersection(shown) == {title}
                and any({"Remove Data", "Cancel"} <= set(buttons) for buttons in current))

    def progress():
        shown = texts()
        return (PROGRESS in shown and KEEP not in shown and REMOVE not in shown
                and any("Please Wait" in buttons for buttons in sheets())
                and tool("button-state", manager, "Please Wait") == "disabled")

    def dismissed():
        return (not sheets() and {KEEP, REMOVE, PROGRESS}.isdisjoint(texts())
                and obs.command_state(tool, manager, "Emulatte", COMMAND) == "enabled off")

    wait("First removal question", lambda: question(REMOVE))
    cursor = len(events())

    def replies():
        return [event["removalState"] for event in events()[cursor:]
                if "removalState" in event and Path(event["instance"]).samefile(instance)]

    # Only arm the gate at the confirmation. Closing the file also releases
    # the engine if the driver fails while inspecting the progress sheet.
    gate = Path(f"{trace}.hold-removal")
    with gate.open("x") as held:
        try:
            fcntl.flock(held, fcntl.LOCK_EX)
            held.write(str(instance))
            held.flush()
            with obs.pressed(tool, "click", manager, "Remove Data", REMOVE):
                wait("Engine checking the removal instance", lambda: replies() == ["waiting"])
                wait("Removal sheet has a disabled Please Wait button", progress)
                if replies() != ["waiting"]:
                    raise RuntimeError("Engine answered before the progress check finished")
                fcntl.flock(held, fcntl.LOCK_UN)
                wait("Engine returned unreadable state", lambda: replies() == ["waiting", "unreadable"])
                wait("Keep instances question replaced progress", lambda: question(KEEP))
        finally:
            gate.unlink(missing_ok=True)

    with obs.pressed(tool, "click", manager, "Cancel", KEEP):
        wait("Cancelled removal and enabled the menu command again", dismissed)
    with obs.pressed(tool, "command", manager, "Emulatte", COMMAND):
        wait("Reopened the original removal question", lambda: question(REMOVE))
    if (not os.path.samestat(folder, instance.lstat()) or record.is_symlink()
            or record.read_bytes() != before):
        raise RuntimeError("Cancelled removal changed the test instance")
