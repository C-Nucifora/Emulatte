"""Run with python3 -B -m unittest discover -s Tests/CI."""

import os
from pathlib import Path
import pkgutil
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


def swift_assertion_issues(source):
    # Keep line numbers and hide braces in comments, strings and raw JSON.
    ignored = r'//[^\n]*|/\*.*?\*/|(?P<hash>#+)".*?"(?P=hash)|""".*?"""|"(?:\\.|[^"\\])*"'
    source = re.sub(ignored, lambda m: re.sub(r"[^\n]", " ", m[0]), source, flags=re.DOTALL)

    # Keep effects on the function itself, across line breaks. Strip nested
    # parameter lists before looking for the arrow to the return type.
    functions = {}
    for declaration in re.finditer(r"\bfunc\s+\w+[^{};]*\{", source):
        signature = declaration[0]
        while re.search(r"\([^()]*\)", signature):
            signature = re.sub(r"\([^()]*\)", "", signature)
        functions[declaration.end() - 1] = signature.partition("->")[0]

    # Swift infers whether a closure throws before expanding #expect. A try
    # outside the macro anywhere in that closure is enough, even after it.
    # Recognize a catch-all after simple pattern catches. Nested catch
    # bodies and the exhaustiveness of typed errors need a Swift compiler.
    catches_all = re.compile(r"(?:\s*catch\b[^{}]*\{[^{}]*\})*\s*catch(?:\s+(?:let\s+\w+|_))?\s*\{")
    issues = {}
    scopes = []
    throwing, synchronous = False, False
    pending, calls = set(), []
    control = re.compile(r"\b(?:if|guard|for|while|switch|else|catch|repeat)\b(?!\s*:)")
    tokens = r"[{}()]|#(?:expect|require)\s*\(|\btry\b[?!]?|\b(?:throw|await)\b"
    for match in re.finditer(tokens, source):
        token, start = match[0], match.start()
        if token == "{":
            header = source[source.rfind("\n", 0, start) + 1:start].rsplit("{", 1)[-1]
            signature = functions.get(start, "")
            # Control flow belongs to the enclosing function or closure.
            if not signature and control.search(header):
                scopes.append(None)
                continue
            is_do = bool(re.search(r"\bdo\s*$", header))
            scopes.append((throwing, synchronous, pending, calls, is_do))
            if not is_do:
                synchronous = bool(signature and not re.search(r"\basync\b", signature))
            throwing = bool(re.search(r"\b(?:rethrows|throws)\b", signature)
                            or re.match(r"[^{};\n]*\bthrows\b[^{};\n]*\bin\b", source[start + 1:]))
            pending, calls = set(), []
        elif token == "}" and scopes:
            outer = scopes.pop()
            if outer is not None:
                inner_throws, inner_pending = throwing, pending
                throwing, synchronous, pending, calls, is_do = outer
                if is_do:
                    if not catches_all.match(source, match.end()):
                        throwing |= inner_throws
                        pending.update(inner_pending)
                elif not inner_throws:
                    for offset in inner_pending:
                        issues[offset] = "Move the throwing call before #expect"
        elif token.endswith("("):
            calls.append((token, start) if token.startswith("#") else None)
        elif token == ")" and calls:
            calls.pop()
        elif token in ("try", "try?", "try!", "throw", "await"):
            macro = next((call for call in reversed(calls) if call), None)
            if macro is None:
                throwing |= token in ("try", "throw")
                continue
            name, offset = macro
            if token == "await" and synchronous:
                issues[offset] = "Mark the test function async"
            elif name.startswith("#require"):
                # The requirement itself can throw, even for an await-only argument.
                if not re.search(r"\btry[?!]?(?:\s+await)?\s+(?:[\w.]+\(\s*(?:\w+:\s*)?)*$", source[:offset]):
                    issues[offset] = "Use try before #require"
            elif token == "try":
                pending.add(offset)

    for offset in sorted(issues):
        yield source.count("\n", 0, offset) + 1, issues[offset]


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
    def test_mac_diagnostics(self):
        for workflow in ("ci", "ui-smoke"):
            source = (ROOT / ".github/workflows" / f"{workflow}.yml").read_text()
            mac = source.split("\n  macos:\n", 1)[1].split("\n  linux-swift:", 1)[0]
            self.assertIn("run: sysctl hw.activecpu hw.logicalcpu hw.physicalcpu hw.memsize",
                          mac.split("- name: Select Xcode")[0])
            if workflow == "ci":
                test = "run: python3 -B Tools/sample_swift_tests.py swift test -Xswiftc -warnings-as-errors"
                self.assertIn(test, mac)
                # Once with every thread, once with one thread for Swift tasks.
                before, first, second = mac.split(test)
                # Only the second run can reuse the test binaries built by the first.
                self.assertNotIn("--skip-build", first)
                self.assertIn("--skip-build", second.splitlines()[0])
                self.assertNotIn("LIBDISPATCH_COOPERATIVE_POOL_STRICT", before + first)
                self.assertIn('LIBDISPATCH_COOPERATIVE_POOL_STRICT: "1"', second.split("- name:")[0])

    def test_ci_inputs(self):
        for path in ("Package.swift", "Tests/Fixtures/data", "Tests/KernelGuest/go.mod",
                     "Tools/Release/image-package.py", "Tools/build-macos.sh",
                     ".github/workflows/ci.yml", "new/input", "ThirdParty/AvoPackages/LICENSE",
                     "ThirdParty/AvoPackages/NOTICE", "ThirdParty/AvoPackages/README.md"):
            self.assertTrue(ci_gate.depends_on("ci", path), path)

    def test_renderer_is_separate_from_engine(self):
        for pattern in (*ci_gate.RENDERER, "ThirdParty/ANGLE/LICENSE", "ThirdParty/ANGLE/NOTICE",
                        "Tests/Renderer/bc_3d_test.cpp", "Tests/Renderer/parallel_pipeline_test.cpp"):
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

    def test_window_walk_module_names_are_unique(self):
        # updates.py and input_smoke.py put these directories ahead of UISmoke.
        def modules(folder):
            return {item.name for item in pkgutil.iter_modules([str(ROOT / "Tests" / folder)])}

        walk = modules("UISmoke")
        for folder in ("Acceptance", "Fixtures"):
            with self.subTest(folder=folder):
                self.assertEqual(walk & modules(folder), set())

    def test_window_probe_inputs(self):
        for path in ("Tests/VirtualWindowProbe/Probe.swift", "Tests/Acceptance/window_probe_guest.py",
                     "Tests/SurfaceProbe/WindowCheck.swift", "Tests/AccessibilityWindowProbe/Probe.swift"):
            self.assertTrue(ci_gate.depends_on("ui-smoke", path), path)

    def test_app_does_not_construct_an_accessibility_tree(self):
        # The player must go through AccessibilityWatch and its sharing checks.
        for path in (ROOT / "macOS").rglob("*"):
            if path.is_file() and b"AccessibilityTree" in path.read_bytes():
                self.fail(f"{path} mentions AccessibilityTree")

    def check_bridge_declarations(self, visibility, allowed):
        bridge = ROOT / "Runtime/Accessibility"
        for path in bridge.rglob("*.swift"):
            source = re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', "", path.read_text(), flags=re.S)
            declarations = re.findall(
                rf"\b(?:{visibility})(?:(?:final|static|convenience|private\(set\))\s+)*"
                r"(?:(?:class|struct|enum|var|let|func)\s+)?(\w+)", source)
            self.assertCountEqual(declarations, allowed.get(path.name, []), path)

    def test_accessibility_package_api(self):
        self.check_bridge_declarations(r"package(?:\(set\))?\s+", {
            "AccessibilityTree.swift": [
                "DisplayGeometry", "init", "AccessibilityTree", "truncated", "roots",
                "focusedElement", "init", "inputFocusLost", "pictureChanged", "hitTest", "apply",
            ],
            "AccessibilityWatch.swift": ["init"],
        })

    def test_accessibility_probe_does_not_expand_the_public_api(self):
        # Only the session and watch expose an API outside this package.
        self.check_bridge_declarations(r"public\s+|open[ \t]+", {
            "AccessibilitySession.swift": [
                "AccessibilitySession", "State", "state", "explanation", "init", "setPaused",
                "stop", "canTurnOff", "canRequest", "inspectPermission", "requestPermission", "turnOff",
            ],
            "AccessibilityWatch.swift": [
                "AccessibilityWatch", "display", "sessionPublished", "setPaused", "stop",
            ],
        })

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

    def test_swift_assertion_effects(self):
        for path in (ROOT / "Tests").rglob("*.swift"):
            for line, message in swift_assertion_issues(path.read_text()):
                with self.subTest(location=f"{path.relative_to(ROOT)}:{line}"):
                    self.fail(message)

    def test_swift_assertion_scan(self):
        source = """
            func check() async throws {
                #expect(try read() == 1)
                try await withGuest(test: { client in #expect(try await client.features() == nil) })
                try await withFolder { root in
                    func read() throws -> Int { try load(root) }
                    #expect(
                        try read() == 1)
                    #expect(throws: Error.self) { try read() }
                }
                try await withFolder { root in
                    #expect(try read(root) == 1)
                    try save(root)
                }
                try await withGuest { client in #expect(await client.ready()) }
                try #require(try await result())
                #require(try await result())
                #require(await result())
                try take(#require(try result()))
                try withFolder { root in #expect((try? read(root)) == 1) }
                try withFolder { root in #expect(try read(root) == 1) /* try ignored */ }
            }
            func syncTest() { #expect(await ready()) }
        """
        self.assertEqual([line for line, _ in swift_assertion_issues(source)], [4, 7, 17, 18, 21, 23])

    def test_swift_assertion_scopes(self):
        # Checked with swiftc 6.4.4. A throws in another function's type
        # does not make this function or closure throwing.
        rejected = [
            "func f() throws { try wait(for: 1) { #expect(try value() == 1) } }",
            "func f(for second: Int) { #expect(try value() == 1) }",
            "func f(_ body: () throws -> Void) { #expect(try value() == 1) }",
            "func f() -> () throws -> Void { #expect(try value() == 1); return {} }",
            "let f: () throws -> Void = { #expect(try value() == 1) }",
            "func f() throws { try wrap { do { _ = try value() } catch {}; #expect(try value() == 1) } }",
        ]
        accepted = [
            "func f(_ body: () throws -> Void) throws { #expect(try value() == 1) }",
            "func f() throws\n  -> Void\n{ #expect(try value() == 1) }",
            "func f() async throws { try take(value: #require(await x())) }",
            "func f() throws { try wrap { do { _ = try value() } catch Failure.one {}; #expect(try value() == 1) } }",
        ]
        for source in rejected + accepted:
            with self.subTest(source=source):
                self.assertEqual(bool(list(swift_assertion_issues(source))), source in rejected)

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
        # A declaration in this file also covers inferred members like .zero.
        # NSPoint, NSSize and NSRect are aliases for the CoreGraphics types.
        geometry = re.compile(r"\b(?:(?:CG|NS)(?:Point|Size|Rect)|CGFloat|CGVector|CGAffineTransform)\b")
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
