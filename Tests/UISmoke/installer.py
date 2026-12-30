"""Review local packages and install only the unmodified install-time APK set."""

import json
from pathlib import Path
import tempfile
from zipfile import ZipFile, ZipInfo

from observations import observe, pressed, select_page

FIXTURES = Path(__file__).resolve().parents[1] / "Fixtures/bundletool-1.18.3"
PACKAGE = "org.example.emulatte.fixture"
PROMPT = ("Confirm or cancel the installation in Android System. "
          "Android may first ask if Emulatte Guest Service can install apps.")
INTERRUPTED = "Android disconnected before Emulatte could confirm the installation."


def review(manager, tool, wait, texts, simulator):
    def buttons(*, presence=False):
        return set(json.loads(tool("buttons", manager, presence=presence)))

    def unavailable(details, reason):
        names = buttons()
        return ("Installation unavailable" in details and any(reason in t for t in details)
                and "Open Another…" in names and names.isdisjoint({"Install…", "Install Again…"}))

    def native_ready(abi):
        details = texts("manager", presence=True)
        expected = {PACKAGE, "Native libraries", abi, "Selected APKs (1)"}
        if not expected.issubset(details) or not closed():
            return False
        if abi == "x86":
            return unavailable(details, "native code for x86. The guest requires arm64-v8a.")
        return "1 APK selected" in details and tool("enabled-button", manager, "Install…")

    def ready(blocked):
        details = texts("manager", presence=not blocked)
        # The simulated API 37 guest selects the API 32 variant of both archives.
        expected = {PACKAGE, "Unknown (1)", "32", "35", "base.apk"}
        if not expected.issubset(details) or not any(t.startswith("APKS ") for t in details):
            return False
        if blocked:
            return ("Selected APKs (1)" in details and "split_tea.apk" not in details
                    and unavailable(details, "cannot be installed from this file: tea."))
        return ("Selected APKs (2)" in details and "split_tea.apk" in details
                and "2 APKs selected" in details
                and tool("enabled-button", manager, "Install…"))

    def empty():
        names = buttons()
        return "Choose Files…" in names and "Remove" not in names and PACKAGE not in texts("manager")

    def remove(name):
        with pressed(tool, "click", manager, "Remove"):
            wait(f"Installer removed {name}", empty)

    def system_windows():
        return json.loads(tool("state", manager))["titles"].count("Android System")

    def window_ids():
        return set(json.loads(tool("window-ids", manager)))

    def closed():
        return system_windows() == 0

    def pending():
        observe(wait, "Android System in front", lambda: tool("focused-window", manager),
                lambda title: title == "Android System")
        wait("Installer points to the question",
             lambda: system_windows() == 1 and PROMPT in texts("manager", presence=True)
             and "Show Android System" in buttons(presence=True))

    def install():
        wait("Android System closed before install", lambda: closed()
             and not any("The transfer will start over." in t for t in texts("manager")))
        simulator.call("test.installLock", locked=True)
        with pressed(tool, "click", manager, "Install…"):
            wait("Locked install refused before a question",
                 lambda: closed() and ready(False)
                 and any("The transfer will start over." in t for t in texts("manager", presence=True)))
        simulator.call("test.installLock", locked=False)

        with pressed(tool, "click", manager, "Install…"):
            pending()
        simulator.call("test.confirmInstall", confirm=False)
        wait("Android declined and the installer released the window",
             lambda: closed() and ready(False)
             and "Installation was cancelled in Android." in texts("manager", presence=True))

        with pressed(tool, "click", manager, "Install…"):
            pending()
        simulator.call("test.incompatibleInstall")

        def incompatible():
            if not closed() or not ready(False):
                return False
            details = texts("manager")
            return (any(t.startswith("Android says this app is incompatible") for t in details)
                    and "Installed" not in details and not any("private detail" in t for t in details))

        wait("Installer explains incompatibility without Android’s private detail", incompatible)

        # A window the person opened must survive the installer's question.
        tool("menu", manager, "Show Android System")
        original = observe(wait, "Opened one Android System window", window_ids,
                           lambda ids: len(ids) == 2 and system_windows() == 1
                           and tool("focused-window", manager) == "Android System")
        tool("menu", manager, "Open Library")
        observe(wait, "Installer in front of Android System", lambda: tool("focused-window", manager),
                lambda title: title and title != "Android System" and system_windows() == 1)
        with pressed(tool, "click", manager, "Install…"):
            pending()
            wait("The existing Android System window shows the question", lambda: window_ids() == original)
        simulator.call("test.confirmInstall", confirm=False)
        wait("Android declined and kept the existing window open",
             lambda: window_ids() == original and system_windows() == 1 and ready(False)
             and "Installation was cancelled in Android." in texts("manager", presence=True))
        tool("close", manager, "Android System")
        wait("Closed the existing Android System window", closed)

        with pressed(tool, "click", manager, "Install…"):
            pending()
        tool("close", manager, "Android System")

        def can_reopen():
            return (closed() and "Show Android System" in buttons(presence=True)
                    and any(t.startswith("Reopen Android System") for t in texts("manager", presence=True)))

        wait("Installer offers to reopen the pending question", can_reopen)
        with pressed(tool, "close", manager):
            observe(wait, "Pending installation keeps Emulatte in the Dock",
                    lambda: json.loads(tool("state", manager)),
                    lambda state: not state["titles"] and state["regular"])
        tool("menu", manager, "Open Library")
        wait("Installer still offers the pending question", can_reopen)
        with pressed(tool, "click", manager, "Show Android System"):
            pending()
        simulator.call("test.confirmInstall", confirm=True)
        wait("Installed", lambda: "Installed" in texts("manager", presence=True) and not closed())
        # A window reopened by hand belongs to the person after installation.
        tool("close", manager, "Android System")
        wait("Android System closed after installation", closed)

        # The fixture has no launcher. Only app.info reports the replacement.
        simulator.call("test.replaceInstalled", package=PACKAGE)
        select_page(wait, tool, manager, "Applications")
        wait("Ready to check the installed version", lambda: tool("enabled-button", manager, "Refresh"))
        with pressed(tool, "click", manager, "Refresh"):
            select_page(wait, tool, manager, "Installer")
            wait("The replaced package is available to install again",
                 lambda: ready(False) and "Installed" not in texts("manager"))

    # Adding the executable invalidates the signature. Only inspect these copies.
    with ZipFile(FIXTURES / "control.apks") as archive:
        base = archive.read("splits/base-master_2.apk")
    with tempfile.TemporaryDirectory() as folder:
        for abi in ("x86", "arm64-v8a"):
            path = Path(folder) / f"{abi}.apk"
            path.write_bytes(base)
            with ZipFile(path, "a") as apk:
                executable = ZipInfo(f"lib/{abi}/ffmpeg")
                executable.external_attr = 0o100755 << 16
                apk.writestr(executable, b"#!/system/bin/sh\nexit 0\n")
            tool("open-package", manager, path)
            wait(f"Installer reviewed {path.name}", lambda: native_ready(abi))
            remove(path.name)

    for name, blocked in (("install-time.apks", False), ("on-demand.apks", True)):
        tool("open-package", manager, FIXTURES / name)
        wait(f"Installer reviewed {name}", lambda: ready(blocked))
        if not blocked:
            install()
        remove(name)
