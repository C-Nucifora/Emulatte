"""Walk setup, Android updates, instance selection and accessibility sharing through the built app.

The app downloads signed packages of made-up images from a folder, which a
development build accepts in place of a server. The simulated engine keeps the
instance as the real one does. See README.md for what a pass means.
"""

from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import time
from unittest.mock import patch
from uuid import UUID, uuid4

import installer
import instances
import observations
import quit_walk

HERE = Path(__file__).resolve().parent
PACKER = HERE.parents[1] / "Tools/Release/image-package.py"
ENGINE = HERE / "avo-vmm"
sys.path.insert(0, str(HERE.parent / "Fixtures"))
import image_fixture
sys.path.insert(0, str(HERE.parent / "Acceptance"))
from sim import Simulator

GO_BACK = "Go Back to the Previous Android Version…"
STOP_SHARING = "Stop Sharing Android Text and Controls"
SHARING_OFF = "Start Android to manage sharing with VoiceOver and Switch Control."


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def packer(*arguments):
    subprocess.run([sys.executable, "-B", PACKER, *map(str, arguments)], check=True, timeout=300)


class Releases:
    """A folder that stands for the image server. `current` is what it offers."""

    def __init__(self, folder):
        self.folder = folder
        folder.mkdir()
        self.private, self.public = folder / "key.pem", folder / "key.pub"
        packer("keygen", "--private", self.private, "--public", self.public)
        self.android = folder / "android.avbpubkey"
        self.android.write_bytes(image_fixture.android_key())
        self.current = folder / "current"
        self.identities = {}

    def publish(self, sequence, words=""):
        """`words` tell the simulated engine how these images behave."""
        images = self.folder / f"images-{sequence}"
        images.mkdir()
        for name in ("boot", "init_boot", "vendor_boot", "super", "userdata"):
            (images / f"{name}.img").write_bytes(f"{name} {sequence} {words}".encode())
        facts = self.folder / f"facts-{sequence}.json"
        image_fixture.prepare(images, facts, 1000 + sequence)
        package = self.folder / f"package-{sequence}"
        packer("build", images, package, "--key", self.private, "--facts", facts,
               "--replaces-from", 1, "--version", f"smoke-{sequence}", "--sequence", sequence,
               "--min-app-version", "0.0.1", "--chunk-mib", 1)
        self.identities[sequence] = json.loads((package / "manifest.json").read_text())["identity"]
        # One rename, so the app never reads half of each.
        link = self.folder / "next"
        link.symlink_to(package.name)
        os.replace(link, self.current)


def interrupted_update(instance, releases):
    """Stop after the simulator records the new folder, before it writes its ticket."""
    with patch.object(instances, "issue", side_effect=KeyboardInterrupt):
        try:
            instances.update(instance, releases.folder / "images-2", releases.android, "interrupted")
        except KeyboardInterrupt:
            hidden, = instance.glob(".disks-*.new")
            return hidden
    raise AssertionError("The update never reached the interruption")


def replace_disk(folder):
    """Keep every file, including the sparse data disk, but change the folder's inode."""
    original = folder.rename(folder.with_name("." + folder.name + ".original"))
    folder.mkdir(mode=0o700)
    for file in original.iterdir():
        file.rename(folder / file.name)


def sharing_instances(home, releases):
    """Make two stopped instances without starting a guest or downloading again."""
    home.mkdir(mode=0o700)
    support = home / "Library/Application Support/Emulatte"
    support.mkdir(mode=0o700, parents=True)
    root = support / "Instances"
    root.mkdir(mode=0o700)
    first, second = str(uuid4()).upper(), str(uuid4()).upper()
    for index, identifier in enumerate((first, second), 1):
        folder = root / identifier
        folder.mkdir(mode=0o700)
        record = dict(format=1, id=identifier, name=f"Android {index}",
                      created="2026-01-01T00:00:00Z", settings={})
        (folder / "Instance.json").write_text(json.dumps(record))
        held, _, _ = instances.start(folder, releases.folder / "images-1", releases.android,
                                     label=None, size_gib=64)
        held.close()
    return first, second


def set_aside_instances(root, identifier, releases):
    """Two dated folders share a live instance's ID. The first has a pending update."""
    folders = []
    for date in ("2026-12-24 10.30.00", "2026-12-25 10.30.00"):
        folder = root / f"{identifier} set aside {date}"
        folder.mkdir(mode=0o700)
        record = dict(format=1, id=identifier, name="Games", created="2026-01-01T00:00:00Z",
                      settings={"features": {"image": [], "returnFreeMemory": False, "allowLocalNetwork": True}})
        (folder / "Instance.json").write_text(json.dumps(record))
        folders.append(folder)
    held, _, _ = instances.start(folders[0], releases.folder / "images-1", releases.android,
                                 label=None, size_gib=64)
    held.close()
    instances.update(folders[0], releases.folder / "images-2", releases.android, label=None)
    return folders


def sharing_manager(program, home, env, stack, choices):
    """Give the disposable manager its own writable UserDefaults domain."""
    # CFFIXED_USER_HOME moves instance folders. The other walks use the
    # account's real Emulatte preferences. Only this copy gets its own domain.
    domain = f"org.local.emulatte.smoke.{uuid4()}"
    bundle = home / "Emulatte.app"
    shutil.copytree(program.parents[2], bundle, symlinks=True)
    path = bundle / "Contents/Info.plist"
    info = plistlib.loads(path.read_bytes())
    info["CFBundleIdentifier"] = domain
    path.write_bytes(plistlib.dumps(info))
    # The changed Info.plist needs the same ad hoc seal as build-macos.sh.
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", bundle],
                   check=True, timeout=30, env=env)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", bundle],
                   check=True, timeout=30, env=env)

    def defaults(action, *args, **kwargs):
        return subprocess.check_output(["/usr/bin/defaults", action, domain, *args],
                                       env=env, timeout=30, **kwargs)

    def saved():
        return plistlib.loads(defaults("export", "-"))

    defaults("import", "-", input=plistlib.dumps(choices))
    stack.callback(defaults, "delete")
    check(saved() == choices, "macOS did not save the offline manager's preferences")
    return bundle / "Contents/MacOS" / program.name, saved


