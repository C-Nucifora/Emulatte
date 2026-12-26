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
LIME = "local.emulatte.lime", "local.emulatte.lime.DisplayActivity"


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
    published = set()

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

    def observe(description, read, matches):
        return obs.observe(wait, description, read, matches)

    def events():
        if not trace.exists():
            return []
        lines = trace.read_text().splitlines(keepends=True)
        return [json.loads(line) for line in lines if line.endswith("\n")]

    def starts():
        return [Path(event["instance"]).name for event in events() if "pid" in event]

    def opened():
        """The apps that Android opened since the last start."""
        found = []
        for event in events():
            if "pid" in event:
                found = []
            elif "launched" in event:
                found.append(event["launched"])
        return found

    def active():
        """The instance in the session record, or an empty name while nothing runs."""
        try:
            return record()["instance"]
        except FileNotFoundError:
            return ""

    def record():
        """The published session. It names a service only for passed connections."""
        found = json.loads(session.read_text())
        check("service" not in found, f"The session has a service: {found}")
        published.add(found["id"])
        return found

    def bundle(instance, app=PLUM):
        return next((folder / key(instance, *app)).glob("*.app"), None)

    def launchers(instance):
        """Label to plist. The app writes a launcher in one step, so each is complete."""
        try:
            found = [plistlib.loads(path.read_bytes())
                     for path in folder.glob("*/*.app/Contents/Info.plist")]
        except FileNotFoundError as error:
            # Emulatte moved one between the listing and the read. Count again.
            raise obs.Unavailable(str(error)) from error
        return {info["PlayerLabel"]: info for info in found if info.get("PlayerInstance") == instance}

    def launch(name, instance, app=PLUM):
        found = observe(f"The launcher for {name} is there", lambda: bundle(instance, app), bool)
        return start(name, found / "Contents/MacOS/PlayerLauncher")

    def boot():
        """Which start of which instance runs. Every start has a session of its own."""
        found = record()
        return found["instance"], found["id"]

    def ended(name, *, killed=False):
        status = observe(f"{name} quit", lambda: running[name].poll(), lambda code: code is not None)
        if not killed:
            check(status == 0, f"{name} exited with {status}")

    def ask_to_replace(name, other, before, label="Plum"):
        """The launcher asks, and the start that ran before it opened goes on running."""
        question = f"Stop “\u2068{other}\u2069” and open \u2068{label}\u2069?"
        observe(f"{name} asks first", lambda: texts(name), lambda shown: question in shown)
        observe("Nothing stopped before the answer", boot, lambda now: now == before)
        observe("The engine still answers", lambda: tool("items", manager),
                lambda titles: "Stop Android" in titles)

    settings = dict(mode="managed", executable=updates.ENGINE.as_uri(), selection=dict(id=first),
                    avbKey=releases.android.as_uri(), cpus=4, memoryMiB=4096, displayWidth=720,
                    displayHeight=1280, refreshRate=60)

    def open_manager():
        pid = start("manager", program, "--wake", "-pauseAfterLastApp", "NO", "-runtimeConfiguration",
                    "<" + json.dumps(settings).encode().hex() + ">")
        observe("Status item", lambda: tool("status", pid), bool)
        return pid

    manager = open_manager()
    observe("The launcher without an instance went to the Trash", old.exists,
            lambda there: there is False)
    tool("menu", manager, "Start Android")
    observe("The first instance runs", active, lambda name: name == first)
    # Stopping cancels the work on launchers that are still missing.
    mine = observe("The first instance has both launchers", lambda: launchers(first),
                   lambda found: {"Lime", "Plum"} <= found.keys())
    check(mine["Plum"]["CFBundleName"] == "Plum", mine)
    tool("menu", manager, "Stop Android")
    observe("Session ended", active, lambda name: name == "")
    observe("Android stopped", items, lambda titles: "Start Android" in titles)

    # The first instance is still the selected one. The second has never listed
    # its apps here, so make the launcher that its first start would have made.
    tool("make", program, second, *PLUM, "Plum")
    theirs = observe("The second instance has a launcher", lambda: launchers(second),
                     lambda found: "Plum" in found)
    check(theirs["Plum"]["CFBundleIdentifier"] != mine["Plum"]["CFBundleIdentifier"],
          "One app in two instances shares a bundle identifier")
    launch("second", second)
    observe("A stopped instance's launcher starts that instance", active,
            lambda name: name == second)
    observe("The engine started for each", starts, lambda names: names == [first, second])
    theirs = observe("The second instance made its other launcher", lambda: launchers(second),
                     lambda found: "Lime" in found)
    check(theirs["Lime"]["CFBundleName"] == "Lime (Android 2)", theirs)
    observe("Its app opened", opened, lambda labels: labels == ["Plum"])

    # One engine runs at a time, so the other launcher asks. Once the person has
    # agreed, the switch no longer needs that launcher.
    before = observe("The second instance's session", boot, lambda now: now[0] == second)
    launch("first", first)
    ask_to_replace("first", "Android 2", before)
    launch("other", first, LIME)
    ask_to_replace("other", "Android 2", before, "Lime")
    # The question is a sheet of the waiting window.
    with obs.pressed(tool, "click", running["first"].pid, "Stop and Open"):
        observe("The second instance stops", active, lambda name: name != second)
    running["first"].kill()
    ended("first", killed=True)
    observe("The switch finishes without its launcher", active, lambda name: name == first)
    observe("One more start", starts, lambda names: names == [first, second, first])
    ended("second")
    # The second question answers itself, and its app opens.
    observe("The other launcher opened its app", opened, lambda labels: labels == ["Lime"])
    observe("Its window replaced the question", lambda: obs.windows(tool, running["other"].pid),
            lambda rows: rows[0]["count"] == 1 and rows[0]["title"] == "Lime")

    # It opens at once now. An app is then open, so the manager asks as it always does.
    launch("again", first)
    observe("Its app opened after the switch", opened, lambda labels: "Plum" in labels)
    observe("Its window is on screen", lambda: obs.windows(tool, running["again"].pid),
            lambda rows: rows[0]["count"] == 1 and rows[0]["title"] == "Plum")
    tool("menu", manager, "Stop Android")
    with obs.pressed(tool, "press", manager, "Stop Android"):
        observe("Android stopped again", active, lambda name: name == "")
    ended("again")
    ended("other")
    shutil.rmtree(support / "Instances" / second)
    leftover = observe("The removed instance's launcher is still there", lambda: bundle(second), bool)
    # A copy has the same identity. It must not touch the launcher it came from.
    copy = home / "Copied/Plum.app"
    copy.parent.mkdir()
    shutil.copytree(leftover, copy, symlinks=True)
    start("copy", copy / "Contents/MacOS/PlayerLauncher")
    observe("A copied launcher says so", lambda: texts("copy"),
            lambda shown: any("was copied or moved" in text for text in shown))
    with obs.pressed(tool, "press", running["copy"].pid, "OK"):
        ended("copy")
    observe("The original launcher is still there", leftover.exists, bool)
    launch("removed", second)
    observe("A removed instance's launcher says so", lambda: texts("removed"),
            lambda shown: any("was removed or set aside" in text for text in shown))
    with obs.pressed(tool, "press", running["removed"].pid, "Move to Trash"):
        observe("It removed itself", leftover.exists, lambda there: there is False)
        ended("removed")
    observe("The other instance keeps its launchers", lambda: launchers(first),
            lambda found: {"Lime", "Plum"} <= found.keys())
    observe("Nothing else started", starts, lambda names: names == [first, second, first])
    # This engine and image know nothing of passed connections or window ports, like
    # the ones in use today. Everything has to go by name, in each start.
    #
    # Not covered: the camera, diagnostics, and an attempt that fails and is then
    # followed by a connection by name. Those need the real app with a real engine.
    boots = []
    for event in events():
        if "pid" in event:
            boots.append(set())
        elif "named" in event:
            boots[-1].add(event["named"])
        check("passed" not in event, f"The app passed a connection: {event}")
    check(len(boots) == 3 and all(kinds == {"control", "guest"} for kinds in boots),
          f"Connections by name in each start: {boots}")
    check(len(published) >= len(boots), f"Not every session was seen: {published}")
    # Nothing here starts Android again, so only the app itself can clean up.
    observe("A launcher of the removed instance is left", lambda: launchers(second),
            lambda found: "Lime (Android 2)" == found.get("Lime", {}).get("CFBundleName"))
    running["manager"].kill()
    ended("manager", killed=True)
    manager = open_manager()
    observe("Opening Emulatte cleans up", lambda: launchers(second), lambda found: found == {})
    observe("The other instance still has its launchers", lambda: launchers(first),
            lambda found: {"Lime", "Plum"} <= found.keys())
    shutil.rmtree(support / "Instances" / first)
    tool("quit", manager)
    check(running["manager"].wait(timeout=20) == 0, "The manager failed to quit")
    observe("Quitting Emulatte cleans up", lambda: launchers(first), lambda found: found == {})
    check(starts() == [first, second, first], "Cleaning up started Android")
