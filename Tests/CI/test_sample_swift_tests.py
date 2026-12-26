"""Exercise the Mac test observer without requiring Swift or sample."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[2] / "Tools"


class SampleSwiftTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tools = Path(folder.name)
        self.tool("pgrep", 'case "$*" in *swiftpm-testing-helper*) echo 123; echo 456;; esac')
        self.tool("sample", 'echo "sample $1 $2"; echo "stack for $1" > "$4"')

    def tool(self, name, body):
        path = self.tools / name
        path.write_text(f"#!/bin/sh\n{body}\n")
        path.chmod(0o755)

    def observe(self, script, interval=60):
        driver = ("import sys, sample_swift_tests; "
                  f"sys.exit(sample_swift_tests.run(sys.argv[1:], quiet=0.4, interval={interval}))")
        return subprocess.run(
            [sys.executable, "-B", "-c", driver, sys.executable, "-c", script],
            cwd=TOOLS, capture_output=True, text=True,
            env=dict(os.environ, PATH=f"{self.tools}:{os.environ['PATH']}"),
        )

    def test_quiet_failure_samples_each_helper_once(self):
        result = self.observe("import time; time.sleep(0.8); print('finished'); raise SystemExit(17)")
        self.assertEqual(result.returncode, 17, result.stderr)
        self.assertIn("finished\n", result.stdout)
        for pid in (123, 456):
            self.assertEqual(result.stdout.count(f"sample {pid} 3\n"), 1)
            self.assertIn(f"stack for {pid}\n", result.stdout)
        self.assertEqual(result.stdout.count("::group::"), 2)
        self.assertEqual(result.stdout.count("::endgroup::"), 2)

    def test_partial_output_keeps_the_observer_idle(self):
        result = self.observe(
            "import os, time\n"
            "for i in range(20):\n"
            "    os.write(1 + i % 2, b'.')\n"
            "    time.sleep(0.05)\n"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "." * 20)

    def test_sampler_failure_does_not_fail_tests_or_repeat_forever(self):
        self.tool("sample", 'echo "unavailable $1" >&2\n'
                  'python3 -c "import time; print(time.monotonic())"\nexit 1')
        result = self.observe("import time; time.sleep(1.3)", interval=0.2)
        self.assertEqual(result.returncode, 0, result.stderr)
        for pid in (123, 456):
            self.assertEqual(result.stdout.count(f"unavailable {pid}\n"), 2)
        times = [float(line) for line in result.stdout.splitlines() if line[:1].isdigit()]
        self.assertGreaterEqual(times[2] - times[1], 0.2)
