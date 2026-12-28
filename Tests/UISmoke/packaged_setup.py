"""Walk first setup in the mounted package using the disposable runner's real preferences."""

import base64
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import shutil
import subprocess
import sys
import time
from uuid import UUID

import observations as obs
from run import IMAGES, check, hosted_runner

DOMAIN = "org.local.emulatte"
SETUP = "Set Up Android…"
RUNTIME = "Android Runtime"
CHECK_FAILED = "Emulatte couldn’t check the Android download. Check your connection and try again."
BAD_SIGNATURE = "Emulatte could not verify the signature. Update Emulatte and try again."
DOWNLOAD_FAILED = "The download failed. Check your connection and try again."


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


def choose_storage(wait, tool, pid, read):
    # The 64 GB picker and both notes are already in view. Scrolling again
    # can move past them before Accessibility reports the new menu value.
    with obs.pressed(tool, "storage128", pid):
        obs.observe(wait, "128 GB with storage advice and available space",
                    lambda: read(128), storage_visible)


def check_stopped(support):
    check(not os.path.lexists(support / "Session.json"), "Unexpected Android session")
    for name in ("engine.log", "disks-*", ".disks-*.new"):
        check(not any(support.glob(f"Instances/*/{name}")), f"Unexpected guest start left {name}")
    for store in ("ImageStore", "TestImageStore"):
        check(not os.path.lexists(support / store / "Staging"), f"Unexpected staging folder in {store}")


def check_empty(support):
    check_stopped(support)
    check(not any(support.glob("Instances/*")), "Unexpected Android instance")
    for store in ("ImageStore", "TestImageStore"):
        check(not os.path.lexists(support / store / "Images"), f"Unexpected install in {store}")


@contextmanager
def interrupt_download(support, source):
    """Withhold init_boot on the first download, then require the cached boot chunk on retry."""
    # ImageStore visits boot.img before init_boot.img. Only change the test's copy.
    first = {entry["name"]: entry["chunks"][0] for entry in json.loads(source.read_bytes())["files"]}
    chunks = {path.stem: path for path in (source.parent / "chunks").glob("*.xz")}
    boot = chunks[first["boot.img"]["compressedSha256"]]
    missing = chunks[first["init_boot.img"]["compressedSha256"]]
    check(boot != missing, "The test needs two distinct chunks")
    cache = support / "TestImageStore/Chunks"
    check(not os.path.lexists(cache), "Unexpected cache before the first download")
    held = missing.rename(missing.with_suffix(".held"))
    try:
        yield
        check_empty(support)
        cached = cache / boot.name
        check(cached.is_file() and hashlib.sha256(cached.read_bytes()).hexdigest() == boot.stem,
              "Missing or damaged cached chunk for boot.img")
        check(not os.path.lexists(cache / missing.name), "The unavailable chunk was marked complete")
    finally:
        held.rename(missing)
    # Even a full restart would install the right files if the source still had this chunk.
    boot.unlink()


def check_install(support, package, *, testing):
    """Compare both saved records and all nine unpacked files with the original signed package."""
    check_stopped(support)
    store, other = ("TestImageStore", "ImageStore") if testing else ("ImageStore", "TestImageStore")
    images = support / store / "Images"
    check(not os.path.lexists(images.parent / "Chunks"), "The install left cached chunks behind")
    check(not os.path.lexists(support / other / "Images"), f"Unexpected images in {other}")
    saved = json.loads((images / "installed.json").read_bytes())
    manifest = (package / "manifest.json").read_bytes()
    check(base64.b64decode(saved["manifest"], validate=True) == manifest, "Wrong installed manifest")
    check(base64.b64decode(saved["signature"], validate=True) == (package / "manifest.json.sig").read_bytes(),
          "Wrong installed signature")
    release = json.loads(manifest)
    names = {name + ".img" for name in IMAGES}
    check({entry["name"] for entry in release["files"]} == names, "Unexpected test package")
    check({entry.name for entry in images.iterdir()} == names | {"installed.json"}, "Unexpected image files")
    for entry in release["files"]:
        data = (images / entry["name"]).read_bytes()
        check(len(data) == entry["size"] and hashlib.sha256(data).hexdigest() == entry["sha256"],
              f"Wrong contents of {entry['name']}")
    record, = support.glob("Instances/*/Instance.json")
    instance = json.loads(record.read_bytes())
    check(UUID(record.parent.name) == UUID(instance["id"]), "Wrong instance folder")
    check(instance["release"] == {key: release[key] for key in ("version", "sequence", "identity", "android")}
          and "waiting" not in instance, "Wrong release in the instance record")
    return record.parent.name


