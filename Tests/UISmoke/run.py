"""Drive Emulatte and two signed launcher bundles on a disposable macOS runner."""

from collections import Counter
from contextlib import closing, contextmanager, ExitStack
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
import json
import os
import re
from pathlib import Path
import plistlib
import pwd
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import installer
import launchers
import observations
import updates
import accessibility_walk

PROGRAM = HERE.parents[1] / "build/Emulatte.app/Contents/MacOS/Emulatte"
# Seconds a launcher has to exit once its window has closed or the manager has quit.
LAUNCHER_EXIT = 5
REPORTS = Path("Library/Logs/DiagnosticReports")
IMAGES = ("boot", "init_boot", "vendor_boot", "super", "userdata", "vbmeta", "vbmeta_system",
          "vbmeta_system_dlkm", "vbmeta_vendor_dlkm")


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def display_ready(shown):
    # DisplayWindow.updateMessage can show a connection error over the last frame.
    blocked = ("Waiting for", "Opening ", "Unlock Android", "Android is paused",
               "Android hasn’t opened a display for ", "This window lost its connection to Android")
    return not any(text.startswith(blocked) or "trying again" in text for text in shown)


def matches_window(row, label, bundle, expected=None):
    """A matching title alone can be the separate title bar on a Space transition."""
    return (row["count"] == 1 and row["title"] == label and row["bundle"] == bundle
            and (expected is None or row["window"] == expected["window"]))


def full_screen_ready(tool, window):
    # AppKit can put a separate title bar above the screen. Find the original
    # window by number. The AX driver requires a single full-screen window.
    pid = window["pid"]
    return (window["window"] in json.loads(tool("window-ids", pid))
            and tool("full-screen-state", pid) == "on"
            and display_ready(json.loads(tool("window-texts", pid, window["title"]))))


def window_history(events, reopening):
    """Show the current boot's events in engine.jsonl line order."""
    order = []
    paused = False
    for number, event in enumerate(events, 1):
        command = event.get("command", "")
        if command in ("pause", "resume") or command.startswith("display "):
            if command in ("pause", "resume"):
                paused = command == "pause"
            order.append(f"{number} {command}")
        elif "apps" in event:
            order.append(f"{number} listed {[app['label'] for app in event['apps']]}")
        elif "launched" in event:
            order.append(f"{number} {event['launched']} on port {event['port']} "
                         f"{event['width']}x{event['height']} paused={event.get('paused', paused)}")
        if number == reopening:
            order.append(f"open Lime and Plum paused={paused}")
    return " -> ".join(order)


def crashes(home):
    return {path for folder in (Path.home(), home, Path("/"))
            for path in (folder / REPORTS).glob("*")
            if path.suffix in (".ips", ".crash")
            and path.name.startswith(("Emulatte", "PlayerLauncher", "Lime", "Plum", "Fig",
                                      "Python", "python", "avo-vmm", "WindowServer"))}


def check_lease(session, port, owner):
    with (session.parent / "Displays" / f"{port}.lock").open() as lease:
        check(lease.read() == owner, f"Expected display {port} to belong to {owner}")
        try:
            fcntl.flock(lease, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            return  # The launcher still holds its exclusive lock.
    raise RuntimeError(f"Display {port} has no exclusive lease")


def capture(window, path):
    try:
        subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", str(window), path],
                       check=True, timeout=10)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Window capture unavailable: {error}")


class Opened:
    """A process that Launch Services started, with the parts of Popen used here."""

    returncode = None

    def __init__(self, pid):
        self.pid = pid

    def poll(self):
        if self.returncode is None:
            try:
                os.kill(self.pid, 0)
            except ProcessLookupError:
                self.returncode = 0  # Its real parent is launchd, which keeps the status.
        return self.returncode

    def wait(self, timeout):
        deadline = time.monotonic() + timeout
        while self.poll() is None:
            if time.monotonic() > deadline:
                raise subprocess.TimeoutExpired(f"pid {self.pid}", timeout)
            time.sleep(0.05)
        return self.returncode

    def kill(self):
        os.kill(self.pid, signal.SIGKILL)


def configuration(home):
    images = home / "images"
    images.mkdir()
    for name in IMAGES:
        (images / f"{name}.img").write_bytes(name.encode())
    key = home / "smoke.avbpubkey"
    key.write_bytes(b"smoke public key")
    settings = dict(mode="managed", executable=(HERE / "avo-vmm").as_uri(), images=images.as_uri(),
                    avbKey=key.as_uri(), cpus=4, memoryMiB=4096, displayWidth=720,
                    displayHeight=1280, refreshRate=60)
    # NSArgumentDomain interprets a hexadecimal property list value as Data.
    return "<" + json.dumps(settings).encode().hex() + ">"


def check_grid(manager, labels, tool, wait):
    """Count columns from the centres of every app button, independently of SwiftUI."""
    def layout():
        window, = observations.windows(tool, manager)
        if window["count"] != 1 or tool("row-state", manager, "Applications") != "selected":
            return None
        grid = json.loads(tool("app-grid", manager, *labels))
        points = grid.values()
        if grid.keys() != set(labels) or len({tuple(point) for point in points}) != len(labels):
            return None
        width = round(window["frame"][0] / window["scale"])
        centres = sorted({x for x, _ in points})
        return width, len(centres), centres[-1] - centres[0]

    tool("hid", "focus", manager)
    observations.select_page(wait, tool, manager, "Applications")
    original = wait("Library width and columns before resize", layout)
    tool("resize", manager, 1100 - original[0], 0)
    # AppKit can constrain the window to the screen. SwiftUI reflows later.
    # The hosted screen can fit five columns at both widths. Their centres
    # must spread out even when the column count stays the same.
    wide = observations.observe(wait, "Grid filled the wider library", layout,
                                lambda grid: grid[0] > original[0] and grid[1] >= original[1]
                                and grid[2] > original[2])
    tool("resize", manager, 720 - wide[0], 0)
    narrow = observations.observe(wait, "Fewer columns in the narrower library", layout,
                                  lambda grid: grid[0] < original[0] and grid[1] < original[1])
    tool("resize", manager, original[0] - narrow[0], 0)
    observations.observe(wait, "Restored library width and columns", layout,
                         lambda grid: grid == original)


def runtime_footers(home, manager, tool, wait, reads):
    probe = home / "runtime-footer"
    subprocess.run(["swiftc", HERE / "runtime_footer.swift", "-o", probe], check=True)
    observations.select_page(wait, tool, manager, "Android Runtime")
    observations.observe(wait, "Android Runtime controls", lambda: tool("buttons", manager, presence=True),
                         lambda buttons: "Rename Instance…" in json.loads(buttons))

    def read():
        # A brief failure must not cost a group its only visible step.
        for _ in range(5):
            try:
                return json.loads(observations.invoke(probe, os.environ, manager, reads=reads))
            except observations.Unavailable:
                time.sleep(0.1)
        return json.loads(observations.invoke(probe, os.environ, manager, reads=reads, presence=True))

    def inside(box, rect):
        return box[0] <= rect[0] < rect[2] <= box[2] and box[1] <= rect[1] < rect[3] <= box[3]

    def width(row):
        return round(row["window"][2] - row["window"][0])

    def measure(layout):
        # Scroll between observations. A grouped form can create its rows lazily.
        pending = [["region", "motion", "language"], ["setup", "data"],
                   ["mac", "display"], ["ready", "pause", "awake"]]
        leading = None
        errors = Counter()
        for step in range(11):
            if step:
                position = step / 10
                observations.invoke(probe, os.environ, manager, position)
                layout = observations.observe(wait, f"Runtime scroll to {position}", read,
                                              lambda row: abs(row["scroll"][0] - position) < 0.01)
            errors.update(reads.errors)
            for group in pending.copy():
                names = group
                if group[0] == "mac":
                    names = group + [name for name in ("cpus", "memory") if name in layout]
                if not all(name in layout and inside(layout["pane"], layout[name]) for name in names):
                    continue
                frames = [layout[name] for name in names]
                if leading is None:
                    leading = frames[0][0]
                check(all(inside(layout["window"], r) and abs(r[0] - leading) <= 1 for r in frames),
                      (names, layout))
                check(all(a[3] <= b[1] for a, b in zip(frames, frames[1:])), (names, layout))
                print("Runtime footer", width(layout), names, frames)
                pending.remove(group)
            if not pending:
                return
        if errors:
            print("Unavailable reads during Runtime measurements", dict(errors))
        raise RuntimeError(f"Runtime paragraphs never visible together: {pending}, {layout}")

    original = observations.observe(wait, "Runtime scroll area", read, bool)
    measure(original)
    tool("resize", manager, 720 - width(original), 0)
    # AppKit can constrain a resize. Wait for the detail pane to reflow too.
    def narrower(row):
        pane = row["pane"]
        return (width(row) < width(original)
                and pane[2] - pane[0] < original["pane"][2] - original["pane"][0])

    narrow = observations.observe(wait, "Narrow Runtime page", read, narrower)
    observations.invoke(probe, os.environ, manager, 0)
    top = observations.observe(wait, "Top of narrow Runtime page", read,
                               lambda row: row["scroll"][0] == 0 and width(row) == width(narrow))
    measure(top)
    tool("resize", manager, width(original) - width(narrow), 0)
    observations.observe(wait, "Restored Runtime page", read, lambda row: width(row) == width(original))
    observations.select_page(wait, tool, manager, "Applications")
    observations.observe(wait, "Back to Applications", lambda: tool("enabled-button", manager, "Refresh"),
                         lambda state: state == "enabled")


