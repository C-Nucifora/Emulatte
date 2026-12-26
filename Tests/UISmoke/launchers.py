"""Open one app's launchers in two instances through the built app.

One instance runs at a time, so each launcher has to bring up its own.
"""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import time

import observations as obs
import updates
from updates import check

PLUM = "local.emulatte.plum", "local.emulatte.plum.DisplayActivity"


def key(instance, package, activity):
    return hashlib.sha256(f"{instance}\0{package}\0{activity}".encode()).hexdigest()[:32]


def old_launcher(folder):
    """A launcher from before launchers belonged to an instance."""
    name = hashlib.sha256("\0".join(PLUM).encode()).hexdigest()[:32]
    contents = folder / name / "Plum.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "MacOS/PlayerLauncher").touch()
    (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier="org.local.emulatte.launcher.h" + name,
        PlayerPackage=PLUM[0], PlayerActivity=PLUM[1], PlayerLabel="Plum")))
    return contents.parent


def walk(driver, program, output, home, stack):
    releases = updates.Releases(home / "releases")
    releases.publish(1)
    user = home / "user"
    first, second = updates.sharing_instances(user, releases)
    support = user / "Library/Application Support/Emulatte"
    session = support / "Session.json"
    folder = user / "Applications/Emulatte"
    old = old_launcher(folder)
    trace = output / "launchers.jsonl"
    env = dict(os.environ, HOME=str(user), CFFIXED_USER_HOME=str(user), SMOKE_TRACE=str(trace),
               PYTHONDONTWRITEBYTECODE="1", SMOKE_EXPECT_KEY=str(releases.android))
    log = stack.enter_context((output / "launchers-player.log").open("w"))
    running = {}

    def tool(*args):
        return obs.invoke(driver, env, *args)

    def start(name, *args):
        process = subprocess.Popen([*map(str, args)], env=env, stdout=log, stderr=log)

        def cleanup():
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)

        stack.callback(cleanup)
        running[name] = process
        return process.pid

    def texts(name):
        return json.loads(tool("texts", running[name].pid))

    def items():
        return json.loads(tool("items", manager))

    def wait(description, test):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            try:
                result = test()
            except obs.Unavailable:
                result = None
            if result:
                print(description)
                return result
            time.sleep(0.1)
        for name, process in running.items():
            try:
                print(f"{name} at timeout", process.poll(), process.poll() is None and texts(name))
            except (obs.Unavailable, subprocess.SubprocessError) as error:
                print(f"{name} at timeout is unreadable: {error}")
        raise TimeoutError(description)

    def starts():
        if not trace.exists():
            return []
        lines = trace.read_text().splitlines(keepends=True)
        events = [json.loads(line) for line in lines if line.endswith("\n")]
        return [Path(event["instance"]).name for event in events if "pid" in event]

    def runs(instance):
        try:
            return json.loads(session.read_text()).get("instance") == instance
        except FileNotFoundError:
            return False

    def bundle(instance, app=PLUM):
        found = list((folder / key(instance, *app)).glob("*.app"))
        return found[0] if found else None

    def info(instance, app=PLUM):
        """The app writes a launcher in one step, so a plist that is there is complete."""
        found = bundle(instance, app)
        return found and plistlib.loads((found / "Contents/Info.plist").read_bytes())

    def launch(name, instance):
        return start(name, bundle(instance) / "Contents/MacOS/PlayerLauncher")

    settings = dict(mode="managed", executable=updates.ENGINE.as_uri(), selection=dict(id=first),
                    avbKey=releases.android.as_uri(), cpus=4, memoryMiB=4096, displayWidth=720,
                    displayHeight=1280, refreshRate=60)
    manager = start("manager", program, "--wake", "-pauseAfterLastApp", "NO", "-runtimeConfiguration",
                    "<" + json.dumps(settings).encode().hex() + ">")
    obs.observe(wait, "Status item", lambda: tool("status", manager), bool)
    wait("The launcher without an instance went to the Trash", lambda: not old.exists())
    tool("menu", manager, "Start Android")
    wait("The first instance runs", lambda: runs(first))
    wait("The first instance has launchers", lambda: info(first))
    check(info(first)["CFBundleName"] == "Plum", info(first))
    tool("menu", manager, "Stop Android")
    wait("Session ended", lambda: not session.exists())
    obs.observe(wait, "Android stopped", items, lambda titles: "Start Android" in titles)

    # The first instance is still the selected one. The second has never listed
    # its apps here, so make the launcher that its first start would have made.
    tool("make", program, second, *PLUM, "Plum")
    check(info(second)["CFBundleIdentifier"] != info(first)["CFBundleIdentifier"],
          "One app in two instances shares a bundle identifier")
    launch("second", second)
    wait("A stopped instance's launcher starts that instance", lambda: runs(second))
    check(starts() == [first, second], starts())
    listed = wait("The second instance made its other launcher", lambda: next(
        (found for path in folder.glob("*/*.app/Contents/Info.plist")
         if (found := plistlib.loads(path.read_bytes()))["PlayerInstance"] == second
         and found["PlayerLabel"] == "Lime"), None))
    check(listed["CFBundleName"] == "Lime (Android 2)", listed)

    # One engine runs at a time, so the other launcher asks.
    launch("first", first)
    question = "Stop “\u2068Android 2\u2069” and open \u2068Plum\u2069?"
    obs.observe(wait, "The other instance's launcher asks first", lambda: texts("first"),
                lambda shown: question in shown)
    check(runs(second) and starts() == [first, second], "It stopped Android before the answer")
    tool("press", running["first"].pid, "Stop and Open")
    wait("Its own instance runs after that", lambda: runs(first))
    check(starts() == [first, second, first], starts())
    wait("The stopped instance's launcher quit", lambda: running["second"].poll() is not None)

    # An app is open, so the manager asks as it always does.
    tool("menu", manager, "Stop Android")
    tool("press", manager, "Stop Android")
    wait("Android stopped again", lambda: not session.exists())
    wait("The first launcher quit", lambda: running["first"].poll() is not None)
    shutil.rmtree(support / "Instances" / second)
    leftover = bundle(second)
    launch("removed", second)
    obs.observe(wait, "A removed instance's launcher says so", lambda: texts("removed"),
                lambda shown: any("was removed or set aside" in text for text in shown))
    tool("press", running["removed"].pid, "Move to Trash")
    wait("It removed itself", lambda: not leftover.exists() and running["removed"].poll() is not None)
    check(bundle(first), "The other instance lost its launcher")
    check(starts() == [first, second, first], starts())
    tool("quit", manager)
    check(running["manager"].wait(timeout=20) == 0, "The manager failed to quit")