def walk(child, driver, probe, launch, support, package, source, installed):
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
                and tool("button-state", pid, "Start Android" if installed else SETUP) == "enabled")

    def setup(message):
        # Download can be disabled before the first check even begins.
        texts = json.loads(tool("texts", pid, presence=True))
        return (message in texts and "Set up Android" in texts
                and "Start Android" not in json.loads(tool("buttons", pid))
                and obs.instance(tool, pid) == {"value": "New Android", "enabled": False}
                and tool("button-state", pid, "Check Again") == "enabled"
                and tool("button-state", pid, "Choose Android Folder…") == "enabled"
                and tool("button-state", pid, "Download Android") == "disabled")

    def ready():
        picker = obs.instance(tool, pid)
        return (picker["enabled"] and picker["value"].endswith(installed[:8])
                and not picker["value"].startswith("Unavailable")
                and tool("button-state", pid, "Start Android") == "enabled"
                and obs.status(tool, pid).get("Start Android"))

    def offered():
        texts = json.loads(tool("texts", pid))
        return ("Android test" in texts and BAD_SIGNATURE not in texts and DOWNLOAD_FAILED not in texts
                and tool("button-state", pid, "Download Android") == "enabled")

    def read_storage(gb):
        return json.loads(obs.invoke(probe, os.environ, pid, "storage", "choice", gb, reads=reads))

    def find_storage(gb):
        # A grouped form can create rows only as they scroll into view. Leave
        # the picker in view for the next press, including on small screens.
        for step in range(11):
            position = step / 10
            obs.invoke(probe, os.environ, pid, position)
            row = obs.observe(wait, f"Storage scroll to {position}", lambda: read_storage(gb),
                              lambda layout: abs(layout["scroll"][0] - position) < 0.01)
            if storage_visible(row):
                print(f"{gb} GB with storage advice and available space")
                return
        raise RuntimeError(f"Could not see the {gb} GB picker and both storage notes: {row}")

    wait("Accessibility can read the status item", lambda: tool("status", pid))
    wait("One Applications window with the Android welcome screen", library)
    if launch in ("first", "https"):
        with obs.pressed(tool, "click", pid, SETUP):
            wait("Set Up Android opened Android Runtime",
                 lambda: tool("row-state", pid, RUNTIME) == "selected")
    else:
        obs.select_page(wait, tool, pid, RUNTIME)
    if launch in ("first", "relaunch", "install"):
        message = BAD_SIGNATURE if launch == "install" else CHECK_FAILED
        wait(f"Setup offers a folder and disables download. {message}", lambda: setup(message))
    if launch == "first":
        find_storage(64)
        # A launch from the runner's shell can leave the window in the
        # background. Bring only the verified library forward before opening
        # its menu, as a click in the window would.
        tool("hid", "focus", pid)
        wait("The library is the active window", lambda: tool("hid", "focused", pid) == "yes")
        choose_storage(wait, tool, pid, read_storage)
    elif launch == "relaunch":
        find_storage(128)
    elif launch in ("install", "https"):
        check_empty(support)
        if launch == "https":
            wait("The bundled HTTPS address offered the signed test package", offered)
        else:
            source.write_bytes((package / "manifest.json").read_bytes())
            with obs.pressed(tool, "click", pid, "Check Again"):
                wait("Check Again offered the signed test release", offered)
            with interrupt_download(support, source), obs.pressed(tool, "click", pid, "Download Android"):
                wait("A missing chunk left setup ready to retry", lambda: setup(DOWNLOAD_FAILED))
            with obs.pressed(tool, "click", pid, "Check Again"):
                wait("Check Again offered the signed release after the failed download", offered)
        with obs.pressed(tool, "click", pid, "Download Android"):
            wait("HTTPS download created the instance" if launch == "https" else "Retry reused the cached chunk",
                 lambda: any(support.glob("Instances/*/Instance.json")))
            installed = check_install(support, package, testing=launch == "install")
            wait("The new instance is selected and ready to start", ready)
    else:
        wait("The same instance is selected after relaunch", ready)
    # A quit can withdraw the session, so also look while the app is running.
    check_stopped(support)
    tool("quit", pid)
    check(child.wait(timeout=20) == 0, f"Emulatte exited with {child.returncode}")
    return installed


