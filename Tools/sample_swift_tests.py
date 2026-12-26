"""Stream Swift test output and collect stacks if the test runner goes quiet."""

from pathlib import Path
import select
import subprocess
import sys
import tempfile
import threading
import time


TOOL_TIMEOUT = 30
DRAIN_TIMEOUT = 10
JOIN_TIMEOUT = 5


def diagnostic(command, done):
    # Only the observer's own commands may be interrupted. Allow an in-flight
    # sample to finish after the tests exit, leaving time to reap it before join.
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as tool:
        start = time.monotonic()
        deadline = start + TOOL_TIMEOUT
        while True:
            if done.is_set():
                deadline = min(deadline, time.monotonic() + JOIN_TIMEOUT - 1)
            remaining = deadline - time.monotonic()
            try:
                return tool.communicate(timeout=min(remaining, 0.25))
            except subprocess.TimeoutExpired:
                if time.monotonic() >= deadline:
                    tool.kill()
                    raise subprocess.TimeoutExpired(command, deadline - start) from None


def sample(pid, done):
    with tempfile.TemporaryDirectory() as folder:
        report = Path(folder) / "sample.txt"
        out, err = diagnostic(["sample", pid, "3", "-file", report], done)
        stacks = report.read_bytes() if report.exists() else b""
        heading = f"\n::group::Swift test stacks for pid {pid}\n".encode()
        sys.stdout.buffer.write(heading + out + err + stacks + b"\n::endgroup::\n")
        sys.stdout.buffer.flush()


def stream(process, done, output):
    # A grandchild may keep the pipe open after swift test has exited.
    deadline = None
    while True:
        if deadline is None and process.poll() is not None:
            done.set()
            deadline = time.monotonic() + DRAIN_TIMEOUT
        timeout = 0.1 if deadline is None else deadline - time.monotonic()
        if timeout <= 0:
            print(f"Test output pipe still open {DRAIN_TIMEOUT}s after exit. Discarding later output.", file=sys.stderr)
            break
        if not select.select([process.stdout], [], [], timeout)[0]:
            continue
        data = process.stdout.read1()
        if not data:
            break
        output(data)
    return process.wait()


def run(command, quiet=90, interval=60):
    done = threading.Event()
    last_output = time.monotonic()

    def output(data):
        nonlocal last_output
        last_output = time.monotonic()
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()

    def observe():
        rounds = 0
        next_sample = 0
        while rounds < 2:
            delay = max(last_output + quiet, next_sample) - time.monotonic()
            if delay > 0:
                if done.wait(delay):
                    return
                continue  # Output may have arrived during the wait.
            if done.is_set() or process.poll() is not None:
                return
            try:
                # Match the full path because the process name can be truncated.
                out, err = diagnostic(["pgrep", "-f", r"(^|/)swiftpm-testing-helper([[:space:]]|$)"], done)
                if err:
                    sys.stderr.buffer.write(err)
                pids = out.decode().split()
            except (OSError, subprocess.TimeoutExpired) as error:
                print(f"Could not find Swift helpers: {error}", file=sys.stderr)
                return
            if pids:
                rounds += 1
            for pid in pids:
                if done.is_set():
                    return
                try:
                    sample(pid, done)
                except (OSError, subprocess.TimeoutExpired) as error:
                    print(f"Could not sample {pid}: {error}", file=sys.stderr)
            next_sample = time.monotonic() + interval

    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        observer = threading.Thread(target=observe, daemon=True)
        observer.start()
        try:
            status = stream(process, done, output)
        finally:
            done.set()
            observer.join(JOIN_TIMEOUT)
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(run(sys.argv[1:]))
