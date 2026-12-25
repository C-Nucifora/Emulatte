"""Run a regression test against old code in the proof workflow's fresh checkout."""

import os
from pathlib import Path
import re
import subprocess
import sys


def commit(ref):
    if not re.fullmatch(r"[a-fA-F0-9]{40}", ref):
        raise ValueError("Use a full commit SHA")
    kind = subprocess.run(["git", "cat-file", "-t", ref], capture_output=True, text=True)
    if kind.returncode or kind.stdout.strip() != "commit":
        raise ValueError(f"Expected a commit in the checkout: {ref}")
    return ref.lower()


def test_path(suite, name):
    if suite == "python":
        pattern = r"Tests/(?:Acceptance|Android|CI|Compatibility|Docs|Probe)/test_[a-zA-Z0-9_]+\.py"
    elif suite in ("swift-linux", "swift-macos"):
        pattern = r"Tests/[a-zA-Z0-9_]+Tests/(?:[a-zA-Z0-9_]+/)*[a-zA-Z0-9_]+Tests\.swift"
    else:
        raise ValueError(f"Unknown suite: {suite}")
    if not re.fullmatch(pattern, name):
        raise ValueError(f"Invalid test file for {suite}: {name!r}")
    return Path(name)


def prepare(base_ref, test_ref, path):
    if subprocess.check_output(["git", "status", "--porcelain"]):
        raise ValueError("Use a clean checkout for a proof")
    base = commit(base_ref)
    tests = commit(test_ref)
    entry = subprocess.check_output(
        ["git", "--literal-pathspecs", "ls-tree", tests, "--", path], text=True,
    )
    if not entry.startswith(("100644 blob ", "100755 blob ")):
        raise ValueError(f"Expected a regular file at {test_ref}:{path}")
    print(f"Testing {base} with {path} from {tests}")
    subprocess.run(["git", "switch", "--detach", base], check=True)
    if any(parent.is_symlink() for parent in path.parents) or path.is_symlink():
        raise ValueError(f"Refusing a symlink in the old checkout: {path}")
    subprocess.run(["git", "--literal-pathspecs", "restore", "--source", tests, "--", path], check=True)


def command(suite, path, selection):
    if not selection.strip() or selection.startswith("-"):
        raise ValueError("Supply a test filter")
    if suite == "python" and path.suffix == ".py":
        if not re.fullmatch(r"\w+\.test\w*", selection):
            raise ValueError("Use Class.test_method for Python")
        module = ".".join(path.with_suffix("").parts)
        return [sys.executable, "-B", "-m", "unittest", "-v", f"{module}.{selection}"]
    if suite in ("swift-linux", "swift-macos") and path.suffix == ".swift":
        return ["swift", "test", "-Xswiftc", "-warnings-as-errors", "--filter", selection]
    raise ValueError(f"Wrong test file for {suite}")


def proved(result, path, expected):
    if result.returncode != 1 or not expected.strip():
        return False
    log = result.stdout
    if path.suffix == ".py":
        return (
            re.search(r"^FAILED \(failures=[1-9]\d*\)$", log, re.MULTILINE) is not None
            and any(line.startswith("AssertionError:") and expected in line for line in log.splitlines())
        )

    # Swift Testing prints a summary for each bundle. A compiler diagnostic,
    # unmatched filter or crashed helper cannot substitute for a failed test.
    if "exited with unexpected signal" in log or not re.search(
        r"Test run with [1-9]\d* tests? in \d+ suites? failed after", log,
    ):
        return False
    issues = re.finditer(
        rf"recorded an issue.* at {re.escape(path.name)}:\d+:\d+: "
        r"(?:Expectation failed: |Issue recorded\n↳ )(.+)", log,
    )
    return any(expected in issue[1] for issue in issues)


def main():
    path = test_path(os.environ["SUITE"], os.environ["TEST_FILE"])
    cmd = command(os.environ["SUITE"], path, os.environ["FILTER"])
    prepare(os.environ["BASE_REF"], os.environ["TEST_REF"], path)
    result = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(result.stdout)
    if not proved(result, path, os.environ["EXPECTED"]):
        sys.exit("The selected test did not report the expected assertion failure.")
    print("The selected test reproduced the expected failure.")


if __name__ == "__main__":
    main()