def app_info(driver, manager, tool, wait, texts, events, state):
    package = "local.emulatte.lime"
    point = wait("Lime tile in Applications", lambda: tool("hid", "button-point", manager, "Lime"))
    subprocess.run([driver, "hid", "events"], input=f"move {point}\n", text=True, check=True)
    wait("Pointer over Lime", lambda: tool("hid", "pointer") == point)
    subprocess.run([driver, "hid", "events"], input=f"down {point}\nup {point}\n",
                   text=True, check=True)
    wait("Selected Lime", lambda: tool("hid", "selected-app", manager, "Lime"))
    wait("Get Info enabled", lambda: tool("command-state", manager, "File", "Get Info") == "enabled off")
    tool("command", manager, "File", "Get Info")

    def enabled(button):
        return tool("enabled-button", manager, button) == "enabled"

    def listed():
        labels = {t.strip("\u2068\u2069") for t in texts("manager", presence=True)}
        return ({"Game Data", "main.obb", "9 bytes"} <= labels
                and enabled("Remove…"))

    wait("App Info lists the expansion and its size", listed)
    question = "Remove this game data?"
    for action in ("Cancel", "Remove"):
        wait("Game data question closed", lambda: question not in texts("manager"))
        with observations.pressed(tool, "open-dialog", manager, "Remove…"):
            wait("Confirm game data removal", lambda: question in texts("manager", presence=True)
                 and enabled("Cancel") and enabled("Remove"))
        tool("dismiss-alert", manager, question, action)
        if action == "Cancel":
            wait("Cancel kept the expansion", listed)
            check(not any("removed" in e for e in events()), "Cancel removed a file")

    def refreshed():
        calls = [e for e in events() if e.get("package") == package
                 and ("removed" in e or "expansions" in e)]
        return (len(calls) >= 4 and calls[-3].get("expansions") == [dict(name="main.obb", size=9)]
                and calls[-2].get("removed") == "main.obb"
                and calls[-1].get("expansions") == [] and enabled("Language…")
                and "Game Data" not in texts("manager") and not enabled("Remove…"))

    wait("Android removed main.obb and App Info refreshed the list", refreshed)
    expected = dict(settings="language", package=package, display=0)
    cursor = len(events())
    with observations.pressed(tool, "click", manager, "Language…"):
        wait("Lime language settings accepted on Android System", lambda: expected in events()[cursor:]
             and "Android System" in state()[0] and "App info" not in texts("manager"))
    tool("close", manager, "Android System")

    def library_ready():
        titles, _ = state()
        return len(titles) == 1 and "Android System" not in titles and enabled("Refresh")

    wait("Back to the library", library_ready)


@contextmanager
def removal_check(failures, label):
    """Keep independent checks running through the second post-quit scan."""
    try:
        yield
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        failures.append(f"{label}: {error}")
        print("Removal check failed", failures[-1])


def seed_runtime(tool, temporary, first_runtime, stack, failures):
    root = Path(tool("temporary-directory")).resolve(strict=True)
    check(root in (temporary.resolve(), Path(first_runtime).parent.resolve()),
          f"Unexpected temporary directory {root}")
    runtime = root / ("ap." + uuid4().hex[:6])
    runtime.mkdir(mode=0o700)
    marker = runtime / ".emulatte-runtime"

    def cleanup():
        with removal_check(failures, "Runtime cleanup"):
            if runtime.exists() and not runtime.is_symlink():
                marker.unlink(missing_ok=True)
                runtime.rmdir()

    stack.callback(cleanup)
    marker.touch(exist_ok=False)
    return runtime


def hosted_runner():
    return (os.environ.get("GITHUB_ACTIONS") == "true"
            and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and pwd.getpwuid(os.getuid()).pw_name == "runner")


def check_environment():
    if not hosted_runner():
        if os.environ.get("EMULATTE_SMOKE_REMOVE_DATA") == "1":
            raise SystemExit("Removal requires a GitHub-hosted runner.")
        if os.environ.get("EMULATTE_SMOKE_USE_REAL_PREFERENCES") != "1":
            raise SystemExit("This test uses the account’s real Emulatte preferences. "
                             "Set EMULATTE_SMOKE_USE_REAL_PREFERENCES=1 to continue.")
    elif os.environ.get("EMULATTE_SMOKE_REMOVE_DATA") != "1":
        raise SystemExit("The hosted removal test requires EMULATTE_SMOKE_REMOVE_DATA=1.")
    print("This test uses the account’s real Emulatte preferences.")


