"""Keep new Mac storage roots in the uninstall inventory."""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PlayerStorageTests(unittest.TestCase):
    def test_locations(self):
        # A source check catches new roots even in code Linux cannot execute.
        # It cannot detect aliases or storage managed inside a framework.
        roots = re.compile(
            r"\.(?:applicationSupportDirectory|cachesDirectory|libraryDirectory|"
            r"temporaryDirectory|homeDirectoryForCurrentUser)\b|"
            r"\b(?:support|PlayerPaths\.launchers)\.appending|"
            r"UserDefaults\(suiteName:|\b(?:SMAppService\.mainApp|SecItemAdd)\b")
        reviewed = {
            "InspectionBudget.swift": ["FreeSpace.bytes(at:"],
            "DiagnosticsBundle.swift": ["Logs/DiagnosticReports"],
            "WindowCaptures.swift": ["?? FileManager.default.homeDirectoryForCurrentUser"],
            "InstanceStore.swift": ['path: "Instances"'],
            "WindowStateKeys.swift": ['component: "Window-', 'path: "Controls"'],
            "PersonalFiles.swift": ["suiteName: PlayerPaths.identifier"],
            "ControlsAlignmentMenu.swift": ["suiteName: PlayerPaths.identifier"],
            "DropView.swift": ["suiteName: PlayerPaths.identifier"],
            "LauncherDelegate.swift": ["suiteName: PlayerPaths.identifier"],
            "LibraryLaunchers.swift": ["suiteName: bundleID"],
            "BackgroundLogin.swift": ["SMAppService.mainApp"],
        }
        for source in ("Runtime", "Shared", "macOS/Player"):
            for path in (ROOT / source).rglob("*.swift"):
                if path.name == "PlayerData.swift":
                    continue
                for line in path.read_text().splitlines():
                    if roots.search(line) and not line.lstrip().startswith("//"):
                        self.assertTrue(any(part in line for part in reviewed.get(path.name, [])),
                                        f"Check {path.relative_to(ROOT)} against PlayerData: {line}")
