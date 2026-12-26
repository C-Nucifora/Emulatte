"""Run with python3 -B -m unittest discover -s Tests/CI."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Tools"))
import ci_gate


def excluded_paths(source, workflow="ci"):
    # Swift often builds a path with several appending calls.
    source = re.sub(r'"\)\s*\.appending(?:PathComponent)?\((?:path:\s*)?"', "/", source)
    for match in re.finditer(r'"(?:\.{1,2}/)*([^"\n]+)"', source):
        path = match[1]
        if path.startswith(("Android/obb/", "/Android/obb/")):
            continue  # Guest storage paths in XAPK archives.
        if path.startswith(ci_gate.CI_EXCLUDED_DIRS) and not ci_gate.depends_on(workflow, path):
            yield path


class BranchTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Path(folder.name)
        self.git("init", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.org")
        self.git("config", "commit.gpgsign", "false")
        self.commit("Android/image", "Runtime/App.swift")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("switch", "-c", "work/test")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True)

    def commit(self, *names):
        for name in names:
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        self.git("add", "-A")
        self.git("commit", "-m", "change files")

    def gate(self, workflow="ci", event="push", ref="refs/heads/work/test"):
        return subprocess.run(
            [sys.executable, "-B", ci_gate.__file__, workflow], cwd=self.repo,
            env=dict(os.environ, GITHUB_EVENT_NAME=event, GITHUB_REF=ref),
            text=True, capture_output=True,
        )

    def check_gate(self, expected, *args):
        result = self.gate(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"macos={str(expected).lower()}\n")

    def test_excluded_changes(self):
        self.commit("Android/a file", "Docs/intro", "ThirdParty/AvoEngine/LICENSE",
                    "Tools/Engine/build.sh", "Tests/Android/test.py", "Tests/GuestService/run.sh",
                    "Tests/Acceptance/test.py", "Tests/Compatibility/test.py", "Runtime/README.md",
                    "README.md", ".github/workflows/engine.yml", ".github/workflows/renderer.yml",
                    ".github/workflows/ui-smoke.yml")
        self.check_gate(False)

    def test_android_test_apps_need_no_mac(self):
        self.commit("Tests/Lab/collect.py", "Tests/Lab/src/main/java/Lab.java",
                    "Tests/Probe/src/Probe.java", "Tests/VdmRedaction/transitions.py")
        self.check_gate(False)
        # Swift tests read this folder.
        self.commit("Tests/Fixtures/instance-engine.sh")
        self.check_gate(True)

    def test_engine_contract_is_a_swift_input(self):
        self.commit("Tools/Engine/other.json", "Tools/Engine/patches/contract.json")
        self.check_gate(False)
        self.commit("Tools/Engine/contract.json")
        self.check_gate(True)
        self.check_gate(True, "engine")

    def test_swift_change(self):
        self.commit("Runtime/Player.swift")
        self.check_gate(True)
        self.check_gate(True, "ui-smoke")
        self.check_gate(False, "engine")
        self.check_gate(False, "renderer")

    def test_only_ci_workflow_affects_ci(self):
        self.commit(".github/workflows/guest.yml")
        self.check_gate(False)
        self.commit(".github/workflows/future.yaml")
        self.check_gate(False)
        self.commit(".github/workflows/ci.yml")
        self.check_gate(True)

    def test_old_base_before_and_after_merging_main(self):
        self.commit("Android/only")
        self.git("switch", "main")
        self.commit("Runtime/New.swift", "Tools/Engine/build.sh", "Tools/Engine/renderer.sources")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("switch", "work/test")
        for workflow in ("ci", *ci_gate.PATHS):
            self.check_gate(False, workflow)
        self.git("merge", "--no-edit", "main")
        for workflow in ("ci", *ci_gate.PATHS):
            self.check_gate(False, workflow)

    def test_deletion(self):
        self.git("rm", "Runtime/App.swift")
        self.commit()
        self.check_gate(True)

    def test_rename_in_both_directions(self):
        self.git("mv", "Android/image", "Runtime/New.swift")
        self.commit()
        self.check_gate(True)
        self.git("mv", "Runtime/New.swift", "Android/image")
        self.git("mv", "Runtime/App.swift", "Android/old")
        self.commit()
        self.check_gate(True)

    def test_unusual_names(self):
        self.commit("Android/space and\nnewline", "-notes.md")
        self.check_gate(False)
        self.commit("-starts with dash")
        self.check_gate(True)

    def test_unconditional_runs(self):
        self.commit("Android/only")
        self.check_gate(True, "ci", "push", "refs/heads/main")
        for event in ("pull_request", "workflow_dispatch", "unexpected"):
            self.check_gate(True, "ci", event)

    def test_missing_main_fails_gate_without_skipping(self):
        self.git("update-ref", "-d", "refs/remotes/origin/main")
        self.check_failure()

    def test_unrelated_history_fails_gate_without_skipping(self):
        self.git("switch", "--orphan", "unrelated")
        self.commit("Android/only")
        self.check_failure()

    def check_failure(self):
        result = self.gate()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")


class DependencyTests(unittest.TestCase):
    def test_ci_inputs(self):
        for path in ("Package.swift", "Tests/Fixtures/data", "Tests/KernelGuest/go.mod",
                     "Tools/Release/image-package.py", "Tools/build-macos.sh",
                     ".github/workflows/ci.yml", "new/input", "ThirdParty/AvoPackages/LICENSE",
                     "ThirdParty/AvoPackages/NOTICE", "ThirdParty/AvoPackages/README.md"):
            self.assertTrue(ci_gate.depends_on("ci", path), path)

    def test_renderer_is_separate_from_engine(self):
        for pattern in (*ci_gate.RENDERER, "ThirdParty/ANGLE/LICENSE", "ThirdParty/ANGLE/NOTICE",
                        "Tests/Renderer/bc_3d_test.cpp"):
            path = pattern.replace("**", "a.patch")
            self.assertTrue(ci_gate.depends_on("renderer", path), path)
            self.assertFalse(ci_gate.depends_on("engine", path), path)
        self.assertTrue(ci_gate.depends_on("engine", "Tools/Engine/patches/a.patch"))
        self.assertTrue(ci_gate.depends_on("engine", "ThirdParty/AvoEngine/NOTICE"))

    def test_engine_tool_docs_need_no_mac(self):
        for path in ("Tools/Engine/README.md", "Tools/Engine/patches/NOTES.markdown"):
            self.assertFalse(ci_gate.depends_on("engine", path), path)
        # The engine's licence folder copies this one.
        self.assertTrue(ci_gate.depends_on("engine", "ThirdParty/AvoEngine/README.md"))
        self.assertTrue(ci_gate.depends_on("engine", "Tools/Engine/build-avo-vmm.sh"))

    def test_window_probe_inputs(self):
        for path in ("Tests/VirtualWindowProbe/Probe.swift", "Tests/Acceptance/window_probe_guest.py",
                     "Tests/SurfaceProbe/WindowCheck.swift"):
            self.assertTrue(ci_gate.depends_on("ui-smoke", path), path)

    def test_push_paths_match_gate(self):
        for workflow, rules in ci_gate.PATHS.items():
            path = ROOT / ".github/workflows" / f"{workflow}.yml"
            push = path.read_text().split("  pull_request:")[0]
            paths = push.split("    paths:")[1].splitlines()[1:]
            self.assertEqual(paths, [f"      - '{rule}'" for rule in rules], workflow)

    def test_path_scan(self):
        source = """
            let app = root.appending(path: "Android").appending(path: "Image/build.sh")
            let test = "../Tests/Android/test.py"
            let obb = "Android/obb/game/main.obb"
            let url = "https://example.org/Android/Image"
        """
        self.assertEqual(list(excluded_paths(source)), ["Android/Image/build.sh", "Tests/Android/test.py"])

    def test_swift_does_not_read_excluded_folders(self):
        sources = subprocess.check_output(["git", "ls-files", "-z", "*.swift"], cwd=ROOT)
        for name in os.fsdecode(sources).split("\0"):
            if name:
                # Only UI smoke runs the probe and its Python guest.
                workflow = "ui-smoke" if name.startswith("Tests/VirtualWindowProbe/") else "ci"
                self.assertEqual(list(excluded_paths((ROOT / name).read_text(), workflow)), [], name)

    def test_json_readers_use_the_depth_guard(self):
        # No exceptions for locally generated bytes. Encoding is unrestricted.
        forbidden = re.compile(r"\bJSONDecoder\b|\bJSONSerialization\b(?!\s*\.\s*data\s*\()")
        for folder in ("Shared", "Runtime", "macOS"):
            for path in (ROOT / folder).rglob("*.swift"):
                name = path.relative_to(ROOT).as_posix()
                if name == "Shared/RecordIO/CheckedJSON.swift":
                    continue
                source = re.sub(r"(?m)^\s*//.*$", "", path.read_text())
                self.assertIsNone(forbidden.search(source), f"Use CheckedJSON in {name}")

    def test_swift_geometry_imports_core_graphics(self):
        # Linux Foundation provides geometry methods that need CoreGraphics on macOS.
        geometry = re.compile(r"\b(?:CGPoint|CGSize|CGRect|CGFloat|CGVector|CGAffineTransform)\b")
        frameworks = re.compile(r"(?m)^[ \t]*import[ \t]+(?:CoreGraphics|AppKit|SwiftUI)\b")
        for folder in ("Shared", "Runtime", "macOS", "Tests"):
            for path in (ROOT / folder).rglob("*.swift"):
                source = re.sub(r"//[^\n]*|/\*.*?\*/", " ", path.read_text(), flags=re.DOTALL)
                if geometry.search(source):
                    with self.subTest(path=path.relative_to(ROOT)):
                        self.assertIsNotNone(frameworks.search(source), "Import CoreGraphics on macOS")

    def test_property_list_readers_are_known(self):
        # BundledRuntime.info reads the app's version and release floors.
        # The other two readers check launcher identity before repair or removal.
        readers = re.compile(
            r"\bPropertyListDecoder\b|\bPropertyListSerialization\b(?!\s*\.\s*data\s*\()"
            r"|\bNS(?:Mutable)?Dictionary\s*(?:\.\s*init\s*)?\(\s*contentsOf(?:File)?\s*:"
        )
        found = []
        for folder in ("Shared", "Runtime", "macOS"):
            for path in (ROOT / folder).rglob("*.swift"):
                source = re.sub(r"(?m)^\s*//.*$", "", path.read_text())
                found.extend(path.relative_to(ROOT).as_posix() for _ in readers.finditer(source))
        self.assertCountEqual(found, [
            "Runtime/Launchers/LauncherBundle.swift",
            "Shared/PlayerCore/BundledRuntime.swift",
            "Shared/PlayerCore/DataRemoval.swift",
        ])
