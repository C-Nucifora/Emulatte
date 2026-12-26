"""Review new ways a Swift test can block. Run with unittest discover -s Tests/CI."""

from collections import Counter
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Tools"))
import ci_gate


RULES = "CONTRIBUTING.md#keep-swift-tests-from-getting-stuck"
BASELINE = Path(__file__).with_name("swift_waits.json")
REVIEW = {
    "DispatchQueue.global": "rule 1, keep release work off shared queues",
    "DispatchSemaphore.wait": "rule 1, check which thread signals the semaphore",
    "DispatchGroup.wait": "rule 1, check which threads leave the group",
    "sleep": "rules 2 and 4, prefer a controlled clock or observed event",
    "usleep": "rules 2 and 4, prefer a controlled clock or observed event",
    "Thread.sleep": "rules 2 and 4, prefer a controlled clock or observed event",
    "withCheckedContinuation": "rule 3, bound the wait if the feature never resumes it",
    "withCheckedThrowingContinuation": "rule 3, bound the wait if the feature never resumes it",
}


def swift_files(root):
    for folder, dirs, files in os.walk(root / "Tests"):
        folder = Path(folder)
        dirs[:] = [d for d in dirs if ci_gate.depends_on(
            "ci", (folder / d).relative_to(root).as_posix() + "/")]
        for name in sorted(files):
            path = folder / name
            if name.endswith(".swift") and not path.is_symlink():
                yield path.relative_to(root).as_posix(), path.read_text(encoding="utf-8")


# Keep offsets and newlines. A marker must be in a real line comment.
TOKEN = re.compile(r'//[^\n]*|/\*|(?P<hash>#*)(?P<quote>"""|")')
BLOCK = re.compile(r'/\*|\*/')
MARKER = re.compile(r'//\s*test-wait-ok(?:\s+(.*))?')


def code_and_markers(source):
    chunks = []
    markers = {}
    start = 0
    while match := TOKEN.search(source, start):
        chunks.append(source[start:match.start()])
        end = match.end()
        if match[0] == "/*":
            depth = 1
            for token in BLOCK.finditer(source, end):
                depth += 1 if token[0] == "/*" else -1
                if not depth:
                    end = token.end()
                    break
            else:
                end = len(source)
        elif match[0].startswith("//"):
            if marker := MARKER.fullmatch(match[0]):
                markers[source.count("\n", 0, match.start()) + 1] = (marker[1] or "").strip()
        else:
            hashes = match["hash"]
            close = re.escape(match["quote"] + hashes)
            # Skip escaped quotes, including Swift's raw string escapes.
            string = re.compile(r'\\' + hashes + r'.|' + close, re.DOTALL)
            newline = source.find("\n", end) if match["quote"] == '"' else -1
            limit = len(source) if newline == -1 else newline
            for token in string.finditer(source, end, limit):
                if token[0][0] == '"':
                    end = token.end()
                    break
            else:
                end = limit
        chunks.append(re.sub(r"[^\n]", " ", source[match.start():end]))
        start = end
    chunks.append(source[start:])
    return "".join(chunks), markers


# Recognise direct declarations and typed parameters in this file. This cannot
# resolve aliases, shadowed names or members declared in other files.
DECLARATION = re.compile(
    r"\b(\w+)\s*(?::\s*|=\s*)(?:Dispatch\s*\.\s*)?(DispatchSemaphore|DispatchGroup)\b")
CALL = re.compile(
    r"\b(DispatchQueue\s*\.\s*global|Thread\s*\.\s*sleep)\s*\("
    r"|\b(withChecked(?:Throwing)?Continuation)\s*[({]"
    r"|\b(?:(?:Darwin|Glibc)\s*\.\s*)?(u?sleep)\s*\("
    r"|\b(\w+)\s*[?!]?\s*\.\s*wait\s*\("
    r"|\b(DispatchSemaphore|DispatchGroup)\s*\([^()]*\)\s*\.\s*wait\s*\(")


