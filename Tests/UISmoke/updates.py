"""Walk setup, Android updates and instance selection through the built app.

The app downloads signed packages of made-up images from a folder, which a
development build accepts in place of a server. The simulated engine keeps the
instance as the real one does. See README.md for what a pass means.
"""

import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from uuid import UUID

HERE = Path(__file__).resolve().parent
PACKER = HERE.parents[1] / "Tools/Release/image-package.py"
ENGINE = HERE / "avo-vmm"
sys.path.insert(0, str(HERE.parent / "Fixtures"))
import image_fixture

GO_BACK = "Go Back to the Previous Android Version…"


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
        return subprocess.check_output([driver, *map(str, args)], env=env, text=True,
                                       timeout=30).strip()

    # A test image source keeps settings of its own. These name the engine and the key.
    settings = dict(mode="managed", executable=ENGINE.as_uri(), avbKey=releases.android.as_uri(),
                    cpus=4, memoryMiB=4096, displayWidth=720, displayHeight=1280, refreshRate=60)
    process = subprocess.Popen(
        [program, "--wake", "-testRuntimeConfiguration",
         "<" + json.dumps(settings).encode().hex() + ">", "-pauseAfterLastApp", "NO"],
        env=env, stdout=log, stderr=log)

    def cleanup():
        if process.poll() is None:
            process.kill()
            process.wait(timeout=5)

    stack.callback(cleanup)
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
            if result := test():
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

    def runs(sequence):
        """The engine and the app's record both name this release, and nothing waits."""
        found, note = state(), record()
        return (found["state"] == "confirmed" and found["label"] == releases.identities[sequence]
                and note["release"]["sequence"] == sequence and "waiting" not in note)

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
        wait("The other manager blocked startup", lambda: message in texts() and "OK" in buttons())
        try:
            tool("dismiss-alert", manager, message)
        except subprocess.CalledProcessError:
            print("Buttons after the failed dismissal", buttons())
            print("Texts after the failed dismissal", texts())
            raise
        wait("The failed start refreshed the waiting release",
             lambda: record(instance).get("waiting", {}).get("identity") == releases.identities[5])
        check(not session.exists(), "Android started despite the other manager")
        check(len(list(instance.glob("disks-*"))) == 2, "Recovery confirmed without a guest")
    tool("menu", manager, "Start Android")
    wait("The restored note allows guest confirmation",
         lambda: session.exists() and state(instance)["state"] == "confirmed"
         and record(instance)["release"]["sequence"] == 5)
    check(record(second)["id"] == second.name and "waiting" not in record(second), record(second))
    stop()

    tool("quit", manager)
    check(process.wait(timeout=20) == 0, f"The manager exited with {process.returncode}")
    starts = [event for event in events() if "pid" in event]
    # Only the automatic revert names a disk. The simulator checked its number under vm.lock.
    guards = [event["ifUnstarted"] for event in events() if "ifUnstarted" in event]
    check(len(guards) == 2 and guards[0] is not None and guards[1] is None, guards)
    print("Engine starts", [(event["behaviour"], event["pending"]) for event in starts])
    # Release 1, release 2 as an update, release 2 again after the refused one,
    # release 4 as an update and release 2 after the way back. The refused
    # release never got as far as running. Then come the second instance,
    # the original one again, and the update recovered from the manifest.
    check([event["pending"] for event in starts] ==
          [False, True, False, True, False, False, False, True], starts)
