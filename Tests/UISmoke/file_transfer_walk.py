"""Send and receive synthetic files through Sharing on the hosted Mac."""

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

import observations as obs
from transfer_folders import watch_runner_folders
from updates import check
from sim.guest import icon

OLD_NS = 1_231_234_567_890_000_000
NOTE = b"A note from the file picker.\r\n"
ORIGINAL = b"Keep this file.\n"
ALERT = "Couldn’t save the file from Android"
EXISTS = "A file with that name already exists. Choose another name."
TOO_LARGE = re.compile(r"The file is larger than the \d.+ this disk has room for\. "
                       r"Free up space or choose another disk\.")


def fixture(path, data):
    with path.open("xb") as stream:
        stream.write(data)
    os.utime(path, ns=(OLD_NS, OLD_NS))
    check(path.stat().st_mtime_ns == OLD_NS, f"Could not set the old date on {path}")


def contents(path, data=None, *, original=False):
    """Also count hidden and empty partial files."""
    files = list(path.parent.iterdir())
    check(files == ([] if data is None else [path]), f"Unexpected files beside {path}: {files}")
    if data is not None:
        check(not path.is_symlink(), f"Unexpected link at {path}")
        actual = path.read_bytes()
        digest = hashlib.sha256(actual).hexdigest()
        check(actual == data and digest == hashlib.sha256(data).hexdigest(),
              f"Wrong bytes at {path}, SHA-256 {digest}")
    if original:
        check(path.stat().st_mtime_ns == OLD_NS, f"Changed the date of {path}")


def staged(path):
    # The guest has withheld the end marker. Wait for the write itself.
    files = list(path.parent.iterdir())
    if not files:
        return False
    check(len(files) == 1 and files[0].name.startswith(".") and not files[0].is_symlink(),
          f"Expected one private partial file, got {files}")
    return files[0].read_bytes() == NOTE


def check_import(rows, name, data, *, image):
    request = dict(v=1, op="file.import", name=name, size=len(data))
    if image:
        request["modified"] = OLD_NS // 1_000_000
    receipt = dict(v=1, ok=True, name="Android " + name, size=len(data),
                   sha256=hashlib.sha256(data).hexdigest())
    check(rows == [dict(fileImport=request, receipt=receipt)], f"Wrong import for {name}: {rows}")
    # Python treats 123.0 and 123 as equal. Android requires a JSON integer.
    if image:
        check(type(rows[0]["fileImport"]["modified"]) is int, f"Expected integer milliseconds for {name}")


def select_upload(driver, state, current, act, wait):
    """Only observations can be retried, including after a focus request."""
    selectable = ("row", "icon", "only file", "ready")
    if state == "columns":
        # The panel runs in a view service. Verify the effect there.
        release = "release-ack 19 command\n"  # Command-2
        result = subprocess.run([driver, "hid", "events"], input="press 19 command\n" + release,
                                text=True, check=True, stdout=subprocess.PIPE)
        check(result.stdout == release, "Could not post the list view shortcut")
        state = obs.observe(wait, "Upload selection in the open panel", lambda: current("list"),
                            lambda value: value == "focus" or value in selectable)
        if state == "focus":
            act("focus")
            state = obs.observe(wait, "Focus on the one-file list", lambda: current("focused"),
                                lambda value: value in selectable)
    check(state in selectable, f"Unexpected upload state {state!r}")
    if state != "ready":
        act("select", state)