def walk(driver, program, output, home, stack, *, hosted=False):
    releases = Releases(home / "releases")
    releases.publish(1)
    trace = output / "updates.jsonl"
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), SMOKE_TRACE=str(trace),
               PYTHONDONTWRITEBYTECODE="1", SMOKE_EXPECT_KEY=str(releases.android),
               EMULATTE_IMAGE_MANIFEST_URL=(releases.current / "manifest.json").as_uri(),
               EMULATTE_IMAGE_PUBLIC_KEY=releases.public.read_text())
    support = home / "Library/Application Support/Emulatte"
    session = support / "Session.json"
    log = stack.enter_context((output / "updates-player.log").open("w"))

    reads = observations.ReadLog()

    def tool(*args, presence=False):
        return observations.invoke(driver, env, *args, reads=reads, presence=presence)

    # A test image source keeps settings of its own. These name the engine and the key.
    settings = dict(mode="managed", executable=ENGINE.as_uri(), avbKey=releases.android.as_uri(),
                    cpus=4, memoryMiB=4096, displayWidth=720, displayHeight=1280, refreshRate=60)

    def launch(executable, configuration=None, *, keep_ready=False):
        # --wake waits for a launcher and skips the automatic start.
        arguments = ["-keepAndroidReady", "YES"] if keep_ready else ["--wake"]
        if configuration is not None:
            arguments += ["-testRuntimeConfiguration", "<" + json.dumps(configuration).encode().hex() + ">"]
        return start(executable, *arguments, "-pauseAfterLastApp", "NO")

    def start(*arguments):
        child = subprocess.Popen(arguments, env=env, stdout=log, stderr=log)

        def cleanup():
            if child.poll() is None:
                child.kill()
            child.wait(timeout=5)

        stack.callback(cleanup)
        return child

    def quit_manager():
        tool("quit", manager)
        check(process.wait(timeout=20) == 0, f"The manager exited with {process.returncode}")

    process = launch(program, settings)
    manager = process.pid
    print(f"Started the manager for updates, pid {manager}")

    def events():
        if not trace.exists():
            return []
        return [json.loads(line) for line in trace.read_text().splitlines(keepends=True)
                if line.endswith("\n")]

    def buttons(*, presence=False):
        return json.loads(tool("buttons", manager, presence=presence))

    def texts(*, presence=False):
        return json.loads(tool("texts", manager, presence=presence))

    def wait(description, test, seconds=60):
        deadline = time.monotonic() + seconds
        reads.errors.clear()
        while time.monotonic() < deadline:
            check(process.poll() is None, f"The manager exited early with {process.returncode}")
            reads.last.clear()
            try:
                result = test()
            except observations.Unavailable:
                result = None
            if result:
                print(description, result if isinstance(result, (str, int, bool)) else "")
                return result
            time.sleep(0.2)
        reads.report(description)
        try:
            print("Buttons at timeout", buttons(presence=True))
            print("Texts at timeout", texts(presence=True))
            print("Instance at timeout", observations.instance(tool, manager))
        except observations.Unavailable as error:
            print("Unavailable at timeout", error)
        raise TimeoutError(description)

    def enabled(title):
        return tool("button-state", manager, title) == "enabled"

    def selected(identifier, *, ready=True, name=None):
        picker = observations.instance(tool, manager)
        label = picker["value"]
        return (picker["enabled"] is ready and label.endswith(identifier[:8])
                and not label.startswith("Unavailable") and (name is None or name in label))

    def menu():
        return observations.status(tool, manager)

    def open_runtime():
        tool("menu", manager, "Open Library")
        observations.select_page(wait, tool, manager, "Android Runtime")

    def click(title):
        wait(f"Button {title}", lambda: enabled(title))
        return observations.pressed(tool, "click", manager, title)

    def dialog(title, question):
        wait(f"Ready to open {title}", lambda: enabled(title) and question not in texts())
        return observations.pressed(tool, "open-dialog", manager, title)

    def record(folder=None):
        if folder is not None:
            return json.loads((folder / "Instance.json").read_text())
        files = list(support.glob("Instances/*/Instance.json"))
        return json.loads(files[0].read_text()) if len(files) == 1 else None

    def state(folder=None):
        if folder is None:
            folder, = support.glob("Instances/*")
        line = subprocess.check_output([sys.executable, "-B", ENGINE, "state", "--instance",
                                        folder], text=True, timeout=30).strip()
        return dict(pair.split("=", 1) for pair in line.split(" "))

    def runs(sequence, folder=None):
        """The engine and the app's record both name this release, and nothing waits."""
        note = record(folder)
        if "waiting" in note or note["release"]["sequence"] != sequence:
            return False
        found = state(folder)
        return found["state"] == "confirmed" and found["label"] == releases.identities[sequence]

    sessions = set()

    def stop(active=None, *, launcher=None, installing=False):
        # Each boot publishes its own session, independent of the instance UUID.
        active = active or instance
        check(UUID(record(active)["id"]) == UUID(active.name), record(active))
        current = json.loads(session.read_text())
        check(current["instance"] == active.name, f"Expected {active.name}, running {current['instance']}")
        boot = UUID(current["id"])
        check(boot != UUID(active.name) and boot not in sessions, f"Reused UUID {boot}")
        sessions.add(boot)
        tool("menu", manager, "Stop Android")
        if launcher is not None or installing:
            wait("Stop Android asks for confirmation",
                 lambda: tool("alert-ready", manager, "Stop Android", "Stop Android?"))
            with observations.pressed(tool, "press", manager, "Stop Android", "Stop Android?"):
                wait("Android withdrew the session", lambda: not session.exists())
            if launcher is not None:
                wait("Stopping Android closed Plum", lambda: launcher.poll() is not None)
                check(launcher.returncode == 0, f"Plum exited with {launcher.returncode}")
        wait("Android stopped", lambda: not session.exists() and events()[-1].get("stopped"))
        wait("Start offered again", lambda: menu().get("Start Android") and enabled("Start Android"))

    def check_installer(action, *, warning):
        observations.select_page(wait, tool, manager, "Installer")

        def ready():
            shown = texts()
            return (installer.PACKAGE in shown and (installer.INTERRUPTED in shown) == warning
                    and enabled(action))

        visibility = "shows" if warning else "hides"
        wait(f"Installer {visibility} the warning and offers {action}", ready)
        observations.select_page(wait, tool, manager, "Android Runtime")

    def installed(folder, sequence):
        note = record(folder)
        release = note.get("release", {})
        return (UUID(folder.name) == UUID(note["id"]) and release.get("sequence") == sequence
                and release.get("identity") == releases.identities[sequence]
                and selected(folder.name) and enabled("Start Android") and menu().get("Start Android"))

    def offered(sequence, *, presence=True):
        title = f"Android update available · smoke-{sequence} ({sequence})"
        return title in texts(presence=presence) and enabled("Install Update")

    def install_update(sequence, words=""):
        releases.publish(sequence, words)
        # An automatic check on a changed snapshot can find this release too.
        wait("Ready to check for updates", lambda: enabled("Check for Updates"))
        already, = wait("Current offer", lambda: (offered(sequence, presence=False),))
        with observations.pressed(tool, "click", manager, "Check for Updates") as uncertain:
            check(not (uncertain and already), "This release was already offered")
            wait(f"Install offered for release {sequence}", lambda: offered(sequence))
        return observations.pressed(tool, "click", manager, "Install Update")

    def rollback_available(sequence):
        return (record(instance).get("waiting", {}).get("identity") == releases.identities[sequence]
                and enabled(GO_BACK) and menu().get(GO_BACK))

    def rollback_cleared():
        return ("Stop" in (names := buttons()) and GO_BACK not in names
                and (commands := menu()).get("Stop Android") and GO_BACK not in commands)

    def confirmations(cursor):
        return [e["command"] for e in events()[cursor:] if e.get("command", "").startswith("update-confirm ")]

    def storage_row(expected, capacity=None, *, downloaded=False, choice=64):
        """A grouped form can create rows only as they scroll into view."""
        arguments = ["storage", "choice", choice] if capacity is None else ["storage", capacity]

        def read():
            return json.loads(observations.invoke(probe, env, manager, *arguments, reads=reads))

        def scroll(position):
            observations.invoke(probe, env, manager, position)
            return observations.observe(wait, f"Storage scroll to {position}", read,
                                        lambda row: abs(row["scroll"][0] - position) < 0.01)

        for step in range(11):
            row = scroll(step / 10)
            left, upper, right, lower = row["pane"]

            def visible(key):
                return (key in row and left <= row[key][0] < row[key][2] <= right
                        and upper <= row[key][1] < row[key][3] <= lower)

            if expected == "picker":
                check("data" not in row, f"Setup referred to saved data: {row}")
                if visible("picker") and visible("growth") and visible("available"):
                    check(row["picker"][3] <= row["growth"][1] and row["growth"][3] <= row["available"][1],
                          f"Storage advice overlaps the picker: {row}")
                    break
                continue
            check("picker" not in row, f"Unexpected storage picker: {row}")
            check(not {"growth", "available", "space-warning"}.intersection(row),
                  f"Storage advice without a picker: {row}")
            if downloaded and visible(expected) and visible("setup"):
                # A first download shows the folder name instead of "Saved with this instance".
                if expected == "unreadable":
                    check("capacity" not in row, f"Stale disk capacity after shutdown: {row}")
                check(row[expected][3] <= row["setup"][1], f"Storage below the setup footer: {row}")
                break
            if visible("images") and visible("setup"):
                # Only a complete scan with both neighbours visible can rule out a menu.
                top, bottom = row["images"][3], row["setup"][1]
                menus = [rect for key, rect in row.items() if key.startswith("menu-") and left <= rect[0] < right]
                check(top < bottom and not any(rect[1] < bottom and top < rect[3] for rect in menus),
                      f"Unexpected storage menu: {row}")
                if visible(expected) and top < row[expected][1] < bottom:
                    break
        else:
            raise RuntimeError(f"Storage never showed {expected}: {row}")
        print("Android storage", f"picker with available space for {choice} GB" if expected == "picker" else expected)
        scroll(0)

    wait("Status item", lambda: tool("status", manager))
    tool("menu", manager, "Set Up Android…")

    # A first install: the download makes the app's record, and the first start the disks.
    check(not list(support.glob("Instances/*/Instance.json")), "An instance already exists")
    with click("Download Android"):
        wait("Instance record", record)
        instance, = support.glob("Instances/*")
        wait("First download installed and selected", lambda: installed(instance, 1))
    check(not list(instance.glob("disks-*")), "The app made disks, which is the engine's work")
    if hosted:
        probe = home / "runtime-footer"
        subprocess.run(["swiftc", HERE / "runtime_footer.swift", "-o", probe], check=True)
        storage_row("picker")
        # Turning this on tries to start a saved instance. The first manual
        # start still has the approval from the download and must not ask twice.
        ready = "Keep Android Ready"
        if "✓ " + ready in wait("First setup menu", menu):
            tool("menu", manager, ready)
            wait("Keep Android Ready off before first start", lambda: menu().get(ready))
        tool("menu", manager, ready)
        wait("Keep Android Ready leaves setup for Start Android",
             lambda: (items := menu()).get("✓ " + ready) and items.get("Start Android"))
        check(not session.exists() and not list(instance.glob("disks-*")), "Automatic first start")
        tool("menu", manager, ready)
        wait("Keep Android Ready off again", lambda: menu().get(ready))
    tool("menu", manager, "Start Android")
    wait("First session", session.exists)
    check(runs(1), (state(), record()))
    # These simulated images have no system descriptor. Leave the fallback
    # allowance and room for updates out of the 64 GB total and round the disk down to whole GiB.
    check(state()["data-size"] == str(56 << 30), state())
    estimate = "Allowed 2000000000 bytes for Android system files. Reserved 1000000000 bytes for updates."
    check((instance / "engine.log").read_text().count(estimate) == 1, "Missing first-start size estimate")
    check(len(list(instance.glob("disks-*"))) == 1, "A first start makes one folder of disks")
    # The app keeps no copy of the images. The engine has its own.
    check(not (instance / "Images").exists(), "The app copied the images into the instance")

    problem = "Emulatte couldn’t read the status of this Android instance."

    @contextmanager
    def unreadable_on_exit():
        if not hosted:
            yield
            return
        capacity = state()["data-size"]
        storage_row("capacity", capacity, downloaded=True)
        unreadable = Path(f"{trace}.unreadable-{instance.name}")
        unreadable.touch(exist_ok=False)
        stack.callback(unreadable.unlink, missing_ok=True)
        yield
        wait("Unreadable disk after shutdown", lambda: enabled("Check Again")
             and any(problem in text for text in texts(presence=True)))
        storage_row("unreadable", capacity, downloaded=True)
        unreadable.unlink()
        with click("Check Again"):
            wait("Disk status recovered", lambda: "Check Again" not in buttons()
                 and not any(problem in text for text in texts()))
            storage_row("capacity", capacity, downloaded=True)

    with unreadable_on_exit():
        stop()

    # An update that Android confirms by answering with the new fingerprint.
    with install_update(2):
        wait("Update confirmed", lambda: runs(2))
    pending = [event for event in events() if event.get("pending") is True and "pid" in event]
    check(len(pending) == 1 and pending[0]["images"] == pending[0]["runtime"],
          "Starting the pending update could reinstall Android")
    check(state()["data-size"] == str(56 << 30), "The update changed the data disk size")
    check((instance / "engine.log").read_text().count(estimate) == 1, "The update planned another disk")
    confirms = confirmations(0)
    check(len(confirms) == 1, confirms)
    wait("Session after the update", session.exists)
    check(len(list(instance.glob("disks-*"))) == 1, "The old release stayed after the confirm")
    check("wentBack" not in record(), record())
    stop()

    # An update that fails verification at its first start. Nobody is asked.
    with install_update(3, "behaviour=refuse"):
        wait("Went back by itself", lambda: record().get("wentBack", {}).get("automatic") is True)
        check(record()["wentBack"]["identity"] == releases.identities[3], record())
    wait("Old release runs again", lambda: session.exists() and runs(2))
    wait("The app says that it went back",
         lambda: any("went back to the previous version" in text for text in texts(presence=True)))
    check(len(list(instance.glob("disks-*"))) == 1, "The refused release stayed")

    # Leave the same package open through the restart and the change of instance.
    if hosted:
        tool("open-package", manager, installer.FIXTURES / "install-time.apks")
        wait("Installer reviewed the package", lambda: installer.PACKAGE in texts(presence=True))
        with click("Install…"):
            wait("Android is waiting for an install decision",
                 lambda: installer.PROMPT in texts(presence=True)
                 and tool("focused-window", manager) == "Android System")
    stop(installing=hosted)
    if hosted:
        wait("Installer reports the interruption", lambda: installer.INTERRUPTED in texts(presence=True))
        observations.select_page(wait, tool, manager, "Android Runtime")

    # An update whose Android waits at its lock, so its service never answers.
    with install_update(4, "behaviour=locked"):
        observations.observe(wait, "Update waits", state,
                             lambda snapshot: snapshot["state"] == "pending" and snapshot.get("attempts") == "1"
                             and snapshot["started"] == "yes" and snapshot["previous-label"] == releases.identities[2]
                             and snapshot["label"] == releases.identities[4])

    def locked_update():
        return any("Unlock Android" in text for text in texts(presence=True)) and rollback_available(4)

    wait("Unlock offers Go Back in the library and menu", locked_update)
    if hosted:
        # Only a pending update takes the engineExited path on shutdown.
        with unreadable_on_exit():
            question = "Stop Android while it starts?"
            tool("menu", manager, "Stop Android")
            wait("Stop question during startup", lambda: tool("alert-ready", manager, "Stop Android", question))
            with observations.pressed(tool, "press", manager, "Stop Android", question):
                wait("Locked Android stopped", lambda: menu().get("Start Android") and enabled("Start Android"))
        tool("menu", manager, "Start Android")
        wait("The same update waits for unlock again", locked_update)
    tool("menu", manager, GO_BACK)
    with observations.pressed(tool, "press", manager, "Go Back"):
        wait("Went back by hand",
             lambda: record().get("wentBack", {}).get("identity") == releases.identities[4])
        check(record()["wentBack"]["automatic"] is False, record())
    wait("Old release runs once more", lambda: session.exists() and runs(2))
    wait("No way back after reverting", rollback_cleared)
    if hosted:
        check_installer("Install Again…", warning=True)
    stop()
    if hosted:
        check_installer("Start Android", warning=True)

    # Mark the simulated data disk beyond the bytes that Android writes at boot.
    disk = next(instance.glob("disks-*/userdata.img"))
    marker = b"a note from the first Android"
    with disk.open("r+b") as stream:
        stream.seek(1024)
        stream.write(marker)

    releases.publish(5)
    question = "Set up Android with an empty data disk?"
    with dialog("Set Up Another Android…", question):
        wait("Confirm another Android", lambda: tool("alert-ready", manager, "Set Up Android", question))
        wait("New instance names the saved 64 GB choice", lambda: any(
            "storage choice is 64 GB" in " ".join(text.split()) for text in texts(presence=True)))
    # The driver checks both in the same alert immediately before pressing.
    with observations.pressed(tool, "press", manager, "Set Up Android", question):
        wait("The new download keeps existing instances",
             lambda: question not in (shown := texts()) and any("open your existing apps" in text for text in shown))
    check(list(support.glob("Instances/*/Instance.json")) == [instance / "Instance.json"],
          "Unexpected instance before the second download")
    with click("Download Android"):
        second = wait("Second Android instance", lambda: next(
            (p.parent for p in support.glob("Instances/*/Instance.json") if p.parent != instance), None))
        wait("Second download installed and selected", lambda: installed(second, 5))
    if hosted:
        check_installer("Start Android", warning=False)
    tool("menu", manager, "Start Android")
    wait("Second Android running", session.exists)
    check(state(second)["label"] == releases.identities[5], state(second))
    check(state(instance)["label"] == releases.identities[2], state(instance))
    wait("Running instance cannot be changed or removed",
         lambda: selected(second.name, ready=False)
         and tool("button-state", manager, "Remove Instance…") == "disabled")
    if hosted:
        check_installer("Install…", warning=False)
        import launchers
        plum = home / "Applications/Emulatte" / launchers.key(second.name, *launchers.PLUM)
        launcher = wait("Second Android saved Plum's launcher",
                        lambda: next(plum.glob("*.app/Contents/MacOS/PlayerLauncher"), None))
    stop(second)

    if hosted:
        # Keep the download, instance record and launcher, but lose the engine's disks.
        info = plistlib.loads((launcher.parents[1] / "Info.plist").read_bytes())
        check(info["PlayerInstance"] == second.name and info["PlayerLabel"] == "Plum", info)
        storage_row("capacity", state(second)["data-size"], downloaded=True)
        saved_disks = home / "saved-disks"
        saved_disks.mkdir()
        disks, = second.glob("disks-*")
        for path in (disks, second / instances.MANIFEST):
            path.rename(saved_disks / path.name)
        note = second / "Instance.json"
        saved_record = note.read_bytes()
        engine_log = second / "engine.log"
        previous_log = engine_log.read_bytes()
        cursor = len(events())

        def still_stopped(expected_record=None, expected_log=previous_log):
            check(not session.exists() and len(events()) == cursor, "Android started without consent")
            found = engine_log.read_bytes() if engine_log.exists() else None
            check(found == expected_log, "The manager prepared a start without consent")
            check(instances.read(second) == ("none", None, None), "Disks appeared without consent")
            expected = saved_record if expected_record is None else expected_record
            check(note.read_bytes() == expected, "The instance record changed without consent")

        warning = "Android Runtime needs attention"
        changed = ("Emulatte couldn’t confirm this is the same Android folder. "
                   "Click Show in Finder to check it before trying again.")

        def storage_question(choice=128):
            still_stopped()
            shown = texts()
            return (question in shown and not {warning, changed}.intersection(shown)
                    and any(f"storage choice is {choice} GB" in " ".join(text.split()) for text in shown)
                    and tool("alert-ready", manager, "Set Up Android", question)
                    and tool("alert-ready", manager, "Cancel", question))

        def cancel_manual_start(choice):
            tool("menu", manager, "Start Android")
            wait(f"Start Android asks before creating a {choice} GB instance", lambda: storage_question(choice))
            with observations.pressed(tool, "press", manager, "Cancel", question):
                wait("Cancel kept the saved Android stopped",
                     lambda: question not in texts() and installed(second, 5))
                still_stopped()

        # The first start used the new download. It cannot authorise a second disk.
        cancel_manual_start(64)
        quit_manager()
        # Only a start creates the manager lock again here. A passive check doesn't.
        manager_lock = support / "Manager.lock"
        manager_lock.rename(saved_disks / manager_lock.name)
        # Borrow a different release so clearing a waiting update is visible
        # even on the first read after relaunch.
        saved_record = json.dumps(dict(record(second), waiting=record(instance)["release"])).encode()
        note.write_bytes(saved_record)
        images = support / "TestImageStore/Images"
        process = launch(program, dict(settings, selection=dict(id=second.name),
                                       images=images.as_uri(), requestedStorageGB=128), keep_ready=True)
        manager = process.pid
        wait("Status item", lambda: tool("status", manager))

        def automatic_start_finished():
            still_stopped()
            check(question not in texts(), "Keep Android Ready asked about an empty disk")
            return (manager_lock.is_file() and len(json.loads(tool("state", manager))["titles"]) == 1
                    and not json.loads(tool("sheets", manager))
                    and (items := menu()).get("✓ Keep Android Ready") and items.get("Start Android"))

        wait("Keep Android Ready tried to start and returned to stopped", automatic_start_finished)
        open_runtime()
        cancel_manual_start(128)

        def ask():
            wait("Second Android selected and stopped", lambda: installed(second, 5)
                 and not {question, warning, changed}.intersection(texts()))
            # Start can be enabled before the passive read finishes. The picker waits for its result.
            storage_row("picker", choice=128)
            still_stopped()
            child = start(launcher)
            wait("Plum asks before creating a disk with the saved 128 GB choice", storage_question)
            check(child.poll() is None, "Plum closed before confirmation")
            still_stopped()
            return child

        cancelled = ask()
        with observations.pressed(tool, "press", manager, "Cancel", question):
            wait("Cancel dismissed the question and closed Plum",
                 lambda: cancelled.poll() is not None and question not in texts())
            check(cancelled.returncode == 0, f"Plum exited with {cancelled.returncode}")
            still_stopped()

        # Restore a different diskless folder under the same UUID while the question is open.
        refused = ask()
        original = home / "before-restore"
        replacement = json.dumps(dict(record(second), name="Restored Android")).encode()
        second.rename(original)
        second.mkdir(mode=0o700)
        note.write_bytes(replacement)

        def refusal():
            still_stopped(replacement, expected_log=None)
            return (refused.poll() is not None and question not in (shown := texts())
                    and {warning, changed} <= set(shown) and "OK" in buttons(presence=True))

        with observations.pressed(tool, "press", manager, "Set Up Android", question):
            wait("The manager refused the restored folder and closed Plum", refusal)
            check(refused.returncode == 0, f"Plum exited with {refused.returncode}")
        tool("dismiss-alert", manager, changed, "OK")
        # Let the passive read after the failed start finish against the replacement.
        storage_row("picker", choice=128)
        still_stopped(replacement, expected_log=None)
        second.rename(home / "refused-restore")
        original.rename(second)

        accepted = ask()
        with observations.pressed(tool, "press", manager, "Set Up Android", question):
            wait("Plum opened on the selected Android", lambda: session.exists()
                 and json.loads(session.read_text())["instance"] == second.name
                 and any(event.get("launched") == "Plum" for event in events()[cursor:]))
            wait("Plum's window is on screen", lambda: (row := observations.windows(tool, accepted.pid)[0])
                 and row["count"] == 1 and row["title"] == info["CFBundleName"])
        check(runs(5, second) and state(second)["data-size"] == str(116 << 30),
              "Plum did not start the downloaded release with the confirmed storage size")
        stop(second, launcher=accepted)

    wait("Picker enabled after stopping", lambda: selected(second.name))
    tool("instance", manager, instance.name[:8])
    wait("The first Android offers the update again",
         lambda: selected(instance.name) and offered(5) and menu().get("Start Android"))
    tool("menu", manager, "Start Android")
    wait("First Android running again", session.exists)
    started = [event for event in events() if "pid" in event][-1]
    check(f"label={releases.identities[2]}" in started["state"].split(), started)
    check(started["images"] == started["runtime"], "Picking an installed Android passed setup images")
    check(len(list(support.glob("Instances/*"))) == 2, "Picking an instance created a third one")
    with disk.open("rb") as stream:
        stream.seek(1024)
        check(stream.read(len(marker)) == marker, "The original data disk was replaced")
    stop()

    # The other manager installs the update while this copy still shows release 2.
    # Leave no local package or waiting note. Only the signed manifest can repair it.
    (support / "TestImageStore/Images/installed.json").unlink()
    with (support / "Manager.lock").open("a") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        subprocess.run([sys.executable, "-B", ENGINE, "update", releases.folder / "images-5",
                        "--instance", instance, "--avb-key", releases.android,
                        "--label", releases.identities[5]], check=True, env=env)
        check("waiting" not in record(instance), record(instance))
        tool("menu", manager, "Start Android")
        message = "Another copy of Emulatte is managing this session."
        wait("The other manager blocked startup",
             lambda: {message, "Android Runtime needs attention"} <= set(texts(presence=True))
             and "OK" in buttons(presence=True))
        tool("dismiss-alert", manager, message, "OK")
        wait("The failed start refreshed the waiting release",
             lambda: record(instance).get("waiting", {}).get("identity") == releases.identities[5])
        check(not session.exists(), "Android started despite the other manager")
        check(len(list(instance.glob("disks-*"))) == 2, "Recovery confirmed without a guest")
    wait("The recovered update offers Go Back", lambda: rollback_available(5))

    # Refuse saves until the warning appears, then lose the retry's reply.
    # Check before Stop, since the manager also reads state on engine exit.
    unsaved = Path(f"{trace}.unsaved")
    unsaved.touch()
    Path(f"{trace}.drop-confirm").touch()
    tool("menu", manager, "Start Android")
    wait("The manager explains why it will retry",
         lambda: any("Emulatte keeps trying" in text for text in texts(presence=True)))
    check(disk.parent.exists() and state(instance)["state"] == "pending", "Lost the rollback copy")
    # The rename publishes the new manifest, but cleanup must wait for the folder to sync.
    unsynced = Path(f"{trace}.unsynced")
    unsynced.touch()
    unsaved.unlink()
    wait("The restored note allows guest confirmation",
         lambda: any("droppedConfirm" in event for event in events()))
    check(disk.exists() and (disk.parent / instances.TICKET).stat().st_size,
          "The engine removed the old disks or their ticket before the manifest was safe")
    wait("The manager recognised the update despite the lost reply",
         lambda: session.exists() and runs(5, instance))
    wait("Update confirmed in the library and menu",
         lambda: "Android is up to date." in (shown := " ".join(texts()))
         and "Emulatte keeps trying" not in shown and rollback_cleared())
    check(record(second)["id"] == second.name and "waiting" not in record(second), record(second))
    unsynced.unlink()
    before_stop = len(events())
    stop()
    check(any(e.get("command") == "resume" for e in events()[before_stop:]),
          "Losing the confirmation reply disconnected the manager")

    partials = [instance / f"{name}.partial{suffix}" for name in (instances.MANIFEST, instances.TICKET)
                for suffix in ("", ".1")]
    for path in partials:
        path.write_bytes(b"unfinished")
    try:
        instances.update(instance, releases.folder / "images-2", releases.android, "older")
    except instances.Refusal as refusal:
        check(refusal.code == 78 and refusal.word == "rollback", refusal)
    else:
        raise AssertionError("The simulator accepted an older release")
    check(disk.exists() and all(path.read_bytes() == b"unfinished" for path in partials),
          "A refused update cleaned up after an earlier command")

    # The guest answers with the right fingerprint but never reports reaching its data.
    missing = Path(f"{trace}.no-data")
    missing.touch()
    cursor = len(events())
    with install_update(6):
        wait("Missing data milestone keeps Go Back in the library and menu",
             lambda: session.exists() and rollback_available(6)
             and any("didn’t report reaching its data disk" in text and "Restart Android to try again" in text
                     for text in texts(presence=True)))
    check(state(instance)["state"] == "pending", state(instance))
    check(not disk.parent.exists() and not any(path.exists() for path in partials),
          "Installing release 6 did not finish cleanup")
    stop()
    missing.unlink()
    confirms = confirmations(cursor)
    check(len(confirms) == 2 and confirms[0] == confirms[1], confirms)
    wait("Picker ready after stopping", lambda: selected(instance.name))
    tool("instance", manager, second.name[:8])
    wait("The other instance has no waiting update",
         lambda: selected(second.name) and GO_BACK not in buttons() and GO_BACK not in menu())
    with instances.lock(instance):
        tool("instance", manager, instance.name[:8])
        wait("Another engine holds the pending update",
             lambda: selected(instance.name) and any("is using this Android instance" in text for text in texts())
             and GO_BACK not in buttons() and GO_BACK not in menu())
    wait("Go Back returns when the engine lets go", lambda: rollback_available(6))

    # Replace the previous disk folder after the engine has opened both releases.
    early = Path(f"{trace}.early")
    early.touch()
    cursor = len(events())
    tool("menu", manager, "Start Android")
    wait("The running engine received a confirmation", lambda: confirmations(cursor))
    previous = instances.disks(instance, int(state(instance)["previous"]))
    replace_disk(previous)
    wait("Changing the previous disk folder stops Android",
         lambda: not session.exists() and enabled("Check Again") and menu().get("Start Android")
         and any("Emulatte stopped Android." in text for text in texts(presence=True)))
    early.unlink()
    check(state(instance).get("reason") == "replaced-disks", state(instance))
    seed = (instance / instances.IDENTITY).read_bytes()
    manifest = (instance / instances.MANIFEST).read_bytes()
    name = record(instance)["name"]
    if name == record(second)["name"]:
        name += f" · {instance.name[:8]}"
    question = f"Is {name} a copy or the original?"

    def ask_origin():
        tool("menu", manager, "Start Android")
        wait("The question distinguishes a restored Android from a copy",
             lambda: all(tool("alert-ready", manager, action, question)
                         for action in ("Cancel", "Open as Original", "Open as Copy"))
             and any("new device identifiers" in text for text in texts(presence=True)))

    ask_origin()
    with observations.pressed(tool, "press", manager, "Cancel", question):
        wait("Cancel leaves both folders unapproved",
             lambda: question not in texts() and menu().get("Start Android") and enabled("Check Again"))
    check(not session.exists() and state(instance).get("reason") == "replaced-disks"
          and (instance / instances.MANIFEST).read_bytes() == manifest
          and (instance / instances.IDENTITY).read_bytes() == seed, "Cancel changed the restored Android")

    # On the next boot, the guest answers before the engine can confirm the start or data.
    delayed = Path(f"{trace}.delayed-confirm")
    delayed.touch()
    cursor = len(events())
    ask_origin()
    with observations.pressed(tool, "press", manager, "Open as Original", question):
        wait("The engine catches up to the guest", lambda: session.exists() and runs(6, instance))
    confirms = confirmations(cursor)
    check(len(confirms) == 3 and len(set(confirms)) == 1, confirms)
    check((instance / instances.IDENTITY).read_bytes() == seed, "Opening the original changed its identity")
    check(not previous.exists(), "The previous disks survived confirmation")
    delayed.unlink()
    stop()
    quit_manager()
    starts = [event for event in events() if "pid" in event]
    for event in starts:
        runtime = Path(event["runtime"]).resolve()
        check(not runtime.is_relative_to(Path(event["instance"]).resolve()),
              f"The app passed --runtime inside --instance: {event}")
    # Only the automatic revert names a disk. The simulator checked its number under vm.lock.
    guards = [event["ifUnstarted"] for event in events() if "ifUnstarted" in event]
    check(len(guards) == 2 and guards[0] is not None and guards[1] is None, guards)
    print("Engine starts", [(event["behaviour"], event["pending"]) for event in starts])
    # Release 1, release 2 as an update, release 2 again after the refused one,
    # release 4 (twice on the hosted Mac) and release 2 after the way back. The refused
    # release never got as far as running. Then come the second instance (twice on the hosted Mac),
    # the original one again, the update recovered from the manifest and three starts of release 6.
    locked_starts = [True, True] if hosted else [True]
    second_starts = [False, False] if hosted else [False]
    check([event["pending"] for event in starts] ==
          [False, True, False, *locked_starts, False, *second_starts, False, True, True, True, True], starts)

    # Keep the selection and permission in the same persistent domain.
    # Launch arguments take precedence over changes made in the library.
    offline = home / "sharing"
    first, other = sharing_instances(offline, releases)
    guest = str(uuid4()).upper()
    permission = f"accessibilitySharing.{first}.{guest}"
    revoked = f"accessibilitySharing.{other}.{guest}"
    revision = str(uuid4()).upper()
    # A separate attached guest cannot confirm its permission until Settings recovers.
    peer = Simulator(home.parent / "peer", faults={"status_unavailable"})
    attached = f"accessibilitySharing.attached.{peer.accessibility_instance.upper()}"
    attached_revision = peer.accessibility_revision.upper()
    trace = output / "set-aside.jsonl" if hosted else offline / "engine.jsonl"
    env = dict(env, HOME=str(offline), CFFIXED_USER_HOME=str(offline), SMOKE_TRACE=str(trace))
    # Keep a non-default setup choice while working with two existing disks.
    configuration = json.dumps(dict(settings, selection=dict(id=first), requestedStorageGB=128)).encode()
    executable, saved = sharing_manager(program, offline, env, stack, {
        "testRuntimeConfiguration": configuration, permission: revision, revoked: "revoked",
        attached: attached_revision,
    })
    sharing_session = offline / "Library/Application Support/Emulatte/Session.json"
    folder = sharing_session.parent / "Instances" / first
    before = record(folder)
    with quit_walk.hold(trace, folder) as check_quit:
        process = launch(executable)
        manager = process.pid
        wait("Status item before quitting during a state check", lambda: tool("status", manager))
        check_quit(manager, wait, quit_manager)
    check(not trace.exists() and not sharing_session.exists() and record(folder) == before,
          "Quitting during the state check started Android or changed the instance")
    hidden = interrupted_update(folder, releases)
    ticket = hidden / instances.TICKET
    ticket.write_bytes(b"different")
    check(state(folder).get("leftover") == hidden.name, state(folder))
    with instances.lock(folder):
        process = launch(executable)
        manager = process.pid
        print(f"Started the manager for stopped Android instances, pid {manager}")
        wait("Status item", lambda: tool("status", manager))
        open_runtime()
        actions = ("Rename Instance…", "Remove Instance…")
        wait("The engine lock disables changes to the selected instance",
             lambda: selected(first) and any("is using this Android instance" in text for text in texts())
             and all(tool("button-state", manager, action) == "disabled" for action in actions))
        held_row = f"Move \u2068{before['name']}\u2069 · {first[:8]} to Trash…"
        with click("Manage Instances"):
            wait("The held instance also has a disabled removal button in the list",
                 lambda: tool("button-state", manager, held_row) == "disabled")
        with click("Hide Instance List"):
            wait("The held row closed", lambda: "Manage Instances" in (names := buttons()) and held_row not in names)
    wait("After the engine lets go, the warning names the hidden folder",
         lambda: all(enabled(action) for action in actions) and enabled("Show in Finder")
         and enabled("Check Again") and any(hidden.name in text for text in texts(presence=True)))
    check(ticket.read_bytes() == b"different" and record(folder) == before,
          "Inspecting the hidden folder changed its ticket or the instance record")
    hidden.rename(offline / "checked")
    with click("Check Again"):
        wait("Moving the inspected folder clears the warning",
             lambda: "Check Again" not in buttons() and not any(hidden.name in text for text in texts())
             and state(folder)["state"] == "confirmed")
    wait("Saved test configuration loaded", lambda: menu().get("Start Android"))

    def selection(choices):
        return json.loads(choices["testRuntimeConfiguration"]).get("selection")

    def sharing(identifier, expected):
        choices = saved()
        key = permission if identifier == first else revoked
        if (selection(choices) != {"id": identifier} or choices.get(key) != expected
                or not selected(identifier) or not enabled("Start Android")):
            return False
        if expected == revision:
            return enabled(STOP_SHARING) and SHARING_OFF not in texts()
        return STOP_SHARING not in buttons() and SHARING_OFF in texts(presence=True)

    def select(identifier, expected):
        tool("instance", manager, identifier[:8])
        wait(f"Sharing for {identifier}", lambda: sharing(identifier, expected))

    def decisions(attached_choice):
        choices = saved()
        return (choices.get(permission) == "denied" and choices.get(revoked) == "revoked"
                and choices.get(attached) == attached_choice)

    wait("The first instance offers withdrawal", lambda: sharing(first, revision))
    select(other, "revoked")
    select(first, revision)
    with click(STOP_SHARING):
        wait("Withdrew permission while stopped",
             lambda: sharing(first, "denied") and decisions(attached_revision))
    select(other, "revoked")
    select(first, "denied")
    wait("Saved separate offline permissions", lambda: decisions(attached_revision))
    quit_manager()
    choices = saved()
    check(choices.get(permission) == "denied" and choices.get(revoked) == "revoked",
          "Withdrawal did not preserve the two instances' separate decisions")
    check(not trace.exists() and not sharing_session.exists(),
          "The manager started Android during offline withdrawal")

    # With VoiceOver and Switch Control off, Settings may only inspect the attached guest.
    check(choices.get(attached) == attached_revision, "Offline withdrawal changed an unrelated permission")
    peer.runtime.mkdir(mode=0o700)
    stack.enter_context(peer)

    @contextmanager
    def connect_peer():
        nonlocal manager, process
        process = launch(executable, dict(settings, mode="attach", activeRuntime=peer.runtime.as_uri()))
        manager = process.pid
        wait("Status item", lambda: tool("status", manager))
        open_runtime()
        wait("Offline choices survived restart", lambda: decisions(attached_revision))
        wait("Button Connect", lambda: enabled("Connect"))
        # Ignore any status requests during startup or while opening Settings.
        with peer.lock:
            cursor = len(peer.operations)
        with observations.pressed(tool, "click", manager, "Connect"):
            yield cursor

    with connect_peer() as connect:
        observations.observe(
            wait, "Settings explains the unavailable check", lambda: texts(presence=True),
            lambda shown: ("Android couldn’t confirm sharing permission. Emulatte keeps trying. "
                           "If this continues, restart Android.") in shown and "a11y.status" in peer.operations[connect:])
    check(saved().get(attached) == attached_revision, "A failed check withdrew permission")
    with peer.lock:
        peer.faults.remove("status_unavailable")
    observations.observe(
        wait, "Settings recovers the idle approval", lambda: (texts(presence=True), buttons(presence=True)),
        lambda view: "Sharing is allowed and will resume when you turn on VoiceOver or Switch Control."
        in view[0] and STOP_SHARING in view[1])
    quit_manager()

    # Even a matching revision cannot override Android's revocation.
    with peer.lock:
        peer.faults.add("revoked")
    withdrawn = ("Sharing was turned off in Android, so turn on VoiceOver or Switch Control "
                 "and allow sharing here to resume.")
    sharing_buttons = {STOP_SHARING, "Share Android Text and Controls…", "Withdraw Saved Permission",
                       "Don’t Allow", "Allow"}

    def revoked_guest():
        if not sharing_session.exists():
            return False
        check("accessibilityGrant" not in json.loads(sharing_session.read_text()),
              "The manager published a grant for a revoked guest")
        return "a11y.status" in peer.operations[reconnect:] and decisions("revoked")

    with connect_peer() as reconnect:
        observations.observe(
            wait, "Android Runtime recognised Android's revocation", lambda: (texts(), buttons()),
            lambda view: withdrawn in view[0] and "Disconnect" in view[1]
            and sharing_buttons.isdisjoint(view[1]) and revoked_guest())
    observations.select_page(wait, tool, manager, "Sharing")
    observations.observe(
        wait, "Sharing also shows the withdrawal", lambda: (texts(), buttons()),
        lambda view: withdrawn in view[0] and "Disconnect" not in view[1]
        and sharing_buttons.isdisjoint(view[1]) and revoked_guest())
    quit_manager()
    requests = [op for op in peer.operations if op.startswith("a11y.")]
    check(set(requests) == {"a11y.status"}, f"Unexpected accessibility requests: {requests}")
    choices = saved()
    check(choices.get(attached) == "revoked" and choices.get(permission) == "denied"
          and choices.get(revoked) == "revoked", "The manager lost the separate sharing decisions")

    # A third, old-layout instance has no Instance.json and cannot be selected.
    legacy = sharing_session.parent / "Instances" / str(uuid4()).upper()
    legacy.mkdir(mode=0o700)
    marker = legacy / "userdata.img"
    marker.write_bytes(b"old disk")
    dated, sibling = set_aside_instances(legacy.parent, first, releases)
    dated_record = record(dated)
    sibling_record = record(sibling)
    if hosted:
        capacity = state(folder)["data-size"]
        # Fail the saved selection's first read before the manager can cache its size.
        unreadable = Path(f"{trace}.unreadable-{first}")
        unreadable.touch(exist_ok=False)
        stack.callback(unreadable.unlink, missing_ok=True)
    process = launch(executable)
    manager = process.pid
    wait("Status item", lambda: tool("status", manager))
    open_runtime()
    before = record(folder)

    def still_selected():
        return selected(first) and selection(saved()) == {"id": first}

    if hosted:
        wait("Saved instance status unreadable", lambda: still_selected() and enabled("Check Again")
             and any(problem in text for text in texts(presence=True)))
        storage_row("unreadable", capacity)
        unreadable.unlink()
        with click("Check Again"):
            wait("Saved instance status recovered", lambda: still_selected() and "Check Again" not in buttons()
                 and not any(problem in text for text in texts()))
            storage_row("capacity", capacity)

    def show_instances(*commands):
        wait("Folder commands hidden before Manage Instances",
             lambda: "Manage Instances" in (names := buttons()) and set(commands).isdisjoint(names)
             and enabled("Manage Instances"))
        return observations.pressed(tool, "click", manager, "Manage Instances")

    name = f"\u2068Android\u2069 · {legacy.name[:8]}"
    reveal = f"Show {name} in Finder"
    remove = f"Move {name} to Trash…"
    with show_instances(reveal, remove):
        observations.observe(wait, "Both commands belong to the older folder", lambda: buttons(presence=True),
                             lambda labels: {reveal, remove} <= set(labels))
    # AX can press Manage Instances while Finder is still in front. Bring
    # the library forward and verify its PID before asking Finder to open.
    if hosted:
        tool("hid", "focus", manager)
    else:
        tool("menu", manager, "Open Library")
    wait("Library ready to reveal the folder", lambda: enabled(reveal) and tool("focused-window", manager))
    with observations.pressed(tool, "click", manager, reveal):
        observations.observe(wait, "The row opened the Finder", lambda: tool("frontmost"),
                             lambda app: app == "com.apple.finder")
    tool("menu", manager, "Open Library")
    wait("The original instance is still selected after Show in Finder",
         lambda: still_selected() and enabled(remove))
    question = f"Move {name} to the Trash?"
    for choice in ("Cancel", "Move to Trash"):
        with dialog(remove, question):
            observations.observe(wait, "The question names the older folder and its size",
                                 lambda: texts(presence=True),
                                 lambda labels: question in labels and any(
                                     "older layout" in text and "on this Mac." in text for text in labels))
        tool("dismiss-alert", manager, question, choice)
        if choice == "Cancel":
            wait("Cancel kept both the old disk and the selection",
                 lambda: question not in texts() and still_selected()
                 and enabled(remove) and marker.read_bytes() == b"old disk")
    wait("Only the unselected older folder left the list",
         lambda: not legacy.exists() and still_selected() and remove not in buttons()
         and record(folder) == before and saved().get(permission) == "denied")
    dated_name = f"\u2068Games\u2069 · {first[:8]} · Set aside 2026-12-24 10:30:00"
    sibling_name = dated_name.replace("12-24", "12-25")
    move_dated = f"Move {dated_name} to Trash…"
    move_sibling = f"Move {sibling_name} to Trash…"
    observations.observe(wait, "Dates distinguish both copies from the selected instance",
                         lambda: buttons(presence=True),
                         lambda labels: {f"Show {dated_name} in Finder", move_dated, move_sibling} <= set(labels))
    question = f"Move {dated_name} to the Trash?"
    for choice in ("Cancel", "Move to Trash"):
        with dialog(move_dated, question):
            observations.observe(wait, "The date, size and both versions appear in the question",
                                 lambda: texts(presence=True),
                                 lambda labels: question in labels and any(
                                     "Both Android versions" in text and "on this Mac." in text for text in labels))
        tool("dismiss-alert", manager, question, choice)
        if choice == "Cancel":
            wait("Cancel kept the dated folder and its waiting update",
                 lambda: question not in texts() and still_selected() and record(dated) == dated_record
                 and state(dated)["state"] == "pending")
    wait("Only the named dated folder moved to the Trash",
         lambda: not dated.exists() and still_selected() and move_dated not in buttons()
         and move_sibling in buttons(presence=True) and record(sibling) == sibling_record
         and record(folder) == before and saved().get(permission) == "denied")

    def manageable(note):
        return (selected(note["id"], name=note["name"]) and enabled("Rename Instance…")
                and enabled("Remove Instance…") and selection(saved()) == {"id": note["id"]})

    def hide_instances(note):
        with click("Hide Instance List"):
            wait("Instance list closed", lambda: "Manage Instances" in (names := buttons())
                 and "Hide Instance List" not in names and manageable(note))

    hide_instances(before)
    wait("Saved instance ready to rename", lambda: decisions("revoked") and manageable(before))
    rename = f"Rename \u2068{before['name']}\u2069 · {first[:8]}?"
    with dialog("Rename Instance…", rename):
        wait("Rename names the selected instance",
             lambda: rename in texts(presence=True) and tool("name-value", manager) == before["name"])
    reading = "کتاب\u200cها"
    too_long = "👨‍👩‍👧" * 90
    tool("instance-name", manager, too_long)
    wait("Entire overlong name in the field", lambda: tool("name-value", manager) == too_long)
    tool("dismiss-alert", manager, rename, "Rename")
    message = "Choose a shorter name. This name takes more than 1,024 bytes."
    wait("Rename explains the byte limit", lambda: message in texts(presence=True))
    tool("dismiss-alert", manager, message, "OK")
    check(record(folder) == before, "Rename saved only part of the name")
    with dialog("Rename Instance…", rename):
        wait("Rename kept the original name",
             lambda: rename in texts(presence=True) and tool("name-value", manager) == before["name"])
    tool("instance-name", manager, reading)
    wait("New name in the field", lambda: tool("name-value", manager) == reading)
    tool("dismiss-alert", manager, rename, "Rename")
    renamed = dict(before, name=reading)
    wait("Only the name changed",
         lambda: record(folder) == renamed and rename not in texts() and manageable(renamed))

    def remove_question(name, identifier):
        title = f"Move \u2068{name}\u2069 · {identifier[:8]} to the Trash?"
        with dialog("Remove Instance…", title):
            wait("Removal names the instance and shows space",
                 lambda: title in (shown := texts(presence=True)) and any("on this Mac." in text for text in shown))
        return title

    question = remove_question(reading, first)
    tool("dismiss-alert", manager, question, "Cancel")
    wait("Cancelled removal", lambda: question not in texts() and manageable(renamed))
    check(record(folder) == renamed and saved().get(permission) == "denied",
          "Cancel changed the instance or its consent")
    tool("dismiss-alert", manager, remove_question(reading, first), "Move to Trash")
    remaining = folder.parent / other
    last = record(remaining)
    wait("Removed only the first instance and selected the other",
         lambda: not folder.exists() and sibling.exists() and (choices := saved()).get(permission) == "denied"
         and choices.get(revoked) == "revoked" and manageable(last))
    with show_instances(move_sibling):
        wait("Last dated copy is available", lambda: enabled(move_sibling))
    question = f"Move {sibling_name} to the Trash?"
    with dialog(move_sibling, question):
        wait("Removal names the last dated copy", lambda: question in texts(presence=True))
    tool("dismiss-alert", manager, question, "Move to Trash")
    wait("Removing the last dated copy cleared only its own decision",
         lambda: not sibling.exists() and permission not in (choices := saved())
         and choices.get(revoked) == "revoked" and manageable(last))
    hide_instances(last)
    tool("dismiss-alert", manager, remove_question(last["name"], other), "Move to Trash")
    wait("Removing the last instance returns to setup",
         lambda: not remaining.exists() and revoked not in (choices := saved()) and not selection(choices)
         and "Set up Android" in texts(presence=True) and enabled("Choose Android Folder…")
         and "Download Android" in (names := buttons()) and "Remove Instance…" not in names)
    if hosted:
        import set_aside
        storage_row("picker", choice=128)
        set_aside.walk(manager, tool, wait, sharing_session, events, selected, enabled)
    quit_manager()
