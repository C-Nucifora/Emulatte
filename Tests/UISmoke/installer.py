"""Review two local APK sets in the running manager without installing either."""

import json
from pathlib import Path

FIXTURES = Path(__file__).resolve().parents[1] / "Fixtures/bundletool-1.18.3"
PACKAGE = "org.example.emulatte.fixture"


def review(manager, tool, wait, texts):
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
            tool("click", manager, "Remove")
            wait(f"Installer removed {name}", empty)
        except TimeoutError:
            print("Installer at timeout", texts("manager"), buttons())
            raise
