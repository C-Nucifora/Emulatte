"""Exercise the Mac test observer without requiring Swift or sample."""

from contextlib import redirect_stderr, redirect_stdout
import io
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import MagicMock, patch

TOOLS = Path(__file__).resolve().parents[2] / "Tools"
sys.path.insert(0, str(TOOLS))
import sample_swift_tests as observer


class SampleSwiftTests(unittest.TestCase):
    def test_real_command_passes_through_output_and_status(self):
        child = "import os; os.write(1, b'first\\n'); os.write(2, b'last'); raise SystemExit(17)"
        result = subprocess.run([sys.executable, "-B", observer.__file__, sys.executable, "-c", child],
                                capture_output=True)
        self.assertEqual(result.returncode, 17)
        self.assertEqual(result.stdout, b"first\nlast")
        self.assertEqual(result.stderr, b"")

    def monotonic(self):
        return self.now

    def observe(self, end, status=0, writes=(), fail=False, stuck=None):
        self.now = 0
        self.samples = []
        self.processes = {name: MagicMock() for name in ("tests", "pgrep", "sample")}
        for process in self.processes.values():
            process.__enter__.return_value = process
        self.processes["tests"].poll.return_value = None
        self.processes["tests"].wait.return_value = status
        pids = b"123\n" if stuck else b"123\n456\n"
        self.processes["pgrep"].communicate.return_value = (pids, b"")
        pending = list(writes)

        def stall(timeout):
            self.now += timeout
            raise subprocess.TimeoutExpired(stuck, timeout)

        def popen(command, **kwargs):
            name = command[0]
            process = self.processes[name]
            if name == stuck:
                process.communicate.side_effect = stall
            elif name == "sample":
                _, pid, length, option, report = command
                self.assertEqual((length, option), ("3", "-file"))
                self.samples.append((self.now, pid))
                if fail:
                    process.communicate.return_value = (b"", f"unavailable {pid}\n".encode())
                else:
                    report.write_bytes(f"stack for {pid}\n".encode())
                    process.communicate.return_value = (b"", b"")
            return process

        def stream(process, done, output):
            # Run the observer inline. Deliver writes at their scheduled times
            # during each wait, just as the pipe reader would on another thread.
            def wait(delay):
                until = min(self.now + delay, end)
                while pending and pending[0][0] <= until:
                    self.now, data = pending.pop(0)
                    output(data)
                self.now = until
                if self.now >= end:
                    done.set()
                return done.is_set()

            done.wait = wait
            thread.return_value.start.assert_called_once_with()
            thread.call_args.kwargs["target"]()
            wait(end - self.now)
            return process.wait()

        stdout = io.TextIOWrapper(io.BytesIO())
        self.addCleanup(stdout.close)
        stderr = io.StringIO()
        with patch.object(observer, "time", self), patch.object(observer, "stream", stream), \
             patch.object(observer.threading, "Thread") as thread, patch.object(subprocess, "Popen", popen), \
             redirect_stdout(stdout), redirect_stderr(stderr):
            result = observer.run(["tests"])
        self.processes["tests"].kill.assert_not_called()
        self.assertEqual(result, status)
        return stdout.buffer.getvalue(), stderr.getvalue()

    def test_quiet_failure_samples_each_helper_once(self):
        output, errors = self.observe(end=100, status=17, writes=[(99, b"finished\n")])
        self.assertEqual(errors, "")
        self.assertTrue(output.endswith(b"finished\n"))
        self.assertEqual(self.samples, [(90, "123"), (90, "456")])
        for pid in (123, 456):
            self.assertIn(f"stack for {pid}\n".encode(), output)
        self.assertEqual(output.count(b"::group::"), 2)
        self.assertEqual(output.count(b"::endgroup::"), 2)

    def test_partial_output_keeps_the_observer_idle(self):
        writes = [(i * 10, b".") for i in range(1, 21)]
        output, errors = self.observe(end=210, writes=writes)
        self.assertEqual(output, b"." * 20)
        self.assertEqual(errors, "")
        self.processes["pgrep"].communicate.assert_not_called()

    def test_sampler_failure_does_not_fail_tests_or_repeat_forever(self):
        output, errors = self.observe(end=300, fail=True)
        self.assertEqual(errors, "")
        self.assertEqual(self.samples, [(90, "123"), (90, "456"), (150, "123"), (150, "456")])
        for pid in (123, 456):
            self.assertEqual(output.count(f"unavailable {pid}\n".encode()), 2)

    def test_stuck_diagnostics_time_out_without_stopping_tests(self):
        for tool in ("sample", "pgrep"):
            with self.subTest(tool=tool), patch.object(observer, "TOOL_TIMEOUT", 0.1):
                output, errors = self.observe(end=100, status=19, writes=[(99, b"done\n")], stuck=tool)
                self.assertEqual(output, b"done\n")
                self.processes[tool].kill.assert_called_once()
                self.assertAlmostEqual(self.processes[tool].communicate.call_args.kwargs["timeout"], 0.1)
                self.assertIn("timed out", errors)
                self.assertIn(tool, errors)

    def test_drain_ends_even_if_a_child_inherits_the_pipe(self):
        self.now = 0
        process = MagicMock()
        process.poll.side_effect = [None, 11]
        process.wait.return_value = 11
        process.stdout.read1.side_effect = [b"early", b"late"]
        done = observer.threading.Event()
        output = bytearray()
        errors = io.StringIO()

        def readable(readers, writers, exceptional, timeout):
            if not done.is_set():
                return readers, [], []
            # The inherited pipe stays open. Its next write is at second 11.
            self.now += timeout
            return (readers if self.now >= 11 else []), [], []

        with patch.object(observer, "time", self), patch.object(observer.select, "select", readable), \
             redirect_stderr(errors):
            result = observer.stream(process, done, output.extend)
        self.assertEqual(result, 11)
        self.assertEqual(output, b"early")
        self.assertEqual(self.now, 10)
        self.assertEqual(errors.getvalue(), "Test output pipe still open 10s after exit. Discarding later output.\n")
