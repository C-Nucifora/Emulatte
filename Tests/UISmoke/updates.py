"""Walk setup, Android updates, instance selection and accessibility sharing through the built app.

The app downloads signed packages of made-up images from a folder, which a
development build accepts in place of a server. The simulated engine keeps the
instance as the real one does. See README.md for what a pass means.
"""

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

import instances
import observations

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


def interrupt_update(instance, images, key, *, hidden):
    """Stop after the simulator records the folder, before or after it gives it a ticket."""
    with patch.object(instances, "issue" if hidden else "copy_system", side_effect=KeyboardInterrupt):
        try:
            instances.update(instance, images, key, "interrupted")
        except KeyboardInterrupt:
            return
    raise AssertionError("The update never reached the interruption")


def replace_disk(folder):
    """Keep all the files, including the sparse data disk, but give the folder a new inode."""
    original = folder.rename(folder.with_name("." + folder.name + ".original"))
    folder.mkdir(mode=0o700)
    for file in original.iterdir():
        file.rename(folder / file.name)
    return original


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


def sharing_manager(program, home, env, stack, choices):
    """Give the disposable manager its own writable UserDefaults domain."""
    # CFFIXED_USER_HOME moves the instance folders. A plist written there
    # directly need not be what the macOS preferences service sees.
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