def exercise(driver, output, home, stack, send_input, failures, cleanup):
    walk_start = time.strftime("%Y-%m-%d %H:%M:%S")
    trace = output / "engine.jsonl"
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home),
               SMOKE_TRACE=str(trace), SMOKE_EXPECT_KEY=str(home / "smoke.avbpubkey"),
               PYTHONDONTWRITEBYTECODE="1")
    session = home / "Library/Application Support/Emulatte/Session.json"
    running = {}
    system = "Android System"
    log = stack.enter_context((output / "player.log").open("w"))

    reads = observations.ReadLog()

    def tool(*args, presence=False):
        return observations.invoke(driver, env, *args, reads=reads, presence=presence)

    def start(name, *args, bundle=None, stdin=None, stdout=log):
        if bundle:
            process = Opened(int(tool("open", bundle, *args)))
        else:
            process = subprocess.Popen(args, env=env, stdin=stdin, stdout=stdout, stderr=log)

        def cleanup():
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)

        stack.callback(cleanup)
        running[name] = process
        print(f"Started {name} pid {process.pid}")
        return process.pid

    def sample(name, pid):
        """Where a process is stuck says more than the fact that it is."""
        subprocess.run(["sudo", "-n", "/usr/bin/sample", str(pid), "2", "-file",
                        output / f"{name}.log"], timeout=60)

    def gone(name, timeout):
        process = running.pop(name)
        begun = time.monotonic()
        try:
            check(process.wait(timeout=timeout) == 0, f"{name} exited with {process.returncode}")
        except subprocess.TimeoutExpired:
            sample(name, process.pid)
            raise RuntimeError(f"{name} is still running after {timeout} seconds")
        print(f"{name} exited normally after {time.monotonic() - begun:.1f} s")

    def quit(name):
        tool("quit" if name == "manager" else "close", running[name].pid)
        gone(name, 20 if name == "manager" else LAUNCHER_EXIT)

    def events():
        if not trace.exists():
            return []
        return [json.loads(line) for line in trace.read_text().splitlines(keepends=True)
                if line.endswith("\n")]

    def commands():
        return [event["command"] for event in events() if "command" in event]

    def wait(description, test, *, requires=()):
        # Check every prerequisite again on each poll, under the same deadline.
        checks = (*requires, (description, test))
        failed = description
        reads.errors.clear()
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            for name, process in running.items():
                check(process.poll() is None, f"{name} exited early with {process.returncode}")
            reads.last.clear()
            for failed, read in checks:
                try:
                    result = read()
                except observations.Unavailable:
                    break
                if not result:
                    break
            else:
                print(description, result)
                return result
            time.sleep(0.1)
        reads.report(failed)
        if requires and "manager" in running:
            try:
                row, = inspect("manager")
                if row["count"] == 1:
                    capture(row["window"], output / "library-at-timeout.png")
                print("Library text at timeout", texts("manager", presence=True))
            except (subprocess.SubprocessError, observations.Unavailable) as error:
                print("Library unavailable at timeout", error)
        try:
            if send_input:
                print(tool("hid", "input-state"))
            if send_input and "Plum" in running:
                print("Plum at timeout", texts("Plum", presence=True))
                sample("Plum", running["Plum"].pid)
            if "manager" in running:
                print("Manager at timeout", state(), inspect("manager"))
                print("Menu at timeout", tool("items", running["manager"].pid))
        except (KeyError, subprocess.SubprocessError, observations.Unavailable) as error:
            print(f"Menu unavailable: {error}")
        raise TimeoutError(failed)

    def inspect(*names):
        return observations.windows(tool, *(running[name].pid for name in names))

    def check_on_top(enabled):
        pid = running["Plum"].pid
        tool("hid", "focus", pid)
        wait("Plum is key", lambda: tool("hid", "focused", pid) == "yes")
        expected = "enabled on" if enabled else "enabled off"

        # Focus can return before the menu and window levels reflect the new Space.
        def matches():
            state = tool("command-state", pid, "Window", "Always on Top")
            plum, lime = inspect("Plum", "Lime")
            print("Always on Top", state, "Plum floating", plum.get("floating"),
                  "Lime", lime.get("floating"))
            return (state == expected and visible("Plum", plum) and visible("Lime", lime)
                    and plum.get("floating") is enabled and lime.get("floating") is False)

        wait(f"Always on Top {expected} with matching window levels", matches)

    def state():
        found = json.loads(tool("state", manager))
        return found["titles"], found["regular"]

    def library_title(with_system=False):
        titles, regular = state()
        # The hosting window starts as Emulatte. The navigation title follows
        # the selected page only after SwiftUI has updated the detail view.
        if (regular and len(titles) == 1 + with_system and (system in titles) == with_system
                and tool("row-state", manager, "Applications")):
            return next(title for title in titles if title != system)

    def close_library(with_system=False):
        page = wait("Library is open", lambda: library_title(with_system))
        tool("close", manager, page)
        expected = ([system], True) if with_system else ([], False)
        wait("Library closed with expected Dock policy", lambda: state() == expected)

    def items():
        return {title for title, enabled in observations.status(tool, manager).items() if enabled}

    def texts(label, *, presence=False):
        return json.loads(tool("texts", running[label].pid, presence=presence))

    def visible(label, row, expected=None):
        return matches_window(row, label, bundles[label], expected)

    def healthy(label, row, expected=None):
        if not visible(label, row, expected):
            return False
        shown = json.loads(tool("window-texts", row["pid"], label))
        return display_ready(shown)

    def presented(label, *, window=None, full_screen=False):
        # Hiding a ring-backed window clears the input size, even though its old
        # picture remains visible. Editing requires a frame from the new layout.
        pid = running[label].pid
        if hosted:
            tool("hid", "focus", pid)
            wait(f"{label} can edit controls",
                 lambda: tool("hid", "focused", pid) == "yes"
                 and observations.command_state(tool, pid, "Game", "Edit Game Controls…") == "enabled off")
        wait(f"{label} shows its picture",
             lambda: full_screen_ready(tool, window) if full_screen
             else healthy(label, inspect(label)[0], window))

    def subscribed(port, cursor):
        return observations.subscription(events(), port, cursor)

    def open_app(label, launch_services=False, *, drop=()):
        package = library[label]["package"]
        activity = library[label]["activity"]
        bundle = Path(tool("make", PROGRAM, record["instance"], package, activity, label))
        key = launchers.key(record["instance"], package, activity)
        check(bundle.parent.samefile(home / "Applications/Emulatte" / key),
              f"Unexpected path {bundle}")
        # Only the hosted build has the manager patch. A receipt names the process
        # that actually asked, so an ordinary successful launch cannot pass this check.
        tickets = [Path(f"{trace}.drop-{step}") for step in drop] if hosted else []
        for ticket in tickets:
            ticket.touch(exist_ok=False)
        if launch_services:
            pid = start(label, "--session", record["id"], bundle=bundle)
        else:
            pid = start(label, bundle / "Contents/MacOS/PlayerLauncher", "--session", record["id"])
        for ticket in tickets:
            receipt = Path(f"{ticket}.{pid}")
            wait(f"Manager dropped {ticket.name} for {label} pid {pid}", receipt.is_file)
            receipt.unlink()
        return "org.local.emulatte.launcher.h" + key

    if send_input:
        wait("Core Graphics allows posting. Initial pointer", lambda: tool("hid", "pointer"))
        accessibility_walk.walk(home, start, running, wait, tool, gone)

    # The development build has no bundled engine. Give a disposable copy
    # the two paths a packaged app uses to decide whether to show setup.
    app = home / "Emulatte.app"
    shutil.copytree(PROGRAM.parents[2], app, symlinks=True)
    (app / "Contents/Helpers").mkdir(exist_ok=True)
    (app / "Contents/Helpers/avo-vmm").touch()
    (app / "Contents/Resources/Renderer").mkdir()
    for configured in (False, True):
        if configured:
            env["EMULATTE_IMAGE_MANIFEST_URL"] = "https://example.invalid/manifest.json"
            env["EMULATTE_IMAGE_PUBLIC_KEY"] = tool("image-key")
        else:
            env.pop("EMULATTE_IMAGE_MANIFEST_URL", None)
            env.pop("EMULATTE_IMAGE_PUBLIC_KEY", None)
        manager = start("manager", app / "Contents/MacOS/Emulatte", "--wake")
        wait("Setup status item", lambda: inspect("manager") and tool("status", manager))
        tool("menu", manager, "Set Up Android…")
        heading = "Set up Android" if configured else "Choose Android system files"
        wait("Image setup", lambda: heading in texts("manager", presence=True)
             and "Choose Android Folder…" in (buttons := json.loads(tool("buttons", manager, presence=configured)))
             and ("Download Android" in buttons) == configured)
        quit("manager")
    del env["EMULATTE_IMAGE_MANIFEST_URL"], env["EMULATTE_IMAGE_PUBLIC_KEY"]

    # Two copies that start at the same moment agree on which one stays.
    twins = {name: start(name, PROGRAM, "--wake") for name in ("one", "two")}
    deadline = time.monotonic() + 20
    while not (left := [name for name in twins if running[name].poll() is not None]):
        check(time.monotonic() < deadline, "Two copies stayed open")
        time.sleep(0.1)
    check(len(left) == 1, "Both copies quit")
    gone(left[0], 5)
    stays, = set(twins) - set(left)
    wait("Status item of the copy that stays", lambda: tool("status", twins[stays]))
    tool("quit", twins[stays])
    gone(stays, 20)

    manager = start("manager", PROGRAM, "--wake", "-runtimeConfiguration", configuration(home),
                    "-pauseAfterLastApp", "YES")
    wait("Manager status item", lambda: inspect("manager") and tool("status", manager))
    # A fresh Android has only system apps, so the guide stays above the grid.
    extra = dict.fromkeys(("Apple", "Berry", "Date", "Kiwi", "Lemon", "Peach",
                           "Pear", "Quince", "Starfruit"), -1)
    grid = Path(str(trace) + ".grid")
    if send_input:
        grid.write_text(json.dumps(dict(extra, system=True)))
    tool("menu", manager, "Start Android")
    wait("Session published", session.exists)
    if send_input:
        grid.unlink()
    first_boot = events()[0]
    check(Path(first_boot["images"]).samefile(home / "images"), "First start missed the chosen images")
    check(not first_boot["returnFreeSpace"], "Unexpected --return-free-space on first start")
    check(not first_boot["allowLocalNetwork"], "Unexpected --allow-local-network on first start")
    tool("menu", manager, "Open Library")
    wait("Library opened", library_title)

    def library_menu(name):
        return set(json.loads(tool("bar", manager, name, presence=True)))

    edit = {"Undo", "Redo", "Cut", "Copy", "Paste", "Select All"}
    wait("Library Edit menu", lambda: edit | {"Find…"} <= library_menu("Edit"))
    app_commands = {"Open", "Get Info", "Show in Android Settings", "Force Stop…", "Uninstall…"}
    wait("Library app commands", lambda: app_commands <= library_menu("File"))
    android = {"Back", "Start Android", "Stop Android", "Pause Android", "Android Settings",
               "Show Android System", "Force Stop Android…", "Keep Android Ready", "Open at Login",
               "Rename Instance…", "Remove Instance…"}
    wait("Library Android menu", lambda: android <= library_menu("Android"))
    hosted = hosted_runner()
    if send_input:
        labels = ["Lime", "Plum", *extra]

        def first_library():
            window, = observations.windows(tool, manager)
            if window["count"] != 1 or observations.app_names(tool, manager) != set(labels):
                return None
            return tool("library-visible", manager, *labels)

        observations.observe(wait, "Get apps guide, sidebar and all tiles inside the library",
                             first_library, bool)
        check_grid(manager, labels, tool, wait)
        if hosted:
            app_info(driver, manager, tool, wait, texts, events, state)
            runtime_footers(home, manager, tool, wait, reads)
        refuse_list = Path(str(trace) + ".refuse-list")
        wait("Ready to test refresh", lambda: "Couldn’t refresh Applications" not in texts("manager"))
        refuse_list.touch()
        with observations.pressed(tool, "click", manager, "Refresh"):
            wait("Refresh error offers recovery and Not Now",
                 lambda: "Couldn’t refresh Applications" in texts("manager", presence=True)
                 and {"Show Android System", "Not Now"} <= set(json.loads(tool("buttons", manager, presence=True))))
        refuse_list.unlink()
        tool("dismiss-alert", manager, "Couldn’t refresh Applications", "Not Now")
    if hosted:
        check(json.loads(session.read_text())["manager"] == manager, "Wrong session owner")
        from input_smoke import Guest
        first_guest = Guest(Path(first_boot["runtime"]), timeout=30)
        installer.review(manager, tool, wait, texts, first_guest)
    record = json.loads(session.read_text())
    library = {app["label"]: app for app in next(e["apps"] for e in events() if "apps" in e)}
    open_app("Lime")
    wait("Lime opened before mute", lambda: any(e.get("launched") == "Lime" for e in events()))

    def window_mute_title(label, title):
        return title in json.loads(tool("bar", running[label].pid, "Window", presence=True))

    wait("Lime offers mute", lambda: window_mute_title("Lime", "Mute Android"))
    wait("Menu bar offers mute", lambda: "Mute Android" in items())
    tool("menu", manager, "Mute Android")
    wait("Engine muted", lambda: any(e.get("outputMuted") is True for e in events())
         and "output-mute on" in commands())
    wait("Lime offers unmute", lambda: window_mute_title("Lime", "Unmute Android"))
    quit("Lime")
    observations.select_page(wait, tool, manager, "Android Runtime")

    def runtime_mute(expected):
        observations.observe(wait, f"Android Runtime mute {expected}",
                             lambda: tool("toggle-state", manager, "androidMuted"),
                             lambda value: value == str(int(expected)))

    runtime_mute(True)
    wait("Library offers unmute", lambda: "Unmute Android" in library_menu("Android"))
    Path(str(trace) + ".refuse-output").touch()
    tool("menu", manager, "Unmute Android")
    wait("Unmute refused", lambda: any(e.get("refusedOutput") == "output-mute off" for e in events()))
    warning = "Android Runtime needs attention"
    wait("Sound error", lambda: warning in texts("manager", presence=True)
         and "OK" in json.loads(tool("buttons", manager, presence=True)))
    tool("dismiss-alert", manager, warning, "OK")
    wait("Sound error closed", lambda: warning not in texts("manager"))
    runtime_mute(True)
    wait("Menu still offers unmute", lambda: "Unmute Android" in items())

    # The engine accepts this change, then disconnects before replying.
    cursor = len(events())
    Path(str(trace) + ".drop-output").touch()
    tool("menu", manager, "Unmute Android")
    wait("Lost reply followed by a level query",
         lambda: observations.since(events, cursor, lambda e: e.get("droppedOutput") == "output-mute off")
         and observations.since(events, cursor, lambda e: e.get("command") == "output-level"))
    runtime_mute(False)
    wait("Library offers mute again", lambda: "Mute Android" in library_menu("Android"))
    observations.select_page(wait, tool, manager, "Sharing")
    observations.observe(
        wait, "Sharing explains how to choose accessibility access", lambda: texts("manager", presence=True),
        lambda shown: "Turn on VoiceOver or Switch Control to choose whether to share Android text and controls."
        in shown)
    instance_note = Path(first_boot["instance"]) / "Instance.json"
    wait("Local network access starts off", lambda: tool("toggle-state", manager, "allowLocalNetwork") == "0")
    check(tool("toggle", manager, "allowLocalNetwork"), "Missing network switch")
    wait("Local network access saved",
         lambda: tool("toggle-state", manager, "allowLocalNetwork") == "1"
         and json.loads(instance_note.read_text())["settings"].get("features", {}).get("allowLocalNetwork"))
    interrupted = None
    if hosted and send_input:
        import file_transfer_walk
        interrupted = file_transfer_walk.walk(driver, manager, tool, wait, events, first_guest, env, reads)
    wait("Menu offers mute again", lambda: "Mute Android" in items())
    Path(str(trace) + ".hold-output").touch()
    tool("menu", manager, "Mute Android")
    wait("Mute awaiting reply", lambda: any(e.get("heldOutput") == "output-mute on" for e in events()))
    wait("Both menus offer unmute before the reply",
         lambda: "Unmute Android" in items() and "Unmute Android" in library_menu("Android"))
    tool("menu", manager, "Stop Android")
    if interrupted:
        wait("Stop question during a copy", lambda: tool("alert-ready", manager, "Stop Android", "Stop Android?"))
        with observations.pressed(tool, "press", manager, "Stop Android", "Stop Android?"):
            message = f"Android disconnected. Check whether “{interrupted.name}” was saved on this Mac."
            wait("Stopped transfer explained", lambda: message in texts("manager", presence=True))
        file_transfer_walk.contents(interrupted)
    wait("Android stopped", lambda: not session.exists() and "Start Android" in items())
    if not interrupted:
        close_library()
    # Keep the window checks and their command counts on the second boot.
    trace.rename(output / "first-boot.jsonl")
    # The keyboard walk needs two rows separated by a category heading.
    games = {"Apple": 0, "Berry": 0} if send_input else {}
    if games:
        grid.write_text(json.dumps(games))
    tool("menu", manager, "Start Android")
    wait("Session published after restart", session.exists)
    if games:
        grid.unlink()
    if interrupted:
        wait("Files ready without the previous transfer",
             lambda: tool("enabled-button", manager, "Receive a File…")
             and not any(interrupted.name in line for line in texts("manager")))
        close_library()
    wait("Android started muted", lambda: events() and events()[0].get("outputMuted") is True)
    wait("Menu bar offers unmute after restart",
         lambda: "output-level" in commands() and "Unmute Android" in items())
    second_boot = events()[0]
    check(second_boot["instance"] == first_boot["instance"], "Restart changed instances")
    check(second_boot["images"] == second_boot["runtime"], "Restart could reinstall from saved images")
    check(second_boot["allowLocalNetwork"], "Missing --allow-local-network after restart")
    record = json.loads(session.read_text())
    check(record["manager"] == manager, "Wrong session owner")
    version, = session.parent.glob("Instances/*/EngineVersion.txt")
    check(version.read_text() == "avo-vmm 0.1.0 release", "Missing engine identity")
    # The engine keeps the key that the instance was made with, and says so in `state`.
    line = subprocess.check_output([HERE / "avo-vmm", "state", "--instance", version.parent],
                                   text=True, timeout=30)
    check(f"boot=green key={hashlib.sha256(b'smoke public key').hexdigest()} " in line, line)
    check("state=confirmed " in line and " label=- " in line, line)
    note = json.loads(version.with_name("Instance.json").read_text())
    # Images from a folder someone chose have no release for the app to note.
    check(note["name"] == "Android" and "release" not in note, note)
    check(not version.with_name("BootState.json").exists(), "The app kept a boot record of its own")
    apps = next(event["apps"] for event in events() if "apps" in event)
    library = {app["label"]: app for app in apps}
    check(set(library) == {"Lime", "Plum", *games}, library)
    check(all(library[label].get("category") == category for label, category in games.items()), library)
    engine = events()[0]["pid"]
    exits = stack.enter_context(closing(select.kqueue()))
    # Darwin sys/event.h defines NOTE_EXITSTATUS, which Python does not export.
    watch = select.kevent(engine, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD,
                          fflags=select.KQ_NOTE_EXIT | 0x04000000)
    exits.control([watch], 0)
    if hosted or send_input:
        from input_smoke import Guest, exercise_input, install_profile
        simulator = Guest(Path(events()[0]["runtime"]), timeout=30)
    if send_input:
        profile = install_profile(session.parent / "Controls", library["Plum"]["package"])
    bundles = {}
    for label, step in (("Lime", "link"), ("Plum", "panel")):
        bundles[label] = open_app(label, launch_services=label == "Plum", drop=(step,))
        wait(f"{label} opened", lambda: any(e.get("launched") == label for e in events())
             and visible(label, inspect(label)[0]))

    def cascaded(rows):
        if not all(visible(label, row) for label, row in zip(bundles, rows)):
            return False
        first, second = (row["corner"] for row in rows)
        return all(24 <= b - a <= 32 for a, b in zip(first, second))

    observations.observe(wait, "Launchers cascaded", lambda: inspect(*bundles), cascaded)
    # Separate them so Metal can present both rings.
    places = {"Lime": [40, 70], "Plum": [490, 70]}
    for label, place in places.items():
        tool("place", running[label].pid, *place)
    first_launches = [e for e in events() if "launched" in e]
    launches = {e["launched"]: e for e in first_launches}
    check(len({e["port"] for e in launches.values()}) == 2, "Launchers shared a display")
    if hosted:
        labels = [e["launched"] for e in first_launches]
        check(labels == ["Lime", "Plum"], f"Expected one launch per app after retries, got {labels}")
        for label, launch in launches.items():
            check_lease(session, launch["port"], f"{record['id']}:{running[label].pid}")
    dropped = wait("First stream dropped", lambda: next(
        ((i, e["dropped"]) for i, e in enumerate(events()) if "dropped" in e), None))
    for label, launch in launches.items():
        port = launch["port"]
        cursor = dropped[0] + 1 if dropped[1] == f"subscribe {port}" else 0
        wait(f"Accepted subscription for {label}", lambda: subscribed(port, cursor))
        presented(label)
    wait("Manager subscribed without frames", lambda: "subscribe none" in commands())
    check("subscribe" not in commands(), commands())

    wait("Both windows show mute after restart",
         lambda: all(window_mute_title(label, "Unmute Android") for label in bundles))
    tool("menu", manager, "Unmute Android")
    wait("Engine unmuted", lambda: "output-mute off" in commands()
         and any(e.get("outputMuted") is False for e in events()))
    wait("Both windows show sound is back",
         lambda: all(window_mute_title(label, "Mute Android") for label in bundles))

    def positioned(rows):
        for label, row in zip(bundles, rows):
            if not healthy(label, row) or row["corner"] != places[label]:
                return False
            guest = launches[label]
            width, height = row["frame"]
            title_height = (height - guest["height"]) / row["scale"]
            if width != guest["width"] or not 20 <= title_height <= 40:
                return False
        return True

    rows = observations.observe(wait, "On screen", lambda: inspect(*bundles), positioned)
    check(rows[0]["pid"] != rows[1]["pid"], "Expected two live launchers")
    for label, row in zip(bundles, rows):
        capture(row["window"], output / f"{label}.png")

    controls = {"Edit Game Controls\u2026", "Place Game Controls…", "Snap to Controls",
                "Align Controls", "Enable Game Controls", "Shake"}
    captures = {"Save Screenshot", "Copy Screenshot", "Start Recording",
                "Capture off to protect private content"}
    for label in bundles:
        def menu(name, required, forbidden=()):
            observations.observe(wait, f"{label} {name} menu",
                                 lambda: set(json.loads(tool("bar", running[label].pid, name,
                                                             presence=not forbidden))),
                                 lambda titles: required <= titles and titles.isdisjoint(forbidden))

        menu("Edit", edit | {"Delete"}, {"Find…"})
        menu("application", {"Settings…", "Services"})
        menu("Android", {"Back"})
        menu("View", {"Show Frame Rates", "Size"})
        menu("Window", {"Bring All to Front", "Rotate", "Always on Top"})
        menu("Help", {"Get Apps"})
        menu("Game", controls, {"Show Frame Rates"})
        menu("File", {"Reopen App", "Save"}, captures | {"Back"})

    port = launches["Plum"]["port"]
    if send_input:
        simulator.call("test.hold", port=port, firstFrame=True)
    before_resize = len(events())
    delta = (96, -80)
    tool("resize", running["Plum"].pid, *delta)
    dx, dy = (int(change * rows[1]["scale"]) for change in delta)
    width = launches["Plum"]["width"] + dx
    height = launches["Plum"]["height"] + dy
    final = f"display {port} {width} {height} 60"
    turns = []
    old_width, old_height = rows[1]["frame"]

    def resize_complete():
        if not observations.since(events, before_resize, lambda e: e.get("command") == final):
            return None
        row, = inspect("Plum")
        if visible("Plum", row, rows[1]) and row["frame"] == [old_width + dx, old_height + dy]:
            return row

    resized = wait("Final display and window size", resize_complete)
    if send_input:
        start("input", driver, "hid", "events", stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        with running["input"].stdin, running["input"].stdout:
            exercise_input(tool, wait, events, texts, running, simulator, launches["Plum"],
                           resized, width, height, profile, output)
        gone("input", 30)
    if hosted:
        # The simulator replaced the display on the resized port. Reopen must
        # use the one now on Plum's port, not the ID from the first launch.
        displays = simulator.call("displays")["displays"]
        current, = (d for d in displays if d["port"] == port)
        check(current["id"] != launches["Plum"]["id"], "Plum still has its original display")
        owner = f"{record['id']}:{resized['pid']}"
        check_lease(session, port, owner)
        check(resized["copies"] == resized["count"] == 1, resized)
        def reopen():
            # The helper records the trace length immediately before pressing the menu item.
            offset = int(tool("reopen", resized["pid"], bundles["Plum"], trace))
            return len(trace.read_bytes()[:offset].splitlines())

        # An app update can remove this activity. The window must survive a
        # refusal and wait for the person to retry on the same display.
        refuse_launch = Path(str(trace) + ".refuse-launch")
        refuse_launch.touch()
        refused_at = reopen()
        check(not any(e.get("request") == "launch" for e in events()[before_resize:refused_at]),
              "An app launched before the menu item was pressed")
        warning = "Cannot reopen Plum"

        def retry_advice():
            # A partial scan can miss a separate instruction to restart Android.
            shown = texts("Plum")
            if warning not in shown or any("restart" in text.casefold() for text in shown):
                return False
            return any("File > Reopen App" in text and "Applications" in text and "Refresh" in text
                       for text in shown)

        wait("Reopen explains how to refresh the app list", retry_advice)
        check_lease(session, port, owner)
        tool("dismiss-alert", resized["pid"], warning, "OK")
        wait("Plum can reopen again",
             lambda: observations.command_state(tool, resized["pid"], "File", "Reopen App") == "enabled off")
        refuse_launch.unlink()
        reopen_start = reopen()
        refused = events()[refused_at:reopen_start]
        check(sum(e.get("request") == "launch" for e in refused) == 1
              and not any("launched" in e for e in refused), "Expected one refused reopen")
        plum = library["Plum"]
        target = dict(package=plum["package"], activity=plum["activity"], display=current["id"])
        targets = [e["refusedLaunch"] for e in refused if "refusedLaunch" in e]
        check(targets == [target], f"Expected one refused reopen of {target}, got {targets}")
        launch, = wait("File > Reopen App launched Plum",
                       lambda: [e for e in events()[reopen_start:] if "launched" in e])
        check(launch["launched"] == "Plum" and launch["port"] == port
              and launch["id"] == current["id"]
              and (launch["width"], launch["height"]) == (width, height), (current, launch))
        wait("Plum finished reopening",
             lambda: inspect("Plum") == [resized] and healthy("Plum", resized)
             and observations.command_state(tool, resized["pid"], "File", "Reopen App") == "enabled off")
        check_lease(session, port, owner)
        check_on_top(False)
        tool("command", resized["pid"], "Window", "Always on Top")
        check_on_top(True)

        pid = resized["pid"]
        snapshot = session.parent / f"Window-{bundles['Plum']}.json"
        bar = resized["frame"][1] - height
        landscape = f"display {port} {height} {width} 60"

        def ready_to_rotate():
            return tool("command-state", pid, "Window", "Rotate") == "enabled off"

        def rotate(*expected):
            wait("Rotate is available", ready_to_rotate)
            start = len(commands())
            tool("command", pid, "Window", "Rotate")
            for command in expected:
                wait(command, lambda: command in commands()[start:])
            turns.extend(expected)

        def placed(w, h, locked, corner=None):
            row, = inspect("Plum")
            size = [w, h + bar]
            if corner is not None and row.get("corner") != corner:
                return False
            if row.get("frame") != size or not snapshot.exists():
                return False
            saved = json.loads(snapshot.read_text())
            scale = row["scale"]
            aspect = [w / scale, h / scale] if locked else None
            return (saved["frame"][1] == [value / scale for value in size]
                    and saved.get("lockedAspect") == aspect and saved["alwaysOnTop"])

        # Hold the previous picture after the engine receives the new mode.
        simulator.call("test.hold", port=port)
        rotate(landscape)
        wait("Rotate disabled while the old picture is held",
             lambda: tool("command-state", pid, "Window", "Rotate") == "disabled off")
        simulator.call("test.resize")
        wait("Plum saved landscape", lambda: placed(height, width, False))
        wait("Landscape is drawn", ready_to_rotate)
        tool("command", pid, "Window", "Lock Aspect Ratio")
        wait("Landscape aspect locked", lambda: placed(height, width, True)
             and observations.command_state(tool, pid, "Window", "Lock Aspect Ratio") == "enabled on")
        rotate(final)
        wait("Plum saved portrait and turned its lock", lambda: placed(width, height, True))

        # Android can insist on portrait. Expect exactly one correction.
        def display():
            return next((d for d in simulator.call("displays")["displays"] if d["port"] == port), None)

        wait("Portrait is drawn", ready_to_rotate)
        portrait = wait("Current portrait display", display)
        simulator.call("test.portrait", port=port)
        rotate(landscape, final)
        observations.observe(wait, "Corrected portrait drawn with its lock", display,
                             lambda d: d["id"] != portrait["id"] and (d["width"], d["height"]) == (width, height)
                             and placed(width, height, True) and ready_to_rotate(), before=portrait)
        simulator.call("test.portrait")
        tool("command", pid, "Window", "Lock Aspect Ratio")
        wait("Plum restored its unlocked placement",
             lambda: placed(width, height, False, corner=places["Plum"]))

    # Restoring starts a new frame stream. The old picture stays visible but
    # cannot take touches until a new frame has been presented.
    def release_since(port, cursor):
        return observations.subscription(events(), port, cursor, active=False)

    def restore(hide, show):
        pid = running["Plum"].pid
        cursor = len(events())
        tool(hide, pid)
        wait(f"{hide} released Plum's stream",
             lambda: inspect("Plum")[0]["count"] == 0 and release_since(port, cursor))
        cursor = len(events())
        tool(show, pid)
        wait(f"{show} restored Plum's stream",
             lambda: subscribed(port, cursor) and healthy("Plum", row := inspect("Plum")[0])
             and (not hosted or row["floating"]))
        presented("Plum")

    restore("minimize", "restore")
    if hosted:
        restore("hide", "unhide")

    def change_phase(action, command, expected):
        cursor = len(events())
        tool("menu", manager, action)
        wait(action, lambda: observations.since(events, cursor, lambda e: e.get("command") == command)
             and expected in items())

    gate = Path(f"{trace}.hold-pause")
    cursor = len(events())
    try:
        with gate.open("x") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            tool("menu", manager, "Pause Android")
            wait("Pause is still pending", lambda: observations.since(
                events, cursor, lambda e: e.get("holdingPause")) and "Resume Android" in items())
            tool("menu", manager, "Resume Android")
    finally:
        gate.unlink(missing_ok=True)
    wait("Resume survived the pending pause", lambda: observations.since(
        events, cursor, lambda e: e.get("command") == "resume") and "Pause Android" in items())
    for label in bundles:
        presented(label)
    capture(resized["window"], output / "resized.png")
    # An engine that takes each connection and drops it again must not leave a window mute.
    refuse = Path(f"{trace}.refuse")
    refuse.touch()
    for label in bundles:
        wait(f"{label} reported its lost stream",
             lambda: any("trying again" in text for text in texts(label, presence=True)))
    cursor = len(events())
    refuse.unlink()
    for label in bundles:
        wait(f"{label} recovered by itself", lambda: subscribed(launches[label]["port"], cursor)
             and healthy(label, inspect(label)[0]))
    quit("Plum")
    if hosted:
        # Count through close so a delayed automatic retry cannot pass the wait.
        attempts = sum(e.get("request") == "launch" for e in events()[reopen_start:])
        check(attempts == 1, f"Expected one manual retry, got {attempts}")
    if send_input:
        profile.unlink()
        profile.parent.rmdir()
    off = f"display {port} off"
    # Plum's launcher switches its display off as it closes. The manager does it once more
    # when the launcher's link ends, and the engine takes that as no change.
    wait("Plum's display was switched off twice", lambda: commands().count(off) == 2)
    changes = [line for line in commands() if line.startswith(f"display {port} ")]
    check(changes[1:] == [final, *turns, off, off], changes)
    wait("Lime stayed open and running",
         lambda: commands().count("pause") == 1 and inspect("Lime") == rows[:1])
    quit("Lime")
    wait("Last close paused Android", lambda: commands().count("pause") == 2)
    offs = [off, f"display {launches['Lime']['port']} off"]
    wait("Both displays were switched off twice",
         lambda: all(commands().count(line) == 2 for line in offs))
    lifecycle = [line for line in commands() if line in ("pause", "resume")
                 or (line.startswith("display ") and line.endswith(" off"))]
    # Each display goes off twice, by its launcher and then by the manager. The order of the
    # launchers' own commands is what this checks, so only the first of each pair counts.
    first = [line for number, line in enumerate(lifecycle)
             if line not in offs or line not in lifecycle[:number]]
    check(first == ["pause", "resume", *offs, "pause"],
          f"Unexpected display shutdown order {lifecycle}")
    check(json.loads(session.read_text()) == record, "Manager lost the paused session")

    def surface_commands():
        return [line for line in commands() if line.startswith("surface-")]

    # The engine has not listed surface frames so far, and no window may ask for them.
    check(not surface_commands(), surface_commands())
    # The frame rate readout is off unless someone switches it on, and so far only windows ran.
    check("stats" not in commands(), "A window asked for the engine's counters unasked")
    (output / "offer-surfaces").touch()
    open_app("Lime")
    wait("Reopening resumed Android", lambda: commands().count("resume") == 2)
    wait("Lime relaunched", lambda: sum(e.get("launched") == "Lime" for e in events()) == 2)
    again = [e for e in events() if e.get("launched") == "Lime"][-1]
    enable = f"surface-enable 1 {again['port']} {record['id']}"
    wait("Window asked for surface frames", lambda: enable in commands())
    presented("Lime")
    tool("quit", running["Lime"].pid)  # As from the Dock, with the window still open.
    gone("Lime", LAUNCHER_EXIT)
    # Once, for its own display and this session. No pool came, so the ring carried the frames.
    check(surface_commands() == [enable], surface_commands())
    wait("Second idle pause", lambda: commands().count("pause") == 3)
    # With the library open, Android must outlast the ten second grace period.
    tool("menu", manager, "Keep Android Ready")
    wait("Keep Android Ready is checked",
         lambda: {"✓ Keep Android Ready", "Open at Login", "Settings…", "About Emulatte"} <= items())
    # A second copy hands over to the first. For a launcher it only gets out of the way.
    start("second", PROGRAM, "--wake")
    gone("second", 20)
    check(wait("Manager state after wake", state) == ([], False), "A launcher's copy opened a window")
    start("second", PROGRAM)
    gone("second", 20)
    wait("Library opened for a second copy", lambda: library_title() and "Resume Android" in items())
    check(json.loads(session.read_text()) == record, "A second copy disturbed the session")
    change_phase("Resume Android", "resume", "Pause Android")
    wait("Resumed from the menu", lambda: commands().count("resume") == 3)
    if hosted:
        # With the library open the engine stays awake even when the launcher exits.
        # A third try would succeed, since both drop requests have been consumed.
        cursor = len(events())
        open_app("Lime", drop=("link", "second-link"))
        wait("Lime stopped after two lost requests",
             lambda: "Cannot open Lime" in texts("Lime", presence=True))
        with observations.pressed(tool, "press", running["Lime"].pid, "OK"):
            gone("Lime", LAUNCHER_EXIT)
        check(not any("launched" in e for e in events()[cursor:]), "A failed launcher opened an app")
        check(json.loads(session.read_text()) == record, "Two lost requests ended the session")
    open_app("Lime")
    wait("Lime opened over the library",
         lambda: sum(e.get("launched") == "Lime" for e in events()) == 3)
    presented("Lime")
    quit("Lime")
    # Observe the whole grace period starting when the last launcher has exited.
    until = time.monotonic() + 13

    def stayed_running():
        check(commands().count("pause") == 3, "Android paused under an open library")
        check(library_title(), "Library closed during the grace period")
        return time.monotonic() >= until

    wait("Open library kept Android running for 13 seconds", stayed_running)
    close_library()
    wait("Closing the library paused Android", lambda: commands().count("pause") == 4)
    # Android System needs the menu bar and the Dock icon, with or without the library.
    wait("Manager returned to the background", lambda: state() == ([], False))
    tool("menu", manager, "Show Android System")
    wait("Android System opened alone", lambda: state() == ([system], True))
    observations.observe(wait, "Android System Window menu",
                         lambda: set(json.loads(tool("bar", manager, "Window"))),
                         lambda menu: "Application Library" in menu
                         and menu.isdisjoint({"Always on Top", "Rotate"}))
    observations.observe(wait, "Android System View menu",
                         lambda: set(json.loads(tool("bar", manager, "View"))),
                         lambda menu: "Actual Size" in menu and "Size" not in menu)
    # The manager's own window shows display 0 and asks like any other.
    wait("Android System asked for surface frames",
         lambda: f"surface-enable 1 0 {record['id']}" in commands())
    tool("menu", manager, "Open Library")
    close_library(with_system=True)
    # Read the saved frames before reopening can overwrite them. Keep the two
    # driver calls out of the interval between the pause and the wake requests.
    saved = wait("Placements before reopening", lambda: {
        label: tool("placement", bundle, library[label]["package"], library[label]["activity"])
        for label, bundle in bundles.items()
    })
    tool("close", manager, system)
    wait("Android System closed", lambda: state() == ([], False))
    wait("Closing Android System paused Android", lambda: commands().count("pause") == 5)
    before_open = events()
    for label in ("Lime", "Plum"):
        open_app(label, launch_services=label == "Plum")

    def since_reopen():
        return events()[len(before_open):]

    reopened = wait("Both apps opened again", lambda: observations.reopened_windows(since_reopen()))
    windows = {}

    def restored():
        windows.update(zip(places, inspect(*places)))
        for (label, row), old in zip(windows.items(), rows):
            if not visible(label, row) or row["corner"] != places[label] or row["pid"] == old["pid"]:
                return False
        return not hosted or windows["Plum"]["frame"] == resized["frame"]

    try:
        wait("Both windows restored their placements", restored)
    except TimeoutError:
        corners = {label: row.get("corner") for label, row in windows.items()}
        history = events()
        raise RuntimeError(
            f"Windows forgot their places. Expected corners {places}, actual {corners}.\n"
            f"Expected Plum frame {resized['frame']}, reopened windows {windows}.\n"
            f"Saved AppKit frames before reopening {saved}.\n"
            f"engine.jsonl\n{window_history(history, len(before_open))}")
    if hosted:
        plum = reopened["Plum"]
        check((plum["width"], plum["height"]) == (width, height), (plum, width, height))
        pid = running["Plum"].pid
        check(pid != resized["pid"], "Plum did not relaunch")
        check_on_top(True)
        preset = [driver, "preset", str(pid)]
        hint = "Dimmed sizes don't fit this screen or the locked aspect ratio."

        def sizes():
            states = json.loads(subprocess.check_output(preset, env=env))
            print("View > Size", states)
            return states

        def full_screen_sizes():
            states = sizes()
            return (len(states) == 7 and hint in states
                    and all(value.startswith("disabled ") for value in states.values()))

        def change_space(entering):
            mode = "on" if entering else "off"
            cursor = len(since_reopen())
            tool("full-screen", pid, mode)

            def changed():
                if tool("full-screen-state", pid) != mode:
                    return False
                displays = simulator.call("displays")["displays"]
                return observations.space_transition(since_reopen(), cursor, reopened, displays,
                                                      entering=entering)

            wait("Plum entered full screen" if entering else "Plum left full screen", changed)
            presented("Plum", window=windows["Plum"], full_screen=entering)

        change_space(True)
        wait("Always on Top disabled and checked in full screen",
             lambda: tool("command-state", pid, "Window", "Always on Top") == "disabled on")
        wait("Rotate disabled in full screen",
             lambda: tool("command-state", pid, "Window", "Rotate") == "disabled off")
        wait("Size opens with its presets disabled in full screen", full_screen_sizes)
        change_space(False)
        check_on_top(True)
        tool("command", pid, "Window", "Always on Top")
        check_on_top(False)

        # The hosted desktop fits Small Tablet but not the wider Tablet.
        phone = "Small Phone (360 × 640)"
        small_tablet = "Small Tablet (960 × 600)"
        scale = windows["Plum"]["scale"]
        w, h = round(360 * scale), round(640 * scale)
        prefix = f"display {plum['port']} "
        title_pixels = windows["Plum"]["frame"][1] - plum["height"]
        start_mode = len(commands())
        subprocess.run([*preset, phone], check=True, env=env)

        def preset_applied():
            row, = inspect("Plum")
            latest = next((line for line in reversed(commands()[start_mode:])
                           if line.startswith(prefix)), None)
            return (visible("Plum", row, windows["Plum"]) and row["frame"] == [w, h + title_pixels]
                    and latest == f"{prefix}{w} {h} 60")

        def checked_size(locked):
            states = sizes()
            return (states.get(hint) == "disabled off" and states.get(phone) == "enabled on"
                    and states.get("Tablet (1280 × 800)") == "disabled off"
                    and states.get(small_tablet) == ("disabled off" if locked else "enabled off"))

        wait("Plum's frame and latest mode match Small Phone", preset_applied)
        wait("Small Phone checked and oversized Tablet dimmed", lambda: checked_size(False))
        tool("command", pid, "Window", "Lock Aspect Ratio")
        wait("Phone aspect lock dims Small Tablet", lambda: checked_size(True))
        tool("command", pid, "Window", "Lock Aspect Ratio")
        wait("Small Tablet available again", lambda: checked_size(False))

    # Cover Lime with Android System, which is opaque and made larger than it.
    def look(name):
        path = output / f"{name}.png"
        capture(lime["window"], path)
        if path.exists():
            return wait(f"Colour when {name}", lambda: json.loads(tool("colour", path)))

    port = reopened["Lime"]["port"]
    wait("Lime has an active stream", lambda: subscribed(port, len(before_open)))
    presented("Lime")
    lime = windows["Lime"]
    before = look("uncovered")
    check(before is None or any(before), "Lime has a black picture")
    covered = len(events())
    tool("menu", manager, "Show Android System")
    wait("Android System opened", lambda: state() == ([system], True))
    tool("resize", manager, 80, 60)
    tool("place", manager, 10, 40)

    def obscured():
        cover, beneath = inspect("manager", "Lime")
        if (cover.get("title") != system or cover.get("corner") != [10, 40]
                or beneath != lime or not release_since(port, covered)):
            return False
        scale = cover["scale"]
        return all(start <= edge and start + size / scale >= edge + extent / scale
                   for start, size, edge, extent in zip(cover["corner"], cover["frame"],
                                                        lime["corner"], lime["frame"]))

    wait("Android System covered Lime and released its stream", obscured)
    wait("Lime retained its picture", lambda: healthy("Lime", lime))
    during = look("covered")
    print("Covered window", before, during)
    check(during == before, "A covered window lost its picture")
    cursor = len(events())
    tool("close", manager, system)
    wait("Uncovered Lime subscribed again",
         lambda: state() == ([], False) and subscribed(port, cursor))
    presented("Lime")
    check(look("uncovered again") == before, "An uncovered window has no picture")
    if hosted:
        # Measure inside the launcher. Menu tracking, AX reads and Space
        # animations can take much longer than the actual input outage.
        print("Input gaps from visible loss of coordinates to first presentation.")
        print("The first editor close and first Plum resize include simulator holds.")
        gaps = subprocess.check_output([
            "/usr/bin/log", "show", "--start", walk_start, "--style", "compact",
            "--predicate", 'subsystem == "org.local.emulatte" AND category == "InputWait"'
        ], text=True)
        print(gaps)
        samples = re.findall(r"Input gap (\w+) ([0-9.]+) ms shown ([01]) rejected ([01])", gaps)
        if send_input:
            check(any(rejected == "1" and shown == "1" for _, _, shown, rejected in samples),
                  "Plum did not report the ignored click")
        for reason, duration, shown, rejected in samples:
            if rejected == "0" and float(duration) < 500:
                check(shown == "0", f"Short {reason} gap flashed at {duration} ms")
        print("Short gaps checked", sum(float(ms) < 500 and r == "0" for _, ms, _, r in samples))
    # This one never gets a window. Its alert must not keep it alive either.
    library["Fig"] = dict(package="local.emulatte.fig", activity="local.emulatte.fig.Main")
    open_app("Fig")
    wait("Fig reported its error", lambda: "Cannot open Fig" in texts("Fig", presence=True))
    # Quitting with windows open must take every launcher along.
    tool("quit", manager)
    try:
        with observations.pressed(tool, "press", manager, "Quit Emulatte"):
            gone("manager", 20)
    except subprocess.CalledProcessError:
        sample("manager", manager)
        raise
    for label in ("Lime", "Plum", "Fig"):
        gone(label, LAUNCHER_EXIT)
    status, = exits.control(None, 1, 5)
    check(status.data == 0, f"Engine exit status {status.data}")
    history = events()
    check(not session.exists() and {"request": "shutdown"} in history and history[-1].get("stopped"),
          "Managed shutdown did not finish")
    attempts = [e for e in history if "attempt" in e]
    check(not attempts, f"Space confirmed a destructive action: {attempts}")
    check(not (session.parent / "Controls").exists(), "An app without game controls saved a profile")
    # VoiceOver and Switch Control are off here, so nothing may ask Android for its screen contents.
    # This engine does not list motion, and nobody tilted or shook anything.
    check(not [line for line in commands() if line.startswith("motion")], "A window sent motion")
    mirrored = [e["request"] for e in history if str(e.get("request", "")).startswith("a11y.")]
    check(not mirrored, f"Accessibility requests with VoiceOver off: {mirrored}")

    check(not running, f"Still running after shutdown: {list(running)}")
    if hosted and os.environ.get("EMULATTE_SMOKE_REMOVE_DATA") == "1":
        import removal_walk

        # Removal clears the runner's real preferences even with a temporary home.
        verify_marker = None
        with removal_check(failures, "Runner preferences setup"):
            verify_marker = runner_preference(driver, cleanup, failures)
        disposable = home / "removal"
        temporary = disposable / "tmp"
        temporary.mkdir(parents=True, mode=0o700)
        env.update(HOME=str(disposable), CFFIXED_USER_HOME=str(disposable), TMPDIR=str(temporary))
        support = disposable / "Library/Application Support/Emulatte"
        cache = disposable / "Library/Caches/org.local.emulatte/GPU"
        cache.mkdir(parents=True)
        (cache / "pipeline").write_bytes(b"smoke")
        runtime = None
        with removal_check(failures, "Runtime setup"):
            runtime = seed_runtime(tool, temporary, first_boot["runtime"], stack, failures)
        preferences = disposable / "Library/Preferences/org.local.emulatte.plist"
        preferences.parent.mkdir()
        preferences.write_bytes(plistlib.dumps({"removalTest": True}))
        # A new instance has a record before its first boot creates disks.
        identifier = str(uuid4()).upper()
        support.mkdir(parents=True, mode=0o700)
        instances = support / "Instances"
        instances.mkdir(mode=0o700)
        instance = instances / identifier
        instance.mkdir(mode=0o700)
        recovered = support / "Recovered Settings"
        recovered.mkdir(mode=0o700)
        backup = recovered / ("runtimeConfiguration-" + "a" * 64 + ".json")
        backup.write_bytes(b"{")
        backup.chmod(0o600)
        record = dict(format=1, id=identifier, name="Removal test",
                      created="2026-01-01T00:00:00Z", settings={})
        (instance / "Instance.json").write_text(json.dumps(record))
        manager = start("manager", PROGRAM, "--wake", "-runtimeConfiguration", configuration(disposable))
        wait("Removal manager started in its own home",
             lambda: (support / "Launchers.lock").is_file() and tool("status", manager))
        tool("menu", manager, "Open Library")
        # Open Library switches the new manager from accessory to regular.
        # Focus stands in for a click in the library. This does not test whether Open Library activates the app.
        wait("Removal library opened", lambda: state()[1] and inspect("manager")[0]["count"] == 1)
        tool("hid", "focus", manager)
        wait("Removal library has focus", lambda: tool("hid", "focused", manager) == "yes")
        tool("command", manager, "Emulatte", "Remove All Emulatte Data…")
        wait("Ready to remove test data", lambda: "Remove Emulatte data?" in (shown := texts("manager"))
             and "Emulatte removed the selected data" not in shown)
        removal_walk.walk(manager, tool, wait, trace, events, instance)

        def report():
            labels = texts("manager")
            if any(t in labels for t in ("Some items remain", "The list changed. Review it again.")):
                raise RuntimeError(f"Unexpected removal question or report: {labels}")
            return "Emulatte removed the selected data" in labels

        with observations.pressed(tool, "click", manager, "Remove Data"):
            wait("Removed test data", report)
        with observations.pressed(tool, "open-dialog", manager, "Quit Emulatte"):
            gone("manager", 20)
        if verify_marker:
            with removal_check(failures, "Runner preferences after quit"):
                verify_marker()
                print("Runner preferences marker gone after quit")
        for path in (instance, preferences, runtime, backup, recovered):
            if path is not None:
                with removal_check(failures, "Removal"):
                    check(not path.exists() and not path.is_symlink(), f"Removal left {path}")
        with removal_check(failures, "After quit"):
            check_removed(disposable, runtime)
        return verify_marker


def runner_preference(driver, stack, failures):
    # Ask the service directly. Its writes to disk can lag behind the app.
    account = Path(pwd.getpwuid(os.getuid()).pw_dir)
    real_env = dict(os.environ, HOME=str(account))
    real_env.pop("CFFIXED_USER_HOME", None)
    domain = "org.local.emulatte"
    marker = "removalSmoke" + uuid4().hex
    value = uuid4().hex
    with removal_check(failures, "Runner preferences snapshot"):
        snapshot = preference_snapshot(account / f"Library/Preferences/{domain}.plist")
        print("Runner preferences before marker", snapshot)

    def defaults(action, *args):
        return subprocess.run(["/usr/bin/defaults", action, domain, marker, *args],
                              env=real_env, capture_output=True, text=True, timeout=30)

    def present():
        state = observations.invoke(driver, real_env, "removal-marker", marker, value)
        check(state in ("value present", "key absent"), f"Unexpected marker response {state!r}")
        return state == "value present"

    def verify_removed():
        # Keep the command output for diagnosis. Only the Swift driver decides.
        try:
            result = defaults("read")
            print("defaults read marker", result.returncode, result.stdout.strip(), result.stderr.strip())
        except (OSError, subprocess.SubprocessError) as error:
            print("defaults read unavailable", error)
        check(not present(), "The runner preferences marker is still present")

    def cleanup():
        with removal_check(failures, "Runner preferences cleanup"):
            if present():
                defaults("delete").check_returncode()
                raise RuntimeError("The runner preferences marker was still present at cleanup")

    stack.callback(cleanup)
    defaults("write", "-string", value).check_returncode()
    check(present(), "Could not read the runner preferences marker before removal")
    print("Runner preferences marker readable before removal")
    return verify_removed


def preference_snapshot(path):
    try:
        file = path.open("rb")
    except FileNotFoundError:
        return None
    with file:
        info = os.fstat(file.fileno())
        return info.st_size, info.st_mtime_ns, hashlib.sha256(file.read()).hexdigest()


def check_removed(home, runtime=None):
    roots = [home / "Applications/Emulatte", home / "Library/Application Support/Emulatte"]
    for folder in ("Preferences", "Saved Application State", "Caches"):
        roots.extend((home / "Library" / folder).glob("org.local.emulatte*"))
    for pattern in ("emulatte-engine-*", "emulatte-key-*", "emulatte-diagnostics-*", "ap.??????"):
        roots.extend((home / "tmp").glob(pattern))
    remaining = sorted(str(item.relative_to(home)) for root in roots for item in (root, *root.rglob("*"))
                       if item.is_symlink() or item.is_file())
    if runtime is not None and (runtime.exists() or runtime.is_symlink()):
        remaining.append(str(runtime))
    check(not remaining, f"Emulatte files after removal and quit: {remaining}")
    print("No Emulatte files after removal and quit")


def record_late_writes(home, remaining, output, attempt):
    lines = [f"Cleanup attempt {attempt}", f"Smoke home {home}", "UID:GID  Bytes  Modified (UTC)  Path"]
    for name in remaining:
        try:
            info = (home / name).lstat()
        except OSError as error:
            # The writer can rename or remove a file after the directory scan.
            lines.append(f"{name!r}  {error.strerror}")
            continue
        modified = datetime.fromtimestamp(info.st_mtime, timezone.utc).isoformat(timespec="microseconds")
        lines.append(f"{info.st_uid}:{info.st_gid}  {info.st_size}  {modified}  {name!r}")
    listing = "\n".join(lines) + "\n"
    print(listing, end="")
    with (output / "late-writes.txt").open("a", encoding="utf-8") as log:
        log.write(listing)


@contextmanager
def smoke_home(output):
    directory = tempfile.TemporaryDirectory(prefix="ui-smoke-")
    home = Path(directory.name).resolve()
    try:
        yield home
    finally:
        # The process stacks have waited for the managers and launchers.
        # A system service can still write between the last read and rmdir.
        deadline = time.monotonic() + 5
        failures = []
        attempt = 0
        while True:
            try:
                directory.cleanup()
                break
            except OSError as error:
                remaining = sorted(str(p.relative_to(home)) for p in home.rglob("*"))
                print("Late writes during smoke cleanup", remaining)
                attempt += 1
                with removal_check(failures, "Saving late writes"):
                    record_late_writes(home, remaining, output, attempt)
                # A matching process is a lead. A system service may also have written the file.
                listing = subprocess.run(["ps", "-axo", "pid,etime,command"], capture_output=True, text=True)
                print("Processes still running", [
                    line.strip()[:240] for line in listing.stdout.splitlines()
                    if str(home) in line or "Emulatte.app" in line or "avo-vmm" in line])
                if error.errno != errno.ENOTEMPTY or time.monotonic() >= deadline:
                    raise RuntimeError(f"Smoke cleanup left {remaining}") from error
                if (home / "removal").exists():
                    with removal_check(failures, "Late writes"):
                        check_removed(home / "removal")
                time.sleep(0.2)
        check(not failures, "\n".join(failures))


def main():
    names = re.findall(r"^(?:async )?def (\w+)\(", Path(__file__).read_text(), re.MULTILINE)
    check(len(names) == len(set(names)), "Duplicate top-level function in run.py")
    if sys.argv[3:] not in ([], ["--input"]):
        raise SystemExit("Usage: run.py DRIVER OUTPUT [--input]")
    check_environment()
    driver, output = map(Path, sys.argv[1:3])
    output.mkdir(mode=0o700)
    with smoke_home(output) as home:
        # The update walk has a home of its own, so each part finds one instance.
        second = home / "updates"
        second.mkdir()
        before = crashes(home) | crashes(second) | crashes(home / "removal")
        try:
            failures = []
            with ExitStack() as cleanup:
                with ExitStack() as stack:
                    verify_marker = exercise(driver, output, home, stack, bool(sys.argv[3:]), failures, cleanup)
                # Both walks wait for their children before their stacks close.
                # Leave the marker untouched through the update walk to catch late writes.
                try:
                    with ExitStack() as stack:
                        updates.walk(driver, PROGRAM, output, second, stack, hosted=hosted_runner())
                finally:
                    if (home / "removal").exists():
                        with removal_check(failures, "After updates"):
                            check_removed(home / "removal")
                    if verify_marker:
                        with removal_check(failures, "Runner preferences after updates"):
                            verify_marker()
                            print("Runner preferences marker gone after updates")
            check(not failures, "Removal checks failed:\n" + "\n".join(failures))
            third = home / "launchers"
            third.mkdir()
            with ExitStack() as stack:
                launchers.walk(driver, PROGRAM, output, third, stack)
        finally:
            # The app keeps the engine's output here, and the folder is about to go.
            for log in home.glob("Library/Application Support/Emulatte/Instances/*/engine.log"):
                (output / "engine.log").write_bytes(log.read_bytes())
            for log in second.glob("Library/Application Support/Emulatte/Instances/*/engine.log"):
                (output / "updates-engine.log").write_bytes(log.read_bytes())
            for note in second.glob("Library/Application Support/Emulatte/Instances/*/Instance.json"):
                (output / "updates-instance.log").write_bytes(note.read_bytes())
            for path in sorted(output.glob("*")):
                if path.suffix in (".log", ".jsonl"):
                    print(path.name, path.read_text())
            reports = (crashes(home) | crashes(second) | crashes(home / "removal")) - before
            print("New crash reports", sorted(reports))
        check(not reports, "Player, engine or WindowServer crashed")
    print("UI smoke passed")


if __name__ == "__main__":
    main()