def walk(driver, manager, tool, wait, events, guest, env, reads):
    home = Path(env["HOME"])
    probe = home / "file-panels"
    subprocess.run(["swiftc", Path(__file__).with_name("file_panels.swift"), "-o", probe], check=True)

    def panel(*args):
        return obs.invoke(probe, env, *args, reads=reads)

    def titles():
        return json.loads(tool("state", manager))["titles"]

    def texts():
        return json.loads(tool("texts", manager, presence=True))

    def idle():
        return (len(titles()) == 1 and tool("row-state", manager, "Sharing") == "selected"
                and tool("enabled-button", manager, "Send Files…")
                and tool("enabled-button", manager, "Receive a File…"))

    def choose(prompt, path):
        def current(*phase):
            return panel("read", manager, prompt, path, *phase)

        label = "Send Files…" if prompt == "Send" else "Receive a File…"
        wait(f"Sharing ready for {label}", idle)
        ticket = home / "next-transfer"
        with ticket.open("x", encoding="utf-8") as stream:
            stream.write(str(path))
        with obs.pressed(tool, "open-dialog", manager, label):
            state = obs.observe(wait, f"{label} opened in {path.parent.name}", current,
                                lambda value: not ticket.exists() and
                                (prompt == "Send" or value == "ready" and "Android System" in titles()))
        if prompt == "Send":
            def act(action, *phase):
                panel(action, manager, prompt, path, *phase)

            select_upload(driver, state, current, act, wait)
        wait(f"{prompt} ready for {path}", lambda: current("selected") == "ready")

    def send(name, data, *, image):
        path = Path(tempfile.mkdtemp(prefix="transfer-", dir=home)) / name
        fixture(path, data)
        choose("Send", path)
        contents(path, data, original=True)
        cursor = len(events())
        with obs.pressed(panel, "press", manager, "Send", path, "ready", "Send"):
            message = f"Saved “Android {name}” to Android Downloads."
            wait(message, lambda: idle() and message in texts())
            check_import(obs.since(events, cursor, lambda e: "fileImport" in e), name, data, image=image)

    def warning(path):
        def current():
            return panel("read", manager, "Save", path)

        # Some AppKit versions can ask about replacing the file before
        # calling the delegate. Decline that question. Never press Replace.
        answer = obs.observe(wait, "Occupied name in the save panel", current,
                             lambda state: state in ("refused", "replace question"))
        contents(path, ORIGINAL, original=True)
        if answer == "replace question":
            print("AppKit asked first. Cancelling without testing the panel delegate.")
        dismiss = "OK" if answer == "refused" else "Cancel"
        with obs.pressed(panel, "press", manager, "Save", path, answer, dismiss):
            wait("Back to the same save panel", lambda: current() == "ready")

    def failure(matches):
        def shown():
            lines = texts()
            return (ALERT in lines and any(matches(line) for line in lines)
                    and tool("enabled-button", manager, "OK"))

        wait("Save refused with the expected reason", shown)
        with obs.pressed(tool, "click", manager, "OK", ALERT):
            wait("Save error dismissed", lambda: ALERT not in json.loads(tool("texts", manager)))

    def receive(mode, *, stop_android=False):
        path = Path(tempfile.mkdtemp(prefix="transfer-", dir=home)) / "Android note.txt"
        if mode == "existing":
            fixture(path, ORIGINAL)
        guest.call("test.offerFile", name=path.name, mode=mode)
        cursor = len(events())
        choose("Save", path)

        def closed():
            return obs.since(events, cursor, lambda e: e.get("exportClosed") == mode)

        def copy_started():
            return (obs.since(events, cursor, lambda e: e.get("fileAccepted") == mode)
                    and "Save from Android" not in titles() and staged(path))

        def finished(message):
            wait(message, lambda: closed() and message in texts())

        with obs.pressed(panel, "press", manager, "Save", path, "ready", "Save"):
            if mode == "existing":
                warning(path)
                with obs.pressed(panel, "press", manager, "Save", path, "ready", "Cancel"):
                    finished("No file was saved.")
            elif mode == "oversize":
                failure(TOO_LARGE.fullmatch)
            elif mode == "cancel":
                wait("Cancel after writing a partial file", lambda: copy_started()
                     and tool("enabled-button", manager, "Cancel"))
                if stop_android:
                    return path
                with obs.pressed(tool, "click", manager, "Cancel"):
                    finished(f"Cancelled. Check whether “{path.name}” was saved on this Mac.")
            elif mode == "occupied":
                # Install a different file after validation. RENAME_EXCL must
                # still protect it even if AppKit handled the earlier question.
                try:
                    wait("Working file before publication", copy_started)
                    fixture(path, ORIGINAL)
                finally:
                    guest.call("test.finishFile")
                failure(lambda line: line == EXISTS)
            else:
                finished(f"Saved “{path.name}” on this Mac.")

        accepted = mode not in ("existing", "oversize")
        result = wait(f"Guest finished {mode}", closed)
        check(result == [dict(exportClosed=mode, accepted=accepted)], result)
        if mode in ("existing", "occupied"):
            contents(path, ORIGINAL, original=True)
        else:
            contents(path, NOTE if mode == "save" else None)
        wait("Android System still open", lambda: "Android System" in titles())
        with obs.pressed(tool, "close", manager, "Android System"):
            wait("Back to Sharing after receive", idle)

    with watch_runner_folders() as verify:
        send("picture.png", base64.b64decode(icon(48)["png"]), image=True)
        send("note.txt", NOTE, image=False)
        for mode in ("save", "existing", "cancel", "occupied", "oversize"):
            receive(mode)
            verify()
        # Leave a second partial file for Stop Android to interrupt.
        return receive("cancel", stop_android=True)
