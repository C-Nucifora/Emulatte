"""Drive Emulatte and two signed launcher bundles on a disposable macOS runner."""

from contextlib import closing, ExitStack
import fcntl
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import installer
import observations
import updates

PROGRAM = HERE.parents[1] / "build/Emulatte.app/Contents/MacOS/Emulatte"
# Seconds a launcher has to exit once its window has closed or the manager has quit.
LAUNCHER_EXIT = 5
REPORTS = Path("Library/Logs/DiagnosticReports")
IMAGES = ("boot", "init_boot", "vendor_boot", "super", "userdata", "vbmeta", "vbmeta_system",
          "vbmeta_system_dlkm", "vbmeta_vendor_dlkm")


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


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
    def width():
        window, = json.loads(tool("inspect", manager))
        return round(window["frame"][0] / window["scale"])

    def columns():
        points = json.loads(tool("app-grid", manager, *labels))
        if len({tuple(point) for point in points}) != len(labels):
            return None
        return sorted({x for x, _ in points})

    tool("hid", "focus", manager)
    wait("Applications page before resize", lambda: tool("select-row", manager, "Applications"))
    original = width()
    try:
        wait("Library columns before resize", columns)
    except TimeoutError:
        print("Library windows", tool("state", manager))
        print("Library buttons", tool("buttons", manager))
        print("App centres", tool("app-grid", manager, *labels))
        raise
    tool("resize", manager, 1100 - original, 0)
    # AppKit can constrain the window to the runner's screen.
    wait("Library widened", lambda: width() > original)
    wide = wait(f"Library columns at {width()} points", columns)
    tool("resize", manager, 720 - width(), 0)
    wait("Library narrowed", lambda: width() < original)

    def reflowed():
        narrow = columns()
        return narrow if narrow and len(narrow) < len(wide) else None

    try:
        wait(f"Fewer columns at {width()} points", reflowed)
    except TimeoutError:
        print("Final library width and app centres", width(), tool("app-grid", manager, *labels))
        raise
    tool("resize", manager, original - width(), 0)
    wait("Restored library width", lambda: width() == original)