def calls(path, code):
    types = dict(DECLARATION.findall(code))
    for match in CALL.finditer(code):
        direct, continuation, sleep, receiver, constructor = match.groups()
        if direct:
            shape = re.sub(r"\s+", "", direct)
        elif sleep:
            if code[:match.start()].rstrip().endswith("."):
                continue  # Task.sleep and other methods.
            shape = sleep
        elif continuation:
            if path.startswith("Tests/TestSupport/"):
                continue
            shape = continuation
        else:
            kind = constructor or types.get(receiver)
            if not kind:
                continue
            shape = kind + ".wait"
        yield code.count("\n", 0, match.start()) + 1, shape


def scan(files):
    entries = []
    errors = []
    for path, source in files:
        code, markers = code_and_markers(source)
        lines = code.splitlines()
        for number, reason in markers.items():
            if not reason:
                errors.append(f"{path}:{number} test-wait-ok needs a reason. See {RULES}")
        for number, shape in calls(path, code):
            if markers.get(number):
                continue
            entries.append((path, shape, lines[number - 1].strip(), number))
    return entries, errors


def recorded(entries):
    result = {}
    for path, shape, line, _ in entries:
        result.setdefault(path, {}).setdefault(shape, []).append(line)
    return result


def refresh(files, destination):
    entries, errors = scan(files)
    if errors:
        raise SystemExit("\n".join(errors))
    destination.write_text(json.dumps(recorded(entries), indent=2, sort_keys=True) + "\n",
                           encoding="utf-8")


def counts(baseline):
    # Count equal lines separately. Moving a line leaves its entry valid, but
    # removing one wait cannot hide a different new wait in the same file.
    return Counter((path, shape, line) for path, shapes in baseline.items()
                   for shape, lines in shapes.items() for line in lines)


def check(files, baseline):
    entries, errors = scan(files)
    previous = counts(baseline)
    for path, shape, line, number in entries:
        key = path, shape, line
        if previous[key]:
            previous[key] -= 1
        else:
            errors.append(
                f"{path}:{number} {shape} needs review under {REVIEW[shape]}. "
                f"Fix the wait or add // test-wait-ok <reason> on this line. See {RULES}")
    for path, shape, line in previous.elements():
        print(f"Stale entry in {BASELINE.name} for {path} {shape} on `{line}`")
    return errors


