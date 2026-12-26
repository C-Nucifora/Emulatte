"""Correlate one case with the development guest and fixture's capture messages."""

from contextlib import contextmanager
import re
import signal
import subprocess
import threading
import time
import uuid

from mirror import cleanup

TAG = "EmulatteCapture"
RECORD = re.compile(r"ns=\d+ source=(guest|fixture) (step=\w+|sample=\d+|failed|ended)(?: .*)?")


class CaptureLog:
    def __init__(self):
        self.last = {}
        self.failure = None
        self.termination = None
        self.sample = None
        self.file = None
        self.closed = False
        self.lock = threading.Lock()
        self.reverse = None

    def host(self, step):
        if self.file:
            self.record("host", step, f"ns={time.monotonic_ns()} source=host step={step}")

    def record(self, source, step, line):
        with self.lock:
            if step:
                self.last[source] = step
                if source == "guest" and step == "accepted":
                    self.failure = self.termination = self.sample = None
            elif " source=guest ended " in line:
                self.termination = line.partition("source=guest ")[2]
            elif " source=guest failed " in line:
                self.failure = line.partition(" failed ")[2]
            else:
                self.sample = line.partition("source=guest ")[2]
            print(line, file=self.file, flush=True)

    def read(self, stream, marker, finished):
        started = False
        active = None
        for raw in stream:
            line = raw.strip()
            reverse = self.reverse
            if line == marker:
                started = True
            elif started and line == marker + "-end":
                finished.set()
                return
            elif started and reverse and line == reverse[0]:
                active = line
                self.failure = None
                self.host("share_first_begin")
            elif started and reverse and line == reverse[0] + "-end":
                token, result, done = reverse
                match = re.match(r"after=(\w+) reason=(\w+)", self.failure or "")
                if active == token and match:
                    result.update(after=match[1], reason=match[2])
                active = None
                self.host("share_first_end")
                self.failure = None
                done.set()
            elif started and (match := RECORD.fullmatch(line)):
                source, event = match.groups()
                step = event[5:] if event.startswith("step=") else None
                self.record(source, step, line)

    @contextmanager
    def share_first(self, lab):
        """Bracket the refusal on Android's log stream, independent of host delivery lag."""
        result = dict(after=None, reason="unknown")
        if not self.file:
            yield result
            return
        token = "reverse-" + uuid.uuid4().hex
        done = threading.Event()
        mark = ("log", "-p", "i", "-t", TAG)
        self.reverse = token, result, done
        try:
            lab.shell(*mark, token)
            yield result
            lab.shell(*mark, token + "-end")
            if not done.wait(lab.timeout):
                raise TimeoutError("Missing share-first log marker")
        finally:
            self.reverse = None

    def complete(self):
        return (self.closed and self.sample is not None and self.last.get("guest") == "first_frame_sent"
                and self.last.get("fixture") in ("palette_added", "palette_committed"))

    def summary(self):
        parts = [f"last_guest={self.last.get('guest', 'none')}",
                 f"last_fixture={self.last.get('fixture', 'none')}",
                 f"last_host={self.last.get('host', 'none')}"]
        if self.failure:
            parts.append(self.failure)
        if self.termination:
            parts.append(self.termination)
        if self.sample:
            parts.append(self.sample)
        return " ".join(parts)

    @contextmanager
    def collect(self, lab, folder):
        # A fresh marker excludes earlier attempts without clearing anyone's logs.
        marker = "capture-" + uuid.uuid4().hex
        mark = ("log", "-p", "i", "-t", TAG)
        lab.shell(*mark, marker)
        finished = threading.Event()
        cmd = [*lab.adb, "logcat", "-b", "main", "-v", "raw", "-s", TAG + ":I"]
        with (folder / "capture.log").open("w") as log, subprocess.Popen(
                cmd, stdout=subprocess.PIPE, text=True, errors="replace") as process:
            self.file = log
            reader = threading.Thread(target=self.read, args=(process.stdout, marker, finished))
            reader.start()
            try:
                yield
            finally:
                try:
                    lab.shell(*mark, marker + "-end")
                    self.closed = finished.wait(lab.timeout)
                    if not self.closed:
                        print("Incomplete capture.log. Check adb logcat and the development APKs.", flush=True)
                except (OSError, ValueError, subprocess.SubprocessError) as error:
                    print(f"Could not finish capture.log: {error}", flush=True)
                finally:
                    with cleanup("logcat shutdown"):
                        process.terminate()
                        reader.join()
                    self.file = None


class DiagnosisTimeout(Exception):
    pass


@contextmanager
def diagnosis_deadline():
    """Leave time to release the engine display and remove the persistent switch."""
    def expired(signum, frame):
        signal.signal(signal.SIGALRM, cleanup_expired)
        signal.alarm(25)
        raise DiagnosisTimeout("diagnose exceeded 90 seconds")

    def cleanup_expired(signum, frame):
        raise SystemExit("Cleanup timed out. Delete emulatte_lab_capture and check the test display.")

    previous = signal.signal(signal.SIGALRM, expired)
    try:
        signal.alarm(90)
        yield
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)
