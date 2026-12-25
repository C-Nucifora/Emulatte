"""Walk a first install and three updates through the built app.

The app downloads signed packages of made-up images from a folder, which a
development build accepts in place of a server. The simulated engine keeps the
instance as the real one does. See README.md for what a pass means.
"""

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

    def record():
        files = list(support.glob("Instances/*/Instance.json"))
        return json.loads(files[0].read_text()) if len(files) == 1 else None

    def state():
        folder, = support.glob("Instances/*/Instance.json")
        line = subprocess.check_output([sys.executable, "-B", ENGINE, "state", "--instance",
                                        folder.parent], text=True, timeout=30).strip()
        return dict(pair.split("=", 1) for pair in line.split(" "))

    def runs(sequence):
        """The engine and the app's record both name this release, and nothing waits."""
        found, note = state(), record()
        return (found["state"] == "confirmed" and found["label"] == releases.identities[sequence]
                and note["release"]["sequence"] == sequence and "waiting" not in note)

    sessions = set()

    def stop():
        # The same instance runs every release. Each boot publishes its own session.
        check(UUID(record()["id"]) == UUID(instance.name), record())
        boot = UUID(json.loads(session.read_text())["id"])
        check(boot != UUID(instance.name) and boot not in sessions, f"Reused UUID {boot}")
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

    tool("quit", manager)
    check(process.wait(timeout=20) == 0, f"The manager exited with {process.returncode}")
    starts = [event for event in events() if "pid" in event]
    # Only the automatic revert names a disk. The simulator checked its number under vm.lock.
    guards = [event["ifUnstarted"] for event in events() if "ifUnstarted" in event]
    check(len(guards) == 2 and guards[0] is not None and guards[1] is None, guards)
    print("Engine starts", [(event["behaviour"], event["pending"]) for event in starts])
    # Release 1, release 2 as an update, release 2 again after the refused one,
    # release 4 as an update and release 2 after the way back. The refused
    # release never got as far as running.
    check([event["pending"] for event in starts] == [False, True, False, True, False], starts)
