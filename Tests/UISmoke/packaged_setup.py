"""Walk first setup in the mounted package using the disposable runner's real preferences."""

import json
import os
from pathlib import Path
import plistlib
import pwd
import subprocess
import sys
import time

import observations as obs
from run import check, hosted_runner

DOMAIN = "org.local.emulatte"
SETUP = "Set Up Android…"
RUNTIME = "Android Runtime"


def require_clean_runner():
    check(sys.platform == "darwin" and hosted_runner(), "Use a disposable GitHub-hosted Mac")
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    check(Path.home().samefile(home) and "CFFIXED_USER_HOME" not in os.environ,
          "Use the runner's own home and preferences")
    check(not any(key.startswith(("EMULATTE_", "DYLD_")) for key in os.environ),
          "Run without Emulatte or dynamic loader overrides")

    # The preferences service can know about settings before the plist reaches disk.
    domains = subprocess.check_output(["/usr/bin/defaults", "domains"], text=True)
    check(DOMAIN not in {name.strip() for name in domains.split(",")},
          "Emulatte preferences already exist")
    for path in (home / f"Library/Preferences/{DOMAIN}.plist", home / "Library/Application Support/Emulatte",
                 home / "Applications/Emulatte",
                 home / f"Library/Saved Application State/{DOMAIN}.savedState"):
        check(not os.path.lexists(path), f"Existing Emulatte data at {path}")


def storage_visible(layout):
    # The probe matches the enabled menu's formatted value, including (Suggested) at 64 GB.
    check("data" not in layout, "Setup referred to saved data")
    left, top, right, bottom = layout["pane"]
    for name in ("picker", "growth", "available"):
        if name not in layout:
            return False
        x, y, end, base = layout[name]
        if not (left <= x < end <= right and top <= y < base <= bottom):
            return False
        top = base
    return True


def walk(child, driver, probe, first):
    pid = child.pid
    reads = obs.ReadLog()

    def tool(*args, presence=False):
        return obs.invoke(driver, os.environ, *args, reads=reads, presence=presence)

    def wait(description, test):
        reads.errors.clear()
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            check(child.poll() is None, f"Emulatte exited early with {child.returncode}")
            reads.last.clear()
            try:
                result = test()
            except obs.Unavailable:
                result = None
            if result:
                print(description)
                return result
            time.sleep(0.1)
        reads.report(description)
        raise TimeoutError(description)

    def library():
        window, = obs.windows(tool, pid)
        state = json.loads(tool("state", pid))
        return (window["bundle"] == DOMAIN and window["copies"] == 1 and window["count"] == 1
                and not window["floating"] and state["regular"] and len(state["titles"]) == 1
                and tool("row-state", pid, "Applications") == "selected"
                and "Android apps on your Mac" in json.loads(tool("texts", pid, presence=True))
                and tool("button-state", pid, SETUP) == "enabled")

    def setup():
        # Download can be disabled before the first check even begins.
        buttons = json.loads(tool("buttons", pid))
        return ("Check Again" in buttons and "Start Android" not in buttons
                and obs.instance(tool, pid) == {"value": "New Android", "enabled": False}
                and "Set up Android" in json.loads(tool("texts", pid, presence=True))
                and tool("button-state", pid, "Choose Android Folder…") == "enabled"
                and tool("button-state", pid, "Download Android") == "disabled")

    def storage(gb):
        def read():
            return json.loads(obs.invoke(probe, os.environ, pid, "storage", "choice", gb, reads=reads))

        # A grouped form can create rows only as they scroll into view. Leave
        # the picker in view for the next press, including on small screens.
        for step in range(11):
            position = step / 10
            obs.invoke(probe, os.environ, pid, position)
            row = obs.observe(wait, f"Storage scroll to {position}", read,
                              lambda layout: abs(layout["scroll"][0] - position) < 0.01)
            if storage_visible(row):
                print(f"{gb} GB with storage advice and available space")
                return
        raise RuntimeError(f"Could not see the {gb} GB picker and both storage notes: {row}")

    wait("Accessibility can read the status item", lambda: tool("status", pid))
    wait("One Applications window with the Android welcome screen", library)
    if first:
        with obs.pressed(tool, "click", pid, SETUP):
            wait("Set Up Android opened Android Runtime",
                 lambda: tool("row-state", pid, RUNTIME) == "selected")
    else:
        obs.select_page(wait, tool, pid, RUNTIME)
    wait("Setup offers a folder, disables download and has no Start Android button", setup)
    if first:
        storage(64)
        # A launch from the runner's shell can leave the window in the
        # background. Bring only the verified library forward before opening
        # its menu, as a click in the window would.
        tool("hid", "focus", pid)
        wait("The library is the active window", lambda: tool("hid", "focused", pid) == "yes")
        with obs.pressed(tool, "storage128", pid):
            storage(128)
    else:
        storage(128)
    tool("quit", pid)
    check(child.wait(timeout=20) == 0, f"Emulatte exited with {child.returncode}")


def main():
    if len(sys.argv) != 5:
        raise SystemExit("Usage: packaged_setup.py /path/to/Emulatte.app DRIVER FOOTER OUTPUT")
    app, driver, probe, output = map(Path, sys.argv[1:])
    require_clean_runner()
    check(all(path.is_absolute() for path in (app, driver, probe, output)), "Use absolute paths")
    app = app.resolve(strict=True)
    check(app.name == "Emulatte.app" and app.parent.is_mount() and os.statvfs(app).f_flag & os.ST_RDONLY,
          "Expected Emulatte.app on a read-only mounted image")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    check(info["CFBundleIdentifier"] == DOMAIN and info["CFBundleExecutable"] == "Emulatte"
          and info["EmulatteImageManifestURL"] == "https://images.example.invalid/manifest.json",
          "Expected the CI package with the stub image manifest")
    program = app / "Contents/MacOS/Emulatte"
    check(program.resolve(strict=True) == program, "Expected the mounted executable")
    for path in (program, driver, probe):
        check(path.is_file() and os.access(path, os.X_OK), f"Expected an executable at {path}")

    output.mkdir(mode=0o700)
    for launch in ("first", "relaunch"):
        check(subprocess.run(["/usr/bin/pgrep", "-x", "Emulatte"]).returncode == 1,
              "Could not confirm that no other Emulatte is running")
        with (output / f"{launch}.log").open("x") as log:
            with subprocess.Popen([program], stdout=log, stderr=log) as child:
                try:
                    print(f"Emulatte {launch} pid {child.pid}")
                    walk(child, driver, probe, launch == "first")
                finally:
                    if child.poll() is None:
                        child.kill()
        support = Path.home() / "Library/Application Support/Emulatte"
        check(not os.path.lexists(support / "Session.json"), "Unexpected Android session")
        check(not any(support.glob("Instances/*/Instance.json")), "Setup created an Android instance")
        check(not any(support.glob("Instances/*/disks-*")), "Setup created an Android disk")
    print("Packaged setup kept 128 GB after relaunch")


if __name__ == "__main__":
    main()