class SwiftWaitTests(unittest.TestCase):
    def test_repository(self):
        errors = check(swift_files(ROOT), json.loads(BASELINE.read_text()))
        if errors:
            self.fail("\n".join(errors))

    def test_refresh_preserves_duplicates_and_skips_justified_calls(self):
        path = "Tests/Example.swift"
        line = "Thread.sleep(forTimeInterval: 1)"
        source = "\n".join([line, line, "DispatchQueue.global() // test-wait-ok Measures the shared queue."])
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / BASELINE.name
            output.write_text('{"Tests/Gone.swift": {"Thread.sleep": ["Thread.sleep()"]}}')
            refresh([(path, source)], output)
            saved = output.read_text()
            self.assertEqual(json.loads(saved), {path: {"Thread.sleep": [line, line]}})
            self.assertEqual(check([(path, source)], json.loads(saved)), [])
            with self.assertRaisesRegex(SystemExit, "needs a reason"):
                refresh([(path, line + " // test-wait-ok")], output)
            self.assertEqual(output.read_text(), saved)

    def test_new_call_and_duplicate(self):
        path = "Tests/Example.swift"
        line = "Thread.sleep(forTimeInterval: 1)"
        errors = check([(path, line + "\n" + line)], {path: {"Thread.sleep": [line]}})
        self.assertEqual(len(errors), 1)
        for part in [path + ":2", "Thread.sleep", "rule", RULES, "Fix the wait", "// test-wait-ok <reason>"]:
            self.assertIn(part, errors[0])

    def test_replacing_a_wait_still_requires_review(self):
        path = "Tests/Example.swift"
        baseline = {path: {"Thread.sleep": ["Thread.sleep(forTimeInterval: 1)"]}}
        with redirect_stdout(io.StringIO()):
            errors = check([(path, "Thread.sleep(forTimeInterval: 2)")], baseline)
        self.assertEqual(len(errors), 1)

    def test_removed_call_and_file(self):
        path = "Tests/Example.swift"
        baseline = {path: {"DispatchGroup.wait": ["group.wait()"]}}
        for files in [[], [(path, "let group = DispatchGroup()")]]:
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(check(files, baseline), [])
            self.assertIn(path + " DispatchGroup.wait", out.getvalue())

    def test_marker_only_covers_its_line_and_needs_a_reason(self):
        path = "Tests/Example.swift"
        call = "DispatchQueue.global()"
        marker = " // test-wait-ok "
        allowed = call + marker + "The test measures the global queue."
        self.assertEqual(check([(path, allowed)], {}), [])
        for suffix in [" // test-wait-ok", marker]:
            self.assertIn("needs a reason", check([(path, call + suffix)], {})[0])
        self.assertEqual(len(check([(path, allowed + "\n" + call)], {})), 1)
        self.assertEqual(len(check([(path, call + ' + "// test-wait-ok reason"')], {})), 1)

    def test_comments_and_strings(self):
        source = r'''
        // Thread.sleep()
        /* /* nested */ DispatchQueue.global() */
        let a = "escaped \" withCheckedContinuation { }"
        let b = ##"raw " Thread.sleep() "##
        let c = #"""
        // test-wait-ok
        DispatchQueue.global()
        """#
        Thread.sleep(forTimeInterval: 1)
        '''
        errors = check([("Tests/Example.swift", source)], {})
        self.assertEqual(len(errors), 1)
        self.assertIn(":10 Thread.sleep", errors[0])

    def test_unmatched_quote_in_a_regex_does_not_hide_the_next_line(self):
        source = 'let pattern = /"/\nThread.sleep(forTimeInterval: 1)'
        errors = check([("Tests/Example.swift", source)], {})
        self.assertEqual(len(errors), 1)
        self.assertIn(":2 Thread.sleep", errors[0])

    def test_blocking_sleep_calls(self):
        source = """
        usleep(10)
        sleep(1)
        Darwin.sleep(1)
        Glibc.usleep(10)
        try await Task.sleep(for: .seconds(1))
        try await clock . sleep(until: deadline)
        """
        self.assertEqual([s for _, s in calls("Tests/Example.swift", source)],
                         ["usleep", "sleep", "sleep", "usleep"])

    def test_optional_semaphore_waits(self):
        source = "var s: DispatchSemaphore?\ns?.wait()\ns!.wait()"
        self.assertEqual(list(calls("Tests/Example.swift", source)),
                         [(2, "DispatchSemaphore.wait"), (3, "DispatchSemaphore.wait")])

    def test_waits_and_continuations(self):
        source = """
        let group = DispatchGroup()
        func work(_ gate: DispatchSemaphore) {
            gate.wait()
            self.group
                .wait(timeout: .now())
            DispatchSemaphore(value: 0).wait()
            handoff.wait()
            .wait(duration: 1)
            await withCheckedContinuation { _ in }
            try await withCheckedThrowingContinuation({ _ in })
        }
        """
        expected = ["DispatchSemaphore.wait", "DispatchGroup.wait", "DispatchSemaphore.wait"]
        self.assertEqual([s for _, s in calls("Tests/TestSupport/A.swift", source)], expected)
        self.assertEqual([s for _, s in calls("Tests/Other/A.swift", source)],
                         expected + ["withCheckedContinuation", "withCheckedThrowingContinuation"])

    def test_excluded_folders_are_pruned_before_reading(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            excluded = root / "Tests/Acceptance"
            excluded.mkdir(parents=True)
            (excluded / "Unreadable.swift").write_bytes(b"\xff")
            (root / "Tests/Example.swift").write_text("Thread.sleep()")
            self.assertEqual(list(swift_files(root)), [("Tests/Example.swift", "Thread.sleep()")])


if __name__ == "__main__":
    if sys.argv[1:] == ["--refresh"]:
        refresh(swift_files(ROOT), BASELINE)
    else:
        unittest.main()
