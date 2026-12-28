"""Review two local APK sets and confirm the supported one in the simulated guest."""

import json
from pathlib import Path

from observations import observe, pressed

FIXTURES = Path(__file__).resolve().parents[1] / "Fixtures/bundletool-1.18.3"
PACKAGE = "org.example.emulatte.fixture"


def review(manager, tool, wait, texts, simulator):
    def buttons(*, presence=False):
        return set(json.loads(tool("buttons", manager, presence=presence)))

    def ready(blocked):
        details = texts("manager", presence=not blocked)
        # The simulated API 37 guest selects the API 32 variant of both archives.
        expected = {PACKAGE, "Unknown (1)", "32", "35", "base.apk"}
        if not expected.issubset(details) or not any(t.startswith("APKS ") for t in details):
            return False
        if blocked:
            names = buttons()
            return ("Selected APKs (1)" in details and "split_tea.apk" not in details
                    and "Installation unavailable" in details
                    and any("cannot be installed from this file: tea." in t for t in details)
                    and "Open Another…" in names and "Install…" not in names)
        return ("Selected APKs (2)" in details and "split_tea.apk" in details
                and "2 APKs selected" in details
                and tool("enabled-button", manager, "Install…"))

    def empty():
        names = buttons()
        return "Choose Files…" in names and "Remove" not in names and PACKAGE not in texts("manager")

    def closed():
        return "Android System" not in json.loads(tool("state", manager))["titles"]

    def pending():
        observe(wait, "Android System in front", lambda: tool("focused-window", manager),
                lambda title: title == "Android System")
        question = "Android is asking you to confirm the installation in the Android System window."
        wait("Installer points to the question",
             lambda: question in texts("manager", presence=True)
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

        with pressed(tool, "click", manager, "Install…"):
            pending()
        tool("close", manager, "Android System")
        wait("Installer offers to reopen the pending question",
             lambda: closed() and "Show Android System" in buttons(presence=True)
             and any(t.startswith("Reopen Android System") for t in texts("manager", presence=True)))
        with pressed(tool, "click", manager, "Show Android System"):
            pending()
        simulator.call("test.confirmInstall", confirm=True)
        wait("Installed", lambda: "Installed" in texts("manager", presence=True) and not closed())
        # A window reopened by hand belongs to the person after installation.
        tool("close", manager, "Android System")
        wait("Android System closed after installation", closed)

    for name, blocked in (("install-time.apks", False), ("on-demand.apks", True)):
        tool("open-package", manager, FIXTURES / name)
        wait(f"Installer reviewed {name}", lambda: ready(blocked))
        if not blocked:
            install()
        with pressed(tool, "click", manager, "Remove"):
            wait(f"Installer removed {name}", empty)
