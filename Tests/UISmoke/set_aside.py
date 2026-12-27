"""Recover from an unreadable simulated disk manifest in the disposable manager."""

from datetime import datetime
import json
from pathlib import Path
from uuid import UUID

import instances
import observations as obs
from updates import check

ACTION = "Set Aside and Start Fresh"
MARKER = b"a note from the damaged Android"
OFFSET = 1024  # Beyond the simulated engine's boot note.


def marker(disk):
    with disk.open("rb") as stream:
        stream.seek(OFFSET)
        return stream.read(len(MARKER))


def listing(folder):
    """A rename keeps the same files, including the sparse disks."""
    result = {}
    for path in folder.rglob("*"):
        info = path.lstat()
        result[path.relative_to(folder)] = (info.st_ino, info.st_size, info.st_mtime_ns)
    return result


def walk(manager, tool, wait, session, events, selected, enabled):
    root = session.parent / "Instances"

    def folders():
        # Finder can leave a .DS_Store beside the instance folders.
        return {path for path in root.iterdir() if path.is_dir()}

    def texts(*, presence=False):
        return json.loads(tool("texts", manager, presence=presence))

    def running(cursor):
        wait("Android answered and offers Stop", lambda: session.exists() and enabled("Stop"))
        boot = json.loads(session.read_text())
        folder = root / str(UUID(boot["instance"])).upper()
        history = events()[cursor:]
        starts = [event for event in history if "pid" in event]
        check(len(starts) == 1 and Path(starts[0]["instance"]).samefile(folder)
              and not starts[0]["pending"] and any("apps" in event for event in history)
              and boot["manager"] == manager, f"Unexpected Android start: {starts}, {boot}")
        wait("Running instance selected", lambda: selected(folder.name, ready=False))
        record = json.loads((folder / "Instance.json").read_text())
        check(record["id"] == folder.name, f"Wrong instance record in {folder}")
        return folder

    def stop(folder):
        cursor = len(events())
        with obs.pressed(tool, "click", manager, "Stop"):
            wait("Stopped and ready to restart", lambda: not session.exists()
                 and enabled("Start Android") and selected(folder.name))
            history = events()[cursor:]
            check({"request": "shutdown"} in history and history[-1].get("stopped"), history)
            result = json.loads((folder / "EngineExit.json").read_text())
            check(result["status"] == 0, result)
        # The simulator checks every system and data disk before reporting confirmed.
        kind, manifest, reason = instances.read(folder)
        check(kind == "confirmed", (kind, reason))
        return instances.disks(folder, manifest["current"]) / "userdata.img"

    # A download keeps the image folder needed for Start Fresh. Picking an
    # existing instance with disks clears that path.
    before = folders()
    check(not session.exists() and not events(), "Android already ran in the disposable manager")
    wait("Local test download available", lambda: enabled("Download Android"))
    with obs.pressed(tool, "click", manager, "Download Android"):
        wait("New instance ready to start", lambda: enabled("Start Android"))
        original, = folders() - before
        wait("Downloaded instance selected", lambda: selected(original.name))
    cursor = len(events())
    with obs.pressed(tool, "click", manager, "Start Android"):
        folder = running(cursor)
        check(folder == original, f"Started {folder} instead of {original}")
    disk = stop(original)

    with disk.open("r+b") as stream:
        stream.seek(OFFSET)
        stream.write(MARKER)
    damaged = b'{"layout":'
    (original / instances.MANIFEST).write_bytes(damaged)
    check(instances.state_line(original) == "state=damaged reason=manifest", "Expected manifest damage")
    contents = listing(original)
    record = json.loads((original / "Instance.json").read_text())
    check(marker(disk) == MARKER, "Could not mark the original disk")

    def preserved(folder):
        found = listing(folder)
        changed = sorted(path for path in contents.keys() | found.keys() if contents.get(path) != found.get(path))
        check(not changed, f"Files changed in {folder}: {changed}")
        check((folder / instances.MANIFEST).read_bytes() == damaged, "The damaged manifest changed")
        check(marker(folder / disk.relative_to(original)) == MARKER, "Lost the original data disk marker")

    cursor = len(events())
    warning = "Android Runtime needs attention"
    with obs.pressed(tool, "click", manager, "Start Android"):
        obs.observe(wait, "Startup reports the unreadable manifest", lambda: texts(presence=True),
                    lambda shown: warning in shown and any(
                        "which disks this Android instance starts from is unreadable" in text for text in shown))
    with obs.pressed(tool, "click", manager, "OK", warning):
        wait("Recovery offered for the selected instance", lambda: warning not in texts()
             and enabled(ACTION + "…") and selected(original.name))

    question = f"Set \u2068{record['name']}\u2069 · {original.name[:8]} aside?"

    def ask():
        wait("No outstanding question", lambda: question not in texts() and enabled(ACTION + "…"))
        with obs.pressed(tool, "open-dialog", manager, ACTION + "…"):
            wait("Set Aside names the damaged instance", lambda: tool("alert-ready", manager, ACTION, question)
                 and tool("alert-ready", manager, "Cancel", question))
            wait("Start Fresh names the saved 128 GB choice", lambda: any(
                "128 GB of storage" in " ".join(text.split()) and "renamed folder" in text
                for text in texts(presence=True)))

    ask()
    with obs.pressed(tool, "press", manager, "Cancel", question):
        wait("Cancel returned to the damaged instance", lambda: question not in texts()
             and selected(original.name) and enabled(ACTION + "…"))
        check(folders() == before | {original}, "Cancel changed the instance list")
        preserved(original)

    # A restored folder can have the same path, instance ID and name.
    ask()
    saved = root.parent / "Original before restore"
    original.rename(saved)
    original.mkdir(mode=0o700)
    restored = original / "Instance.json"
    restored.write_bytes((saved / restored.name).read_bytes())
    replacement = listing(original)
    with obs.pressed(tool, "press", manager, ACTION, question):
        obs.observe(wait, "Start Fresh refuses the replacement folder", lambda: texts(presence=True),
                    lambda shown: warning in shown and any("same Android folder" in text for text in shown))
    check(folders() == before | {original} and listing(original) == replacement, "Changed the replacement")
    check(not session.exists() and len(events()) == cursor, "Started Android after the folder changed")
    preserved(saved)
    restored.unlink()
    original.rmdir()
    saved.rename(original)
    with obs.pressed(tool, "click", manager, "OK", warning):
        wait("Ready to retry with the original folder", lambda: warning not in texts()
             and selected(original.name) and enabled(ACTION + "…"))
    ask()
    check(not session.exists() and len(events()) == cursor, "Android started before confirmation")
    with obs.pressed(tool, "press", manager, ACTION, question):
        fresh = running(cursor)
        check(fresh != original and fresh not in before and not original.exists(), "Reused the old instance")
        wait("Set Aside closed", lambda: question not in texts())
    new_disk = stop(fresh)
    # The simulated image has no descriptor. The 128 GB choice leaves 125 GB
    # for data after system files and growth, rounded down to whole GiB.
    check(new_disk.stat().st_size == 116 << 30, "Start Fresh ignored the confirmed storage size")
    check(marker(new_disk) == bytes(len(MARKER)), "Fresh Android inherited the old data")

    remaining = folders() - before - {fresh}
    check(len(remaining) == 1, f"Expected one dated folder, found {remaining}")
    dated, = remaining
    stamp = "%Y-%m-%d %H.%M.%S"
    date = datetime.strptime(dated.name.removeprefix(original.name + " set aside "), stamp)
    check(dated.name == original.name + " set aside " + date.strftime(stamp), dated)
    preserved(dated)
    print("The dated folder kept the original disks", dated.name)