def runtime_footers(home, manager, tool, wait):
    probe = home / "runtime-footer"
    subprocess.run(["swiftc", HERE / "runtime_footer.swift", "-o", probe], check=True)
    check(tool("select-row", manager, "Android Runtime"), "Missing Android Runtime")
    observations.observe(wait, "Android Runtime controls", lambda: tool("buttons", manager),
                         lambda buttons: "Rename Instance…" in json.loads(buttons))

    def read():
        return json.loads(observations.invoke(probe, os.environ, manager))

    def inside(box, rect):
        return box[0] <= rect[0] < rect[2] <= box[2] and box[1] <= rect[1] < rect[3] <= box[3]

    def width(row):
        return round(row["window"][2] - row["window"][0])

    def measure(layout):
        # Scroll between observations. A grouped form can create its rows lazily.
        pending = [["region", "motion", "language"], ["setup", "data"],
                   ["mac", "display"], ["ready", "pause", "awake"]]
        leading = None
        for step in range(11):
            if step:
                position = step / 10
                observations.invoke(probe, os.environ, manager, position)
                layout = observations.observe(wait, f"Runtime scroll to {position}", read,
                                              lambda row: abs(row["scroll"][0] - position) < 0.01)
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
    check(tool("select-row", manager, "Applications"), "Missing Applications")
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
        labels = {t.strip("\u2068\u2069") for t in texts("manager")}
        return ({"Game Data", "main.obb", "9 bytes"} <= labels
                and enabled("Remove…"))

    wait("App Info lists the expansion and its size", listed)
    question = "Remove this game data?"
    for action in ("Cancel", "Remove"):
        tool("open-dialog", manager, "Remove…")
        wait("Confirm game data removal", lambda: question in texts("manager")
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
    tool("click", manager, "Language…")
    expected = dict(settings="language", package=package, display=0)
    wait("Lime language settings accepted on Android System", lambda: expected in events()
         and "Android System" in state()[0] and "App info" not in texts("manager"))
    tool("close", manager, "Android System")

    def library_ready():
        titles, _ = state()
        return len(titles) == 1 and "Android System" not in titles and enabled("Refresh")

    wait("Back to the library", library_ready)


def exercise(driver, output, home, stack, send_input):
    walk_start = time.strftime("%Y-%m-%d %H:%M:%S")
    trace = output / "engine.jsonl"
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home),
               SMOKE_TRACE=str(trace), SMOKE_EXPECT_KEY=str(home / "smoke.avbpubkey"),
               PYTHONDONTWRITEBYTECODE="1")
    session = home / "Library/Application Support/Emulatte/Session.json"
    running = {}
    system = "Android System"
    log = stack.enter_context((output / "player.log").open("w"))

    def tool(*args):
        return observations.invoke(driver, env, *args)

    if send_input:
        print("Core Graphics allows posting. Initial pointer", tool("hid", "pointer"))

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

    def wait(description, test):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            for name, process in running.items():
                check(process.poll() is None, f"{name} exited early with {process.returncode}")
            try:
                result = test()
            except observations.Unavailable:
                result = None
            if result:
                print(description, result)
                return result
            time.sleep(0.1)
        try:
            if send_input and "Plum" in running:
                print(tool("hid", "input-state"))
                print("Plum at timeout", texts("Plum"))
                sample("Plum", running["Plum"].pid)
            print("Menu at timeout", tool("items", running["manager"].pid))
        except (KeyError, subprocess.SubprocessError) as error:
            print(f"Menu unavailable: {error}")
        raise TimeoutError(description)

    def inspect(*names):
        return json.loads(tool("inspect", *(running[name].pid for name in names)))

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
            return (state == expected and plum.get("floating") is enabled
                    and lime.get("floating") is False)

        wait(f"Always on Top {expected} with matching window levels", matches)

    def state():
        found = json.loads(tool("state", manager))
        return found["titles"], found["regular"]

    def close_library():
        # The library's title follows the page it shows.
        titles, _ = state()
        library = [title for title in titles if title != system]
        check(len(library) == 1, f"Expected one library window, got {titles}")
        tool("close", manager, library[0])

    def texts(label):
        return json.loads(tool("texts", running[label].pid))

    def waiting(label):
        return any(text.startswith(("Waiting for", "Opening ")) for text in texts(label))

    def open_app(label, launch_services=False):
        package = library[label]["package"]
        activity = library[label]["activity"]
        bundle = Path(tool("make", PROGRAM, package, activity, label))
        key = hashlib.sha256(f"{package}\0{activity}".encode()).hexdigest()[:32]
        check(bundle.parent.samefile(home / "Applications/Emulatte" / key),
              f"Unexpected path {bundle}")
        if launch_services:
            start(label, "--session", record["id"], bundle=bundle)
        else:
            start(label, bundle / "Contents/MacOS/PlayerLauncher", "--session", record["id"])
        return "org.local.emulatte.launcher.h" + key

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
        wait("Image setup", lambda: "Choose Android Folder…" in json.loads(tool("buttons", manager)))
        buttons = json.loads(tool("buttons", manager))
        check(("Download Android" in buttons) == configured, buttons)
        print("Image setup buttons", buttons)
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
    # Fill the first row even at the wider size. All eight apps are in Other.
    extra = dict.fromkeys(("Apple", "Berry", "Date", "Kiwi", "Lemon", "Peach"), -1)
    grid = Path(str(trace) + ".grid")
    if send_input:
        grid.write_text(json.dumps(extra))
    tool("menu", manager, "Start Android")
    wait("Session published", session.exists)
    if send_input:
        grid.unlink()
    first_boot = events()[0]
    check(not first_boot["returnFreeSpace"], "Unexpected --return-free-space on first start")
    check(not first_boot["allowLocalNetwork"], "Unexpected --allow-local-network on first start")
    tool("menu", manager, "Open Library")
    edit = {"Undo", "Redo", "Cut", "Copy", "Paste", "Select All"}
    wait("Library Edit menu", lambda: edit | {"Find…"} <= set(json.loads(tool("bar", manager, "Edit"))))
    app_commands = {"Open", "Get Info", "Show in Android Settings", "Force Stop…", "Uninstall…"}
    wait("Library app commands", lambda: app_commands <= set(json.loads(tool("bar", manager, "File"))))
    android = {"Back", "Start Android", "Stop Android", "Pause Android", "Android Settings",
               "Show Android System", "Force Stop Android…", "Keep Android Ready", "Open at Login",
               "Rename Instance…", "Remove Instance…"}
    wait("Library Android menu", lambda: android <= set(json.loads(tool("bar", manager, "Android"))))
    hosted = (os.environ.get("GITHUB_ACTIONS") == "true"
              and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted")
    if send_input:
        check_grid(manager, ["Lime", "Plum", *extra], tool, wait)
        if hosted:
            app_info(driver, manager, tool, wait, texts, events, state)
            runtime_footers(home, manager, tool, wait)
        refuse_list = Path(str(trace) + ".refuse-list")
        refuse_list.touch()
        tool("click", manager, "Refresh")
        wait("Refresh error offers recovery and Not Now",
             lambda: "Couldn’t refresh Applications" in texts("manager")
             and {"Show Android System", "Not Now"} <= set(json.loads(tool("buttons", manager))))
        refuse_list.unlink()
        tool("dismiss-alert", manager, "Couldn’t refresh Applications", "Not Now")
    if hosted:
        check(json.loads(session.read_text())["manager"] == manager, "Wrong session owner")
        installer.review(manager, tool, wait, texts)
    record = json.loads(session.read_text())
    library = {app["label"]: app for app in next(e["apps"] for e in events() if "apps" in e)}
    open_app("Lime")
    wait("Lime opened before mute", lambda: any(e.get("launched") == "Lime" for e in events()))

    def window_mute_title(label, title):
        return title in json.loads(tool("bar", running[label].pid, "Window"))

    wait("Lime offers mute", lambda: window_mute_title("Lime", "Mute Android"))
    wait("Menu bar offers mute", lambda: "Mute Android" in json.loads(tool("items", manager)))
    tool("menu", manager, "Mute Android")
    wait("Engine muted", lambda: any(e.get("outputMuted") is True for e in events())
         and "output-mute on" in commands())
    wait("Lime offers unmute", lambda: window_mute_title("Lime", "Unmute Android"))
    quit("Lime")
    wait("Android Runtime page", lambda: tool("select-row", manager, "Android Runtime"))

    def runtime_mute(expected):
        observations.observe(wait, f"Android Runtime mute {expected}",
                             lambda: tool("toggle-state", manager, "androidMuted"),
                             lambda value: value == str(int(expected)))

    runtime_mute(True)
    wait("Library offers unmute", lambda: "Unmute Android" in json.loads(tool("bar", manager, "Android")))
    Path(str(trace) + ".refuse-output").touch()
    tool("menu", manager, "Unmute Android")
    wait("Unmute refused", lambda: any(e.get("refusedOutput") == "output-mute off" for e in events()))
    warning = "Android Runtime needs attention"
    wait("Sound error", lambda: warning in texts("manager") and "OK" in json.loads(tool("buttons", manager)))
    tool("dismiss-alert", manager, warning, "OK")
    wait("Sound error closed", lambda: warning not in texts("manager"))
    runtime_mute(True)
    wait("Menu still offers unmute", lambda: "Unmute Android" in json.loads(tool("items", manager)))

    # The engine accepts this change, then disconnects before replying.
    cursor = len(events())
    Path(str(trace) + ".drop-output").touch()
    tool("menu", manager, "Unmute Android")
    wait("Lost reply followed by a level query",
         lambda: observations.since(events, cursor, lambda e: e.get("droppedOutput") == "output-mute off")
         and observations.since(events, cursor, lambda e: e.get("command") == "output-level"))
    runtime_mute(False)
    wait("Library offers mute again", lambda: "Mute Android" in json.loads(tool("bar", manager, "Android")))
    wait("Sharing page", lambda: tool("select-row", manager, "Sharing"))
    wait("Allow local network access", lambda: tool("toggle", manager, "allowLocalNetwork"))
    wait("Network access on", lambda: tool("toggle-state", manager, "allowLocalNetwork") == "1")
    wait("Menu offers mute again", lambda: "Mute Android" in json.loads(tool("items", manager)))
    Path(str(trace) + ".hold-output").touch()
    tool("menu", manager, "Mute Android")
    wait("Mute awaiting reply", lambda: any(e.get("heldOutput") == "output-mute on" for e in events()))
    tool("menu", manager, "Stop Android")
    wait("Android stopped", lambda: "Start Android" in json.loads(tool("items", manager)))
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
    wait("Android started muted", lambda: events() and events()[0].get("outputMuted") is True)
    wait("Menu bar offers unmute after restart",
         lambda: "output-level" in commands() and "Unmute Android" in json.loads(tool("items", manager)))
    second_boot = events()[0]
    check(second_boot["instance"] == first_boot["instance"], "Restart changed instances")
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
    for label in ("Lime", "Plum"):
        bundles[label] = open_app(label, launch_services=label == "Plum")
        wait(f"{label} opened", lambda: any(e.get("launched") == label for e in events()))
    first, second = (row["corner"] for row in inspect(*bundles))
    # Both are centred before the step, and their sizes can differ by a few points.
    check(all(24 <= b - a <= 32 for a, b in zip(first, second)),
          f"No cascade from {first} to {second}")
    # Separate them so Metal can present both rings.
    places = {"Lime": [40, 70], "Plum": [490, 70]}
    for label, place in places.items():
        tool("place", running[label].pid, *place)
    for label in places:
        wait(f"{label} shows its picture", lambda: not waiting(label))
    wait("Both windows show mute after restart",
         lambda: all(window_mute_title(label, "Unmute Android") for label in bundles))
    tool("menu", manager, "Unmute Android")
    wait("Engine unmuted", lambda: "output-mute off" in commands()
         and any(e.get("outputMuted") is False for e in events()))
    wait("Both windows show sound is back",
         lambda: all(window_mute_title(label, "Mute Android") for label in bundles))
    launches = {e["launched"]: e for e in events() if "launched" in e}
    check(len({e["port"] for e in launches.values()}) == 2, "Launchers shared a display")
    for launch in launches.values():
        command = f"subscribe {launch['port']}"
        wait(command, lambda: command in commands())
    dropped = next(e["dropped"] for e in events() if "dropped" in e)
    wait("Reconnected frame stream", lambda: commands().count(dropped) >= 2)
    check("subscribe none" in commands() and "subscribe" not in commands(), commands())
    time.sleep(2)  # Give the compositor time to present both windows before capture.
    rows = inspect(*bundles)
    print("On screen", rows)
    check(len(rows) == 2 and rows[0]["pid"] != rows[1]["pid"], "Expected two live launchers")
    for (label, bundle), row in zip(bundles.items(), rows):
        guest = launches[label]
        check(row["bundle"] == bundle and row["count"] == 1 and row["title"] == label, row)
        # WindowServer includes the title bar. Its height varies by AppKit version.
        width, height = row["frame"]
        title_height = (height - guest["height"]) / row["scale"]
        check(width == guest["width"] and 20 <= title_height <= 40, (row, guest))
        capture(row["window"], output / f"{label}.png")

    controls = {"Edit Game Controls\u2026", "Enable Game Controls", "Shake"}
    captures = {"Save Screenshot", "Copy Screenshot", "Start Recording",
                "Capture off to protect private content"}
    for label in bundles:
        def menu_titles(name):
            return set(json.loads(tool("bar", running[label].pid, name)))

        wait(f"{label} Edit menu", lambda: edit | {"Delete"} <= menu_titles("Edit"))
        check("Find…" not in menu_titles("Edit"), "Find belongs to the library")
        wait(f"{label} application menu",
             lambda: {"Settings…", "Services"} <= menu_titles("application"))
        wait(f"{label} Android menu", lambda: "Back" in menu_titles("Android"))
        wait(f"{label} View menu", lambda: {"Show Frame Rates", "Size"} <= menu_titles("View"))
        wait(f"{label} Window menu",
             lambda: {"Bring All to Front", "Rotate", "Always on Top"} <= menu_titles("Window"))
        wait(f"{label} Help menu", lambda: "Get Apps" in menu_titles("Help"))
        wait(f"{label} game menu", lambda: controls <= menu_titles("Game"))
        check("Show Frame Rates" not in menu_titles("Game"), "Frame rates still in Game")
        file = menu_titles("File")
        check("Back" not in file, file)
        check({"Reopen App", "Save"} <= file and captures.isdisjoint(file), file)

    port = launches["Plum"]["port"]
    check([row["corner"] for row in rows] == list(places.values()), rows)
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
    wait("Final display size", lambda: final in commands())
    resized, = inspect("Plum")
    old_width, old_height = rows[1]["frame"]
    check(resized["frame"] == [old_width + dx, old_height + dy], resized)
    if send_input:
        start("input", driver, "hid", "events", stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        with running["input"].stdin, running["input"].stdout:
            exercise_input(tool, wait, events, texts, running, simulator, launches["Plum"],
                           resized, width, height, profile)
        gone("input", 30)
        # The first hold keeps the old layout usable for the pointer tests.
        # Switch to the empty replacement ring before releasing its first frame.
        def picture_state():
            return texts("Plum") if tool("hid", "focused", running["Plum"].pid) == "yes" else None

        message = "Waiting for Android…"
        before = observations.observe(wait, "Plum ready before the new layout", picture_state,
                                      lambda labels: message not in labels)
        simulator.call("test.resize")
        held = observations.observe(wait, "Plum explains why input is waiting", picture_state,
                                    lambda labels: message in labels, before=before)
        simulator.call("test.present", port=port)
        observations.observe(wait, "Plum removed the message after presentation", picture_state,
                             lambda labels: message not in labels, before=held)

    if hosted:
        # The simulator assigns a new logical display ID on resize. Reopen must
        # use the one now on Plum's port, not the ID from the first launch.
        displays = simulator.call("displays")["displays"]
        current, = (d for d in displays if d["port"] == port)
        check(current["id"] != launches["Plum"]["id"], "Resize did not replace Plum's display")
        owner = f"{record['id']}:{resized['pid']}"
        check_lease(session, port, owner)
        check(resized["copies"] == resized["count"] == 1, resized)
        # The helper reads the trace length immediately before pressing the
        # menu item. A launch during resize or menu opening must not count.
        offset = int(tool("reopen", resized["pid"], bundles["Plum"], trace))
        reopen_start = len(trace.read_bytes()[:offset].splitlines())
        check(not any(e.get("request") == "launch" for e in events()[before_resize:reopen_start]),
              "An app launched before the menu item was pressed")
        launch, = wait("File > Reopen App launched Plum",
                       lambda: [e for e in events()[reopen_start:] if "launched" in e])
        check(launch["launched"] == "Plum" and launch["port"] == port
              and launch["id"] == current["id"]
              and (launch["width"], launch["height"]) == (width, height), (current, launch))
        wait("Plum finished reopening", lambda: not waiting("Plum"))
        after = inspect("Plum")
        check(after == [resized], (resized, after))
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
        rotate(final)
        wait("Plum saved portrait and turned its lock", lambda: placed(width, height, True))

        # Android can insist on portrait. Expect exactly one correction.
        simulator.call("test.portrait", port=port)
        rotate(landscape, final)
        wait("Portrait is drawn again", ready_to_rotate)
        wait("Plum kept its portrait lock", lambda: placed(width, height, True))
        simulator.call("test.portrait")
        tool("command", pid, "Window", "Lock Aspect Ratio")
        wait("Plum restored its unlocked placement",
             lambda: placed(width, height, False, corner=places["Plum"]))

    # Restoring starts a new frame stream. The old picture stays visible but
    # cannot take touches until a new frame has been presented.
    subscription = f"subscribe {port}"
    starts = commands().count(subscription)

    def releases(port=port):
        return sum(event.get("unsubscribed") == [port] for event in events())

    before = releases()
    tool("minimize", running["Plum"].pid)
    wait("Minimized window released its stream", lambda: releases() > before)
    tool("restore", running["Plum"].pid)
    wait("Restored window subscribed again", lambda: commands().count(subscription) > starts)
    if hosted:
        wait("Restored Plum still floats", lambda: inspect("Plum")[0].get("floating"))
        tool("hide", running["Plum"].pid)
        wait("Hidden Plum left the screen", lambda: inspect("Plum")[0]["count"] == 0)
        tool("unhide", running["Plum"].pid)
        wait("Unhidden Plum still floats", lambda: inspect("Plum")[0].get("floating"))

    tool("menu", manager, "Pause Android")
    wait("Menu pause", lambda: "pause" in commands())
    tool("menu", manager, "Resume Android")
    wait("Menu resume", lambda: "resume" in commands())
    capture(resized["window"], output / "resized.png")
    for label in ("Lime", "Plum"):
        print(f"Text in {label}", texts(label))
    # An engine that takes each connection and drops it again must not leave a window mute.
    refuse = Path(f"{trace}.refuse")

    def complains(label):
        return any("trying again" in text for text in texts(label))

    check(not complains("Plum"), "Plum reported a failure too early")
    refuse.touch()
    for label in ("Lime", "Plum"):
        wait(f"{label} reported its lost stream", lambda: complains(label))
    refuse.unlink()
    for label in ("Lime", "Plum"):
        wait(f"{label} recovered by itself", lambda: not complains(label))
    quit("Plum")
    if hosted:
        # Count through close so a second, delayed launch cannot pass the wait.
        attempts = sum(e.get("request") == "launch" for e in events()[before_resize:])
        check(attempts == 1, f"Expected one Reopen App request, got {attempts}")
    if send_input:
        profile.unlink()
        profile.parent.rmdir()
    changes = [line for line in commands() if line.startswith(f"display {port} ")]
    check(changes[1:] == [final, *turns, f"display {port} off"], changes)
    check(commands().count("pause") == 1 and inspect("Lime") == rows[:1],
          "Lime did not stay open and running")
    quit("Lime")
    wait("Last close paused Android", lambda: commands().count("pause") == 2)
    lifecycle = [line for line in commands() if line in ("pause", "resume")
                 or (line.startswith("display ") and line.endswith(" off"))]
    expected = ["pause", "resume", f"display {port} off",
                f"display {launches['Lime']['port']} off", "pause"]
    check(lifecycle == expected, f"Unexpected display shutdown order {lifecycle}")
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
    tool("quit", running["Lime"].pid)  # As from the Dock, with the window still open.
    gone("Lime", LAUNCHER_EXIT)
    # Once, for its own display and this session. No pool came, so the ring carried the frames.
    check(surface_commands() == [enable], surface_commands())
    wait("Second idle pause", lambda: commands().count("pause") == 3)
    # With the library open, Android must outlast the ten second grace period.
    tool("menu", manager, "Keep Android Ready")
    menu = json.loads(tool("items", manager))
    check({"✓ Keep Android Ready", "Open at Login", "Settings…", "About Emulatte"} <= set(menu), menu)
    # A second copy hands over to the first. For a launcher it only gets out of the way.
    start("second", PROGRAM, "--wake")
    gone("second", 20)
    check(state() == ([], False), "A launcher's copy opened a window")
    start("second", PROGRAM)
    gone("second", 20)
    wait("Library opened for a second copy", lambda: state()[0])
    check(json.loads(session.read_text()) == record, "A second copy disturbed the session")
    tool("menu", manager, "Resume Android")
    wait("Resumed from the menu", lambda: commands().count("resume") == 3)
    open_app("Lime")
    wait("Lime opened over the library",
         lambda: sum(e.get("launched") == "Lime" for e in events()) == 3)
    quit("Lime")
    time.sleep(13)
    check(commands().count("pause") == 3, "Android paused under an open library")
    close_library()
    wait("Closing the library paused Android", lambda: commands().count("pause") == 4)
    # Android System needs the menu bar and the Dock icon, with or without the library.
    check(state() == ([], False), "The background manager kept its Dock icon")
    tool("menu", manager, "Show Android System")
    wait("Android System opened alone", lambda: state() == ([system], True))
    system_menu = json.loads(tool("bar", manager, "Window"))
    check({"Always on Top", "Rotate"}.isdisjoint(system_menu), system_menu)
    system_view = json.loads(tool("bar", manager, "View"))
    check("Actual Size" in system_view and "Size" not in system_view, system_view)
    # The manager's own window shows display 0 and asks like any other.
    wait("Android System asked for surface frames",
         lambda: f"surface-enable 1 0 {record['id']}" in commands())
    tool("menu", manager, "Open Library")
    wait("Library joined it", lambda: len(state()[0]) == 2)
    close_library()
    wait("Library closed", lambda: state()[0] == [system])
    time.sleep(1)
    check(state() == ([system], True), "Closing the library hid the menus of Android System")
    # Read the saved frames before reopening can overwrite them. Keep the two
    # driver calls out of the interval between the pause and the wake requests.
    saved = {label: tool("placement", bundle, library[label]["package"], library[label]["activity"])
             for label, bundle in bundles.items()}
    tool("close", manager, system)
    wait("Android System closed", lambda: state() == ([], False))
    wait("Closing Android System paused Android", lambda: commands().count("pause") == 5)
    before_open = events()
    opened = sum("launched" in e for e in before_open)
    for label in ("Lime", "Plum"):
        open_app(label, launch_services=label == "Plum")
    wait("Both apps opened again", lambda: sum("launched" in e for e in events()) == opened + 2)
    windows = {label: next(iter(inspect(label)), {}) for label in places}
    corners = {label: row.get("corner") for label, row in windows.items()}
    history = events()
    if corners != places or (hosted and windows["Plum"].get("frame") != resized["frame"]):
        raise RuntimeError(
            f"Windows forgot their places. Expected corners {places}, actual {corners}.\n"
            f"Expected Plum frame {resized['frame']}, reopened windows {windows}.\n"
            f"Saved AppKit frames before reopening {saved}.\n"
            f"engine.jsonl\n{window_history(history, len(before_open))}")
    if hosted:
        reopened = [e for e in history if "launched" in e][opened:]
        plum, = (e for e in reopened if e["launched"] == "Plum")
        check((plum["width"], plum["height"]) == (width, height), (plum, width, height))
        pid = running["Plum"].pid
        check(pid != resized["pid"], "Plum did not relaunch")
        check_on_top(True)
        preset = ["swift", HERE / "preset.swift", str(pid)]
        hint = "Dimmed sizes don't fit this screen or the locked aspect ratio."

        def sizes():
            states = json.loads(subprocess.check_output(preset, env=env))
            print("View > Size", states)
            return states

        def full_screen_sizes():
            states = sizes()
            return (len(states) == 7 and hint in states
                    and all(value.startswith("disabled ") for value in states.values()))

        # The launcher sends the new display size only once the Space transition ends.
        prefix = f"display {plum['port']} "
        windowed = f"{prefix}{width} {height} 60"
        start_mode = len(commands())
        tool("full-screen", pid, "on")
        wait("Plum entered full screen",
             lambda: any(line.startswith(prefix) and line != windowed
                         for line in commands()[start_mode:]))
        wait("Always on Top disabled and checked in full screen",
             lambda: tool("command-state", pid, "Window", "Always on Top") == "disabled on")
        wait("Rotate disabled in full screen",
             lambda: tool("command-state", pid, "Window", "Rotate") == "disabled off")
        wait("Size opens with its presets disabled in full screen", full_screen_sizes)
        start_mode = len(commands())
        tool("full-screen", pid, "off")
        wait("Plum left full screen", lambda: windowed in commands()[start_mode:])
        check_on_top(True)
        tool("command", pid, "Window", "Always on Top")
        check_on_top(False)

        # The hosted desktop fits Small Tablet but not the wider Tablet.
        phone = "Small Phone (360 × 640)"
        small_tablet = "Small Tablet (960 × 600)"
        scale = windows["Plum"]["scale"]
        w, h = round(360 * scale), round(640 * scale)
        title_pixels = windows["Plum"]["frame"][1] - plum["height"]
        start_mode = len(commands())
        subprocess.run([*preset, phone], check=True, env=env)

        def preset_applied():
            row, = inspect("Plum")
            latest = next((line for line in reversed(commands()[start_mode:])
                           if line.startswith(prefix)), None)
            return row.get("frame") == [w, h + title_pixels] and latest == f"{prefix}{w} {h} 60"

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
        check(not waiting("Lime"), f"Lime is waiting for its display when {name}")
        return json.loads(tool("colour", path)) if path.exists() else None

    lime, = inspect("Lime")
    port = [e for e in events() if e.get("launched") == "Lime"][-1]["port"]
    time.sleep(2)
    before, covered = look("uncovered"), releases(port)
    tool("menu", manager, "Show Android System")
    wait("Android System opened", lambda: state()[0] == [system])
    tool("resize", manager, 80, 60)
    tool("place", manager, 10, 40)
    wait("Covered window released its stream", lambda: releases(port) > covered)
    time.sleep(1)
    during = look("covered")
    print("Covered window", before, during)
    check(during == before, "A covered window lost its picture")
    starts = commands().count(f"subscribe {port}")
    tool("close", manager, system)
    wait("Uncovered window subscribed again",
         lambda: commands().count(f"subscribe {port}") > starts)
    wait("Lime presented a frame after uncovering", lambda: not waiting("Lime"))
    check(look("uncovered again") == before, "An uncovered window has no picture")
    if hosted:
        # Measure inside the launcher. Menu tracking, AX reads and Space
        # animations can take much longer than the actual input outage.
        print("Input gaps from visible loss of coordinates to first presentation.")
        print("The first editor close and first Plum resize include simulator holds.")
        print(subprocess.check_output([
            "/usr/bin/log", "show", "--start", walk_start, "--style", "compact",
            "--predicate", 'subsystem == "org.local.emulatte" AND category == "InputWait"'
        ], text=True))
    # This one never gets a window. Its alert must not keep it alive either.
    library["Fig"] = dict(package="local.emulatte.fig", activity="local.emulatte.fig.Main")
    open_app("Fig")
    wait("Fig reported its error", lambda: "Cannot open Fig" in texts("Fig"))
    # Quitting with windows open must take every launcher along.
    tool("quit", manager)
    try:
        tool("press", manager, "Quit Emulatte")
    except subprocess.CalledProcessError:
        sample("manager", manager)
        raise
    gone("manager", 20)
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


def main():
    if sys.argv[3:] not in ([], ["--input"]):
        raise SystemExit("Usage: run.py DRIVER OUTPUT [--input]")
    driver, output = map(Path, sys.argv[1:3])
    output.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="ui-smoke-") as folder:
        home = Path(folder).resolve()
        # The update walk has a home of its own, so each part finds one instance.
        second = home / "updates"
        second.mkdir()
        before = crashes(home) | crashes(second)
        try:
            with ExitStack() as stack:
                exercise(driver, output, home, stack, bool(sys.argv[3:]))
            with ExitStack() as stack:
                updates.walk(driver, PROGRAM, output, second, stack)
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
            reports = (crashes(home) | crashes(second)) - before
            print("New crash reports", sorted(reports))
        check(not reports, "Player, engine or WindowServer crashed")
    print("UI smoke passed")


if __name__ == "__main__":
    main()
