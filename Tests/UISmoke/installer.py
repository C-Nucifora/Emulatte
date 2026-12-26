"""Review two local APK sets and confirm the supported one in the simulated guest."""

import json
from pathlib import Path

from observations import observe

FIXTURES = Path(__file__).resolve().parents[1] / "Fixtures/bundletool-1.18.3"
PACKAGE = "org.example.emulatte.fixture"


def review(manager, tool, wait, texts, simulator):
    def buttons():
        return set(json.loads(tool("buttons", manager)))

    def ready(blocked):
        details = texts("manager")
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

    for name, blocked in (("install-time.apks", False), ("on-demand.apks", True)):
        tool("open-package", manager, FIXTURES / name)
        try:
            wait(f"Installer reviewed {name}", lambda: ready(blocked))
            if not blocked:
                def closed():
                    return "Android System" not in json.loads(tool("state", manager))["titles"]

                wait("Android System closed before install", closed)
                tool("click", manager, "Install…")
                observe(wait, "Android System in front", lambda: tool("focused-window", manager),
                        lambda title: title == "Android System")
                question = "Android is asking you to confirm the installation in the Android System window."
                wait("Installer points to the question",
                     lambda: question in texts("manager") and "Show Android System" in buttons())
                simulator.call("test.confirmInstall")
                wait("Installed", lambda: "Installed" in texts("manager"))
                wait("Installer released Android System", closed)
            tool("click", manager, "Remove")
            wait(f"Installer removed {name}", empty)
        except TimeoutError:
            print("Installer at timeout", texts("manager"), buttons())
            raise