def main():
    if len(sys.argv) != 6:
        raise SystemExit("Usage: packaged_setup.py /path/to/Emulatte.app DRIVER FOOTER OUTPUT PACKAGE")
    app, driver, probe, output, package = map(Path, sys.argv[1:])
    require_clean_runner()
    check(all(path.is_absolute() for path in (app, driver, probe, output, package)), "Use absolute paths")
    app = app.resolve(strict=True)
    check(app.name == "Emulatte.app" and app.parent.is_mount() and os.statvfs(app).f_flag & os.ST_RDONLY,
          "Expected Emulatte.app on a read-only mounted image")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    https = os.environ.get("HTTPS_SETUP") == "true"
    address = "https://images.example.invalid/manifest.json"
    if https:
        repo, sha = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
        address = f"https://raw.githubusercontent.com/{repo}/{sha}/Tests/Fixtures/https-setup/manifest.json"
    check(info["CFBundleIdentifier"] == DOMAIN and info["CFBundleExecutable"] == "Emulatte"
          and info["EmulatteImageManifestURL"] == address,
          "Expected the CI package with the selected test manifest")
    program = app / "Contents/MacOS/Emulatte"
    check(program.resolve(strict=True) == program, "Expected the mounted executable")
    for path in (program, driver, probe):
        check(path.is_file() and os.access(path, os.X_OK), f"Expected an executable at {path}")

    output.mkdir(mode=0o700)
    support = Path.home() / "Library/Application Support/Emulatte"
    source = output / "download/manifest.json"
    installed = None
    launches = ("https", "installed") if https else ("first", "relaunch", "install", "installed")
    for launch in launches:
        env = os.environ.copy()
        if launch == "install":
            # Leave the original package alone. One space keeps the JSON valid
            # while changing the exact bytes covered by the signature.
            shutil.copytree(package, source.parent)
            source.write_bytes(source.read_bytes() + b" ")
        if not https and launch in ("install", "installed"):
            env.update(EMULATTE_IMAGE_MANIFEST_URL=source.as_uri(),
                       EMULATTE_IMAGE_PUBLIC_KEY=info["EmulatteImagePublicKeys"][0])
        check(subprocess.run(["/usr/bin/pgrep", "-x", "Emulatte"]).returncode == 1,
              "Could not confirm that no other Emulatte is running")
        with (output / f"{launch}.log").open("x") as log:
            with subprocess.Popen([program], env=env, stdout=log, stderr=log) as child:
                try:
                    print(f"Emulatte {launch} pid {child.pid}")
                    installed = walk(child, driver, probe, launch, support, package, source, installed)
                finally:
                    if child.poll() is None:
                        child.kill()
        if installed:
            check(check_install(support, package, testing=not https) == installed, "The installed instance changed")
        else:
            check_empty(support)
    preferences = plistlib.loads(subprocess.check_output(["/usr/bin/defaults", "export", DOMAIN, "-"]))
    regular = json.loads(preferences["runtimeConfiguration"])
    if https:
        check(regular["selection"] == {"id": installed} and "testRuntimeConfiguration" not in preferences,
              "The HTTPS download did not stay in ordinary settings")
        print("Packaged setup installed nine files over HTTPS and kept the instance after relaunch")
        return
    testing = json.loads(preferences["testRuntimeConfiguration"])
    check(regular["requestedStorageGB"] == 128 and "selection" not in regular and "images" not in regular,
          "Test setup changed the ordinary launch settings")
    check(testing["selection"] == {"id": installed}, "Unexpected selection for test launches")
    print("Packaged setup kept 128 GB, rejected a bad signature and reused a cached chunk after a failed download")


if __name__ == "__main__":
    main()