def walk(driver, program, output, home, stack):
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

    def tool(*args):
        return observations.invoke(driver, env, *args)

    # A test image source keeps settings of its own. These name the engine and the key.
    settings = dict(mode="managed", executable=ENGINE.as_uri(), avbKey=releases.android.as_uri(),
                    cpus=4, memoryMiB=4096, displayWidth=720, displayHeight=1280, refreshRate=60)

    def launch(executable, configuration=None):
        arguments = []
        if configuration is not None:
            arguments = ["-testRuntimeConfiguration", "<" + json.dumps(configuration).encode().hex() + ">"]
        child = subprocess.Popen(
            [executable, "--wake", *arguments, "-pauseAfterLastApp", "NO"],
            env=env, stdout=log, stderr=log)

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

    def buttons():
        return json.loads(tool("buttons", manager))

    def texts():
        return json.loads(tool("texts", manager))

    def wait(description, test, seconds=60):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            check(process.poll() is None, f"The manager exited early with {process.returncode}")
            try:
                result = test()
            except observations.Unavailable:
                result = None
            if result:
                print(description, result if isinstance(result, (str, int, bool)) else "")
                return result
            time.sleep(0.2)
        print("Buttons at timeout", buttons())
        print("Texts at timeout", texts())
        raise TimeoutError(description)

    def click(title):
        wait(f"Button {title}", lambda: title in buttons())
        try:
            tool("click", manager, title)
        except subprocess.CalledProcessError:
            print("Text beside the button", texts())
            raise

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

    def stop(active=None):
        # Each boot publishes its own session, independent of the instance UUID.
        active = active or instance
        check(UUID(record(active)["id"]) == UUID(active.name), record(active))
        boot = UUID(json.loads(session.read_text())["id"])
        check(boot != UUID(active.name) and boot not in sessions, f"Reused UUID {boot}")
        sessions.add(boot)
        tool("menu", manager, "Stop Android")
        wait("Android stopped", lambda: not session.exists() and events()[-1].get("stopped"))
        wait("Start offered again", lambda: "Start Android" in json.loads(tool("items", manager)))

    def install_update(sequence, words=""):
        releases.publish(sequence, words)
        click("Check for Updates")
        click("Install Update")

    wait("Status item", lambda: tool("status", manager))
    tool("menu", manager, "Set Up Android…")

    # A first install: the download makes the app's record, and the first start the disks.
    click("Download Android")
    wait("Instance record", record)
    check(record()["release"]["sequence"] == 1, record())
    check(record()["release"]["identity"] == releases.identities[1], record())
    instance, = support.glob("Instances/*")
    check(UUID(instance.name) == UUID(record()["id"]), record())
    check(not list(instance.glob("disks-*")), "The app made disks, which is the engine's work")
    wait("Start offered", lambda: "Start Android" in json.loads(tool("items", manager)))
    tool("menu", manager, "Start Android")
    wait("First session", session.exists)
    check(runs(1), (state(), record()))
    check(state()["data-size"] == str(64 << 30), state())
    check(len(list(instance.glob("disks-*"))) == 1, "A first start makes one folder of disks")
    # The app keeps no copy of the images. The engine has its own.
    check(not (instance / "Images").exists(), "The app copied the images into the instance")
    stop()

    # An update that Android confirms by answering with the new fingerprint.
    install_update(2)
    wait("Update confirmed", lambda: runs(2))
    confirms = [e["command"] for e in events() if str(e.get("command", "")).startswith("update-confirm")]
    check(len(confirms) == 1, confirms)
    wait("Session after the update", session.exists)
    check(len(list(instance.glob("disks-*"))) == 1, "The old release stayed after the confirm")
    check("wentBack" not in record(), record())
    stop()

    # An update that fails verification at its first start. Nobody is asked.
    install_update(3, "behaviour=refuse")
    wait("Went back by itself", lambda: record().get("wentBack", {}).get("automatic") is True)
    check(record()["wentBack"]["identity"] == releases.identities[3], record())
    wait("Old release runs again", lambda: session.exists() and runs(2))
    wait("The app says that it went back",
         lambda: any("went back to the previous version" in text for text in texts()))
    check(len(list(instance.glob("disks-*"))) == 1, "The refused release stayed")
    stop()

    # An update whose Android waits at its lock, so its service never answers.
    install_update(4, "behaviour=locked")
    wait("Update waits", lambda: state()["state"] == "pending" and state().get("attempts") == "1")
    check(state()["started"] == "yes", state())
    check(state()["previous-label"] == releases.identities[2], state())
    wait("The app asks for the unlock", lambda: any("Unlock Android" in text for text in texts()))
    check(GO_BACK in json.loads(tool("items", manager)), "No way back in the menu")
    check(GO_BACK in buttons(), "No way back in the library")
    tool("menu", manager, GO_BACK)
    tool("press", manager, "Go Back")
    wait("Went back by hand",
         lambda: record().get("wentBack", {}).get("identity") == releases.identities[4])
    check(record()["wentBack"]["automatic"] is False, record())
    wait("Old release runs once more", lambda: session.exists() and runs(2))
    check(GO_BACK not in json.loads(tool("items", manager)), "A way back with nothing waiting")
    stop()

    # Mark the simulated data disk beyond the bytes that Android writes at boot.
    disk = next(instance.glob("disks-*/userdata.img"))
    marker = b"a note from the first Android"
    with disk.open("r+b") as stream:
        stream.seek(1024)
        stream.write(marker)

    releases.publish(5)
    tool("open-dialog", manager, "Set Up Another Android…")
    tool("press", manager, "Set Up Android")
    wait("The new download keeps existing instances",
         lambda: any("open your existing apps" in text for text in texts()))
    click("Download Android")
    second = wait("Second Android instance", lambda: next(
        (p.parent for p in support.glob("Instances/*/Instance.json") if p.parent != instance), None))
    wait("Second instance selected", lambda: "Start Android" in json.loads(tool("items", manager)))
    tool("menu", manager, "Start Android")
    wait("Second Android running", session.exists)
    check(state(second)["label"] == releases.identities[5], state(second))
    check(state(instance)["label"] == releases.identities[2], state(instance))
    wait("Picker disabled while running", lambda: tool("instance", manager) == "disabled")
    check("Remove Instance…" in buttons() and not tool("enabled-button", manager, "Remove Instance…"),
          "The running Android can be removed")
    stop(second)

    wait("Picker enabled after stopping", lambda: tool("instance", manager) == "enabled")
    tool("instance", manager, instance.name[:8])
    wait("The first Android offers the update again", lambda: "Install Update" in buttons())
    tool("menu", manager, "Start Android")
    wait("First Android running again", session.exists)
    started = [event for event in events() if "pid" in event][-1]
    check(f"label={releases.identities[2]}" in started["state"].split(), started)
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
             lambda: {message, "Android Runtime needs attention"} <= set(texts()) and "OK" in buttons())
        try:
            tool("dismiss-alert", manager, message, "OK")
        except subprocess.CalledProcessError:
            print("Buttons after the failed dismissal", buttons())
            print("Texts after the failed dismissal", texts())
            raise
        wait("The failed start refreshed the waiting release",
             lambda: record(instance).get("waiting", {}).get("identity") == releases.identities[5])
        check(not session.exists(), "Android started despite the other manager")
        check(len(list(instance.glob("disks-*"))) == 2, "Recovery confirmed without a guest")
    wait("The recovered update offers Go Back", lambda: GO_BACK in buttons())
    check(GO_BACK in json.loads(tool("items", manager)), "No way back in the menu")

    # Refuse saves until the warning appears, then lose the retry's reply.
    # Check before Stop, since the manager also reads state on engine exit.
    unsaved = Path(f"{trace}.unsaved")
    unsaved.touch()
    Path(f"{trace}.drop-confirm").touch()
    tool("menu", manager, "Start Android")
    wait("The manager explains why it will retry",
         lambda: any("Emulatte keeps trying" in text for text in texts()))
    check(disk.parent.exists() and state(instance)["state"] == "pending", "Lost the rollback copy")
    # The manifest rename succeeds, but the folder cannot sync. Cleanup has to wait.
    unsynced = Path(f"{trace}.unsynced")
    unsynced.touch()
    unsaved.unlink()
    wait("The restored note allows guest confirmation",
         lambda: any("droppedConfirm" in event for event in events()))
    check(disk.exists() and (disk.parent / "ticket").stat().st_size,
          "The engine removed disks before the manifest was safe")
    wait("The manager recognised the update despite the lost reply",
         lambda: session.exists() and runs(5, instance))
    wait("The library no longer offers Go Back",
         lambda: "Stop" in (names := buttons()) and GO_BACK not in names)
    wait("The success message replaced the retry notice",
         lambda: "Android is up to date. You can no longer go back." in (shown := " ".join(texts()))
         and "Emulatte keeps trying" not in shown)
    items = json.loads(tool("items", manager))
    check("Stop Android" in items and GO_BACK not in items, items)
    check(record(second)["id"] == second.name and "waiting" not in record(second), record(second))
    unsynced.unlink()
    before_stop = len(events())
    stop()
    check(any(e.get("command") == "resume" for e in events()[before_stop:]),
          "Losing the confirmation reply disconnected the manager")

    # A refusal leaves the earlier interrupted work alone, even after copying the images.
    partials = [instance / (name + suffix) for name in ("instance.manifest.partial", "ticket.partial")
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

    # A matching guest cannot confirm an update if its data milestone never comes.
    fixture = Path(f"{trace}.instance")
    fixture.write_text("missing")
    install_update(6)
    wait("An image without a data milestone keeps both versions",
         lambda: any("didn’t report reaching its data disk" in text
                     and "Restart Android to try again" in text for text in texts()))
    check(state(instance)["state"] == "pending" and GO_BACK in buttons(), state(instance))
    check(not disk.parent.exists() and not any(path.exists() for path in partials),
          "The successful update did not finish cleanup")
    stop()
    wait("Picker ready after stopping", lambda: tool("instance", manager) == "enabled")
    tool("instance", manager, second.name[:8])
    wait("The other instance has no waiting update",
         lambda: tool("instance", manager) == "enabled" and GO_BACK not in buttons())
    with instances.lock(instance):
        tool("instance", manager, instance.name[:8])
        wait("Another engine holds the waiting update",
             lambda: any("The engine is using this Android instance" in text for text in texts()))
        check(GO_BACK not in buttons() and GO_BACK not in json.loads(tool("items", manager)),
              "Go Back was offered for an instance in use")
    wait("Go Back returns automatically when the engine lets go", lambda: GO_BACK in buttons())

    # Keep confirmation waiting while a restore changes the folder of the previous release.
    early = Path(f"{trace}.early")
    early.touch()
    previous = len(events())
    tool("menu", manager, "Start Android")
    wait("The running engine has opened both versions",
         lambda: any(e.get("command", "").startswith("update-confirm ") for e in events()[previous:]))
    old = instances.disks(instance, int(state(instance)["previous"]))
    original = replace_disk(old)
    wait("Changing a disk folder stops Android",
         lambda: not session.exists() and any("Emulatte stopped Android. Emulatte can't tell" in text
                                             for text in texts()) and "Use This Android…" in buttons())
    early.unlink()
    for file in old.iterdir():
        file.rename(original / file.name)
    old.rmdir()
    original.rename(old)
    click("Check Again")
    wait("The original pair still offers Go Back", lambda: GO_BACK in buttons())
    check(state(instance)["state"] == "pending", state(instance))

    # A new boot may confirm after both early answers have cleared.
    fixture.write_text("early")
    previous = len(events())
    tool("menu", manager, "Start Android")
    wait("The engine catches up to the guest", lambda: session.exists() and runs(6, instance))
    confirms = [e for e in events()[previous:] if e.get("command", "").startswith("update-confirm ")]
    check(len(confirms) == 3, confirms)
    fixture.unlink()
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
    # release 4 as an update and release 2 after the way back. The refused
    # release never got as far as running. Then come the second instance,
    # the original one again, the update recovered from the manifest and
    # three starts of the last update, including the two refused confirms.
    check([event["pending"] for event in starts] ==
          [False, True, False, True, False, False, False, True, True, True, True], starts)

    # Keep the selection and permission in the same persistent domain.
    # Launch arguments take precedence over changes made in the library.
    offline = home / "sharing"
    first, other = sharing_instances(offline, releases)
    guest = str(uuid4()).upper()
    permission = f"accessibilitySharing.{first}.{guest}"
    revoked = f"accessibilitySharing.{other}.{guest}"
    revision = str(uuid4()).upper()
    # A separate attached guest has turned sharing off even though its revision still matches.
    peer = Simulator(home.parent / "peer", faults={"revoked"})
    attached = f"accessibilitySharing.attached.{peer.accessibility_instance.upper()}"
    attached_revision = peer.accessibility_revision.upper()
    offline_trace = offline / "engine.jsonl"
    env = dict(env, HOME=str(offline), CFFIXED_USER_HOME=str(offline), SMOKE_TRACE=str(offline_trace))
    configuration = json.dumps(dict(settings, selection=dict(id=first))).encode()
    executable, saved = sharing_manager(program, offline, env, stack, {
        "testRuntimeConfiguration": configuration, permission: revision, revoked: "revoked",
        attached: attached_revision,
    })
    process = launch(executable)
    manager = process.pid
    print(f"Started the manager for stopped Android instances, pid {manager}")
    wait("Status item", lambda: tool("status", manager))
    check("Start Android" in json.loads(tool("items", manager)),
          "The manager did not load its saved test runtime configuration")
    tool("menu", manager, "Open Library")
    wait("Android Runtime page", lambda: tool("select-row", manager, "Android Runtime"))

    def select(identifier):
        tool("instance", manager, identifier[:8])

        # The picker closes before the manager finishes checking the disks.
        def selected():
            data = saved().get("testRuntimeConfiguration")
            return (data and json.loads(data).get("selection") == {"id": identifier}
                    and tool("instance", manager) == "enabled")

        wait(f"Selected {identifier}", selected)

    def sharing_off():
        names = buttons()
        return "Start Android" in names and STOP_SHARING not in names and SHARING_OFF in texts()

    wait("The first instance offers withdrawal",
         lambda: tool("instance", manager) == "enabled" and STOP_SHARING in buttons())
    select(other)
    wait("No withdrawal for the other instance", sharing_off)
    select(first)
    check(saved().get(permission) == revision, "Changing instances withdrew permission")
    click(STOP_SHARING)
    wait("Withdrew permission while stopped",
         lambda: saved().get(permission) == "denied" and sharing_off())
    select(other)
    wait("The other instance still has sharing off", sharing_off)
    select(first)
    wait("Sharing stayed off after reselection", sharing_off)
    quit_manager()
    choices = saved()
    check(choices.get(permission) == "denied" and choices.get(revoked) == "revoked",
          "Withdrawal did not preserve the two instances' separate decisions")
    sharing_session = offline / "Library/Application Support/Emulatte/Session.json"
    check(not offline_trace.exists() and not sharing_session.exists(),
          "The manager started Android during offline withdrawal")

    # With VoiceOver and Switch Control off, Settings may only inspect the attached guest.
    check(choices.get(attached) == attached_revision, "Offline withdrawal changed an unrelated permission")
    peer.runtime.mkdir(mode=0o700)
    stack.enter_context(peer)
    process = launch(executable, dict(settings, mode="attach", activeRuntime=peer.runtime.as_uri()))
    manager = process.pid
    wait("Status item", lambda: tool("status", manager))
    tool("menu", manager, "Open Library")
    wait("Android Runtime page", lambda: tool("select-row", manager, "Android Runtime"))
    click("Connect")
    wait("Settings recognised Android's revocation",
         lambda: saved().get(attached) == "revoked"
         and "To allow sharing, run Android and turn on VoiceOver or Switch Control." in texts())
    names = buttons()
    sharing_buttons = {STOP_SHARING, "Share Android Text and Controls…", "Withdraw Saved Permission",
                       "Don’t Allow", "Allow"}
    check("Disconnect" in names and sharing_buttons.isdisjoint(names), names)
    check("accessibilityGrant" not in json.loads(sharing_session.read_text()),
          "The manager published a grant for a revoked guest")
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
    folder = sharing_session.parent / "Instances" / first
    interrupt_update(folder, releases.folder / "images-2", releases.android, hidden=True)
    hidden, = folder.glob(".disks-*.new")
    ticket = hidden / "ticket"
    ticket.write_bytes(b"different")
    check(state(folder).get("leftover") == hidden.name, state(folder))
    held = stack.enter_context(instances.lock(folder))
    process = launch(executable)
    manager = process.pid
    wait("Status item", lambda: tool("status", manager))
    tool("menu", manager, "Open Library")
    wait("Android Runtime page", lambda: tool("select-row", manager, "Android Runtime"))
    wait("The selected instance is in use",
         lambda: any("The engine is using this Android instance" in text for text in texts()))
    for action in ("Rename Instance…", "Remove Instance…"):
        check(not tool("enabled-button", manager, action), f"{action} available while held")
    before = record(folder)
    held_row = f"Move \u2068{before['name']}\u2069 · {first[:8]} to Trash…"
    click("Manage Instances")
    wait("The held instance’s row also disables removal",
         lambda: held_row in buttons() and not tool("enabled-button", manager, held_row))
    click("Hide Instance List")
    wait("The held row closed", lambda: "Manage Instances" in buttons() and held_row not in buttons())
    held.close()
    wait("Instance actions return automatically when the engine lets go",
         lambda: all(tool("enabled-button", manager, action)
                     for action in ("Rename Instance…", "Remove Instance…")))
    wait("The warning names the hidden folder",
         lambda: "Show in Finder" in buttons() and any(hidden.name in text for text in texts()))
    check("Use This Android…" not in buttons(), "Offered to accept a leftover folder")
    check(ticket.read_bytes() == b"different", "Inspecting the folder changed its ticket")
    replace_disk(folder / "disks-1")
    click("Check Again")
    wait("A restored instance offers adoption", lambda: "Use This Android…" in buttons())
    question = f"Use \u2068{before['name']}\u2069 · {first[:8]} with these disk folders?"
    for choice in ("Cancel", "Use This Android"):
        tool("open-dialog", manager, "Use This Android…")
        wait("The question identifies the instance and disk folders",
             lambda: question in texts()
             and first in " ".join(texts()) and "disks-1 (starts next)" in " ".join(texts())
             and "turns off accessibility sharing" in " ".join(texts()))
        tool("dismiss-alert", manager, question, choice)
        if choice == "Cancel":
            check(state(folder).get("reason") == "replaced-disks", "Cancel accepted the disk folders")
    wait("Acceptance leaves the hidden folder for inspection",
         lambda: "Use This Android…" not in buttons() and any(hidden.name in text for text in texts())
         and state(folder).get("leftover") == hidden.name)
    check(not ticket.read_bytes() and not sharing_session.exists(), "Adoption did not empty the ticket while stopped")
    check(record(folder) == before, "Accepting the folders changed the instance record")
    hidden.rename(offline / "checked")
    click("Check Again")
    wait("Moving the inspected folder clears the warning",
         lambda: "Check Again" not in buttons() and state(folder)["state"] == "confirmed")
    wait("Rename is available", lambda: tool("enabled-button", manager, "Rename Instance…"))

    def still_selected():
        return (tool("instance", manager) == "enabled"
                and json.loads(saved()["testRuntimeConfiguration"]).get("selection") == {"id": first})

    click("Manage Instances")
    name = f"\u2068Android\u2069 · {legacy.name[:8]}"
    reveal = f"Show {name} in Finder"
    remove = f"Move {name} to Trash…"
    observations.observe(wait, "Both commands belong to the older folder", buttons,
                         lambda labels: {reveal, remove} <= set(labels))
    click(reveal)
    observations.observe(wait, "The row opened the Finder", lambda: tool("frontmost"),
                         lambda app: app == "com.apple.finder")
    tool("menu", manager, "Open Library")
    wait("The original instance is still selected after Show in Finder",
         lambda: still_selected() and tool("enabled-button", manager, remove))
    question = f"Move {name} to the Trash?"
    for choice in ("Cancel", "Move to Trash"):
        tool("open-dialog", manager, remove)
        observations.observe(wait, "The question names the older folder and its size", texts,
                             lambda labels: question in labels and any(
                                 "older layout" in text and "on this Mac." in text for text in labels))
        tool("dismiss-alert", manager, question, choice)
        if choice == "Cancel":
            wait("Cancel kept both the old disk and the selection",
                 lambda: question not in texts() and still_selected()
                 and tool("enabled-button", manager, remove) and marker.read_bytes() == b"old disk")
    wait("Only the unselected older folder left the list",
         lambda: not legacy.exists() and still_selected() and remove not in buttons()
         and record(folder) == before and saved().get(permission) == "denied")
    click("Hide Instance List")
    wait("Back to selected instance actions",
         lambda: "Manage Instances" in buttons() and tool("enabled-button", manager, "Rename Instance…"))
    tool("open-dialog", manager, "Rename Instance…")
    rename = f"Rename \u2068{before['name']}\u2069 · {first[:8]}?"
    wait("Rename names the selected instance", lambda: rename in texts())
    reading = "کتاب\u200cها"
    tool("instance-name", manager, "👨‍👩‍👧" * 90)
    tool("dismiss-alert", manager, rename, "Rename")
    message = "Choose a shorter name. This name is too long to store because emoji and accented letters take up extra space."
    wait("Rename explains the byte limit", lambda: message in texts())
    tool("dismiss-alert", manager, message, "OK")
    check(record(folder) == before, "Rename saved only part of the name")
    tool("open-dialog", manager, "Rename Instance…")
    wait("Rename kept the original name", lambda: rename in texts())
    tool("instance-name", manager, reading)
    tool("dismiss-alert", manager, rename, "Rename")
    renamed = dict(before, name=reading)
    wait("Only the name changed", lambda: record(folder) == renamed)

    def remove_question(name, identifier):
        title = f"Move \u2068{name}\u2069 · {identifier[:8]} to the Trash?"
        wait("Remove is available", lambda: tool("enabled-button", manager, "Remove Instance…"))
        tool("open-dialog", manager, "Remove Instance…")
        wait("Removal names the instance and shows space",
             lambda: title in texts() and any("on this Mac." in text for text in texts()))
        return title

    question = remove_question(reading, first)
    tool("dismiss-alert", manager, question, "Cancel")
    wait("Cancelled removal", lambda: tool("instance", manager) == "enabled")
    check(record(folder) == renamed and saved().get(permission) == "denied",
          "Cancel changed the instance or its consent")
    tool("dismiss-alert", manager, remove_question(reading, first), "Move to Trash")
    wait("Removed only the first instance and selected the other",
         lambda: not folder.exists() and permission not in saved() and saved().get(revoked) == "revoked"
         and json.loads(saved()["testRuntimeConfiguration"]).get("selection") == {"id": other})
    remaining = folder.parent / other
    tool("dismiss-alert", manager, remove_question(record(remaining)["name"], other), "Move to Trash")
    wait("Removing the last instance returns to setup",
         lambda: not remaining.exists() and revoked not in saved()
         and not json.loads(saved()["testRuntimeConfiguration"]).get("selection")
         and "Remove Instance…" not in buttons())
    quit_manager()
