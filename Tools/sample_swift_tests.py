"""Stream Swift test output and collect stacks if the test runner goes quiet."""

from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time


def helper_pids():
    # Match the full path because the process name can be truncated.
    helpers = subprocess.run(["pgrep", "-f", r"(^|/)swiftpm-testing-helper([[:space:]]|$)"],
                             stdout=subprocess.PIPE, text=True)
    return helpers.stdout.split()


def sample(pid):
    with tempfile.TemporaryDirectory() as folder:
        report = Path(folder) / "sample.txt"
        result = subprocess.run(["sample", pid, "3", "-file", report],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        stacks = report.read_bytes() if report.exists() else b""
        heading = f"\n::group::Swift test stacks for pid {pid}\n".encode()
        sys.stdout.buffer.write(heading + result.stdout + stacks + b"\n::endgroup::\n")
        sys.stdout.buffer.flush()


def run(command, quiet=90, interval=60):
    done = threading.Event()
    last_output = time.monotonic()

    def observe():
        rounds = 0
        next_sample = 0
        while rounds < 2:
            delay = max(last_output + quiet, next_sample) - time.monotonic()
            if delay > 0:
                if done.wait(delay):
                    return
                continue  # Output may have arrived during the wait.
            if process.poll() is not None:
                return
            try:
                pids = helper_pids()
            except OSError as error:
                print(f"Could not find Swift helpers: {error}", file=sys.stderr)
                return
            if pids:
                rounds += 1
            for pid in pids:
                try:
                    sample(pid)
                except OSError as error:
                    print(f"Could not sample {pid}: {error}", file=sys.stderr)
            next_sample = time.monotonic() + interval

    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        # Keep draining the pipe even while sample runs.
        observer = threading.Thread(target=observe)
        observer.start()
        try:
            while output := process.stdout.read1():
                last_output = time.monotonic()
                sys.stdout.buffer.write(output)
                sys.stdout.buffer.flush()
            status = process.wait()
        finally:
            done.set()
            observer.join()
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(run(sys.argv[1:]))
