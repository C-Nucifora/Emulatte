"""Exercise the Mac test observer without requiring Swift or sample."""

from contextlib import redirect_stderr
import io
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

TOOLS = Path(__file__).resolve().parents[2] / "Tools"
sys.path.insert(0, str(TOOLS))
import sample_swift_tests as observer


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

    def observe(self, script, interval=60, setup=""):
        driver = ("import sys, sample_swift_tests as observer\n"
                  f"{setup}\n"
                  f"sys.exit(observer.run(sys.argv[1:], quiet=0.4, interval={interval}))")
        return subprocess.run(
            [sys.executable, "-B", "-c", driver, sys.executable, "-c", script],
            cwd=TOOLS, capture_output=True, text=True,
            env=dict(os.environ, PATH=str(self.tools)),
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
        self.assertEqual(result.stderr, "")

    def test_sampler_failure_does_not_fail_tests_or_repeat_forever(self):
        self.tool("sample", 'echo "unavailable $1" >&2\n'
                  f'{shlex.quote(sys.executable)} -c "import time; print(time.monotonic())"\nexit 1')
        result = self.observe("import time; time.sleep(1.3)", interval=0.2)
        self.assertEqual(result.returncode, 0, result.stderr)
        for pid in (123, 456):
            self.assertEqual(result.stdout.count(f"unavailable {pid}\n"), 2)
        times = [float(line) for line in result.stdout.splitlines() if line[:1].isdigit()]
        self.assertGreaterEqual(times[2] - times[1], 0.2)

    def test_stuck_diagnostics_time_out_without_stopping_tests(self):
        for tool in ("sample", "pgrep"):
            with self.subTest(tool=tool):
                # Neither tool starts a process. Only the stuck tool advances
                # the clock, by exactly the timeout passed to communicate.
                processes = {name: MagicMock() for name in ("tests", "pgrep", "sample")}
                for process in processes.values():
                    process.__enter__.return_value = process
                processes["tests"].poll.return_value = None
                processes["tests"].wait.return_value = 19
                processes["tests"].stdout.read1.return_value = b""
                processes["pgrep"].communicate.return_value = (b"123\n", b"")
                clock = MagicMock()
                clock.monotonic.return_value = 0

                def stall(timeout):
                    clock.monotonic.return_value += timeout
                    processes["tests"].poll.return_value = 19
                    raise subprocess.TimeoutExpired(tool, timeout)

                # Finish the observer before the test command reports EOF.
                def inline_thread(target, daemon):
                    return MagicMock(start=target)

                processes[tool].communicate.side_effect = stall
                errors = io.StringIO()
                with patch.object(observer, "time", clock), patch.object(observer, "TOOL_TIMEOUT", 0.1), \
                     patch.object(subprocess, "Popen", side_effect=lambda cmd, **kw: processes[cmd[0]]), \
                     patch.object(observer.threading, "Thread", inline_thread), \
                     patch.object(observer.select, "select", return_value=([1], [], [])), redirect_stderr(errors):
                    status = observer.run(["tests"], quiet=0, interval=0)
                self.assertEqual(status, 19)
                processes["tests"].kill.assert_not_called()
                processes[tool].kill.assert_called_once()
                processes[tool].communicate.assert_called_once_with(timeout=0.1)
                self.assertIn("timed out", errors.getvalue())
                self.assertIn(tool, errors.getvalue())

    def test_drain_ends_even_if_a_child_inherits_the_pipe(self):
        result = self.observe(
            "import os, time\n"
            "if os.fork() == 0:\n"
            "    os.write(1, b'early')\n"
            "    time.sleep(1)\n"
            "    try: os.write(1, b'late')\n"
            "    except BrokenPipeError: pass\n"
            "else: raise SystemExit(11)\n",
            setup="observer.DRAIN_TIMEOUT = 0.2",
        )
        self.assertEqual(result.returncode, 11, result.stderr)
        self.assertEqual(result.stdout, "early")
        self.assertEqual(result.stderr, "Test output pipe still open 0.2s after exit. Discarding later output.\n")
