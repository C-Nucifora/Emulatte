"""Drive the synthetic picker, public posts and PIN lock on a disposable image."""

from concurrent.futures import ThreadPoolExecutor, TimeoutError as WorkerTimeout
from contextlib import contextmanager, ExitStack
from pathlib import Path
import re
import secrets
import select
import socket
import subprocess
import time
import uuid

from accessibility import snapshot, watch
from device_common import ROOT
from lab_cases import PACKAGE, named
from lab_lock import check_lock, pending_write
from launch import adb
from protocol import Rejected, require

LISTENER = "org.local.emulatte.guest/.PublicNotifications"


def pin_command(args):
    return ["adb", "-s", args.adb, "shell", "-T", Path(__file__).with_suffix(".sh").read_text()]


def pin_input(stream, *, close=False):
    try:
        if close:
            stream.close()
        else:
            stream.write(f"{secrets.randbelow(90000000) + 10000000}\n".encode())
            stream.flush()
        return True
    except BrokenPipeError:
        # The shell can refuse an existing credential before reading stdin.
        return False
    except OSError as error:
        number = error.errno
    # Never propagate a stream's copy of the input in the exception chain.
    advice = ". Discard this instance." if close else ""
    raise OSError(number, "PIN shell input failed" + advice)


def finish_pin(proc, timeout):
    """Close the input. Return the exit status, or None if the shell did not finish."""
    status = None
    try:
        pin_input(proc.stdin, close=True)
    finally:
        try:
            status = proc.wait(timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            proc.kill()  # adbd sends the remote shell SIGHUP on disconnect.
    return status


def unconfirmed(status):
    ending = "did not finish" if status is None else f"exited with status {status}"
    return (f"PIN shell {ending}. Could not confirm PIN cleanup. "
            "Android may still have the lab PIN. Discard this instance.")


@contextmanager
def temporary_pin(args):
    # The shell installs its own cleanup before setting the PIN. Never include
    # the PIN in host command arguments, exceptions or the session report.
    with subprocess.Popen(pin_command(args), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, start_new_session=True) as proc:
        installed = False
        try:
            if pin_input(proc.stdin):
                ready, _, _ = select.select([proc.stdout], [], [], args.timeout)
                if not ready:
                    raise TimeoutError("PIN shell did not report ready before the deadline")
                installed = proc.stdout.readline() == b"ready\n"
                if installed:
                    yield
        except BaseException as error:
            # The shell may have set the PIN before it could report ready.
            status = finish_pin(proc, args.timeout)
            if status != 0:
                problem = str(error).rstrip(".") or type(error).__name__
                raise ValueError(f"{problem}. {unconfirmed(status)}") from error
            raise
        status = finish_pin(proc, args.timeout)
        require(status is not None and (status == 0 or not installed), unconfirmed(status))
        require(installed, f"PIN shell exited with status {status} before ready. "
                "Check for an existing credential. If you did not set one, Android may "
                "still have the lab PIN. Discard this instance.")


def broadcast(run, op, number=0):
    return ("am", "broadcast", "--receiver-foreground", "-p", PACKAGE,
            "-a", PACKAGE + ".STEP", "--es", "run", run,
            "--es", "op", op, "--ei", "number", str(number))


def start_worker(run):
    return ("am", "start", "-W", "--display", "0", "-n",
            PACKAGE + "/.FileActivity", "--es", "run", run)


class Worker:
    def __init__(self, guest, args):
        self.guest, self.args = guest, args
        self.run = uuid.uuid4().hex

    def shell(self, *command):
        return adb(self.args, "shell", *command)

    def step(self, op, number=0):
        reply = self.shell(*broadcast(self.run, op, number))
        match = re.search(r'data="([a-z-]+)"', reply)
        require(match, "No reply from the lab file worker")
        return match[1]

    def wait(self, observe, message, expected=(True,)):
        deadline = time.monotonic() + self.args.timeout
        while (last := observe()) not in expected:
            if time.monotonic() >= deadline:
                raise TimeoutError(f"{message}. Last observation {last}")
            time.sleep(0.1)

    def post(self, number):
        self.step("post", number)

    @staticmethod
    def verify(post, number):
        require(post["package"] == PACKAGE and post["text"] == f"Synthetic notification {number}",
                "Expected only the lab notification")

    def open_file(self, grant, folder, root):
        # The picker queries the folder over the reverse socket before it can show the file.
        with ThreadPoolExecutor() as worker, ExitStack() as stack:
            pending = worker.submit(pending_write, folder, root, self.args.bytes, True)
            try:
                primary = watch(stack, self.guest, 0, grant)
                self.step("pick")
                deadline = time.monotonic() + self.args.timeout
                last = 0
                while True:
                    last, nodes, _, _ = snapshot(primary, deadline, last)
                    node = named(nodes, "lab.bin")
                    if node:
                        self.guest.call("a11y.action", display=0, grant=grant, node=node, action="click")
                        break
                self.wait(lambda: self.step("status"), "Picker did not open lab.bin", ("open",))
                self.step("write")
                try:
                    return pending.result(timeout=self.args.timeout)
                except (TimeoutError, WorkerTimeout, socket.timeout) as error:
                    raise TimeoutError(f"Waiting for lab.bin write, status={self.step('status')}") from error
            finally:
                if not pending.done():
                    folder[0].shutdown(socket.SHUT_RDWR)

    @contextmanager
    def locked(self):
        with temporary_pin(self.args):
            self.lock()
            yield

    def lock(self):
        self.shell("input", "keyevent", "KEYCODE_SLEEP")

        def locked():
            # A second attach cannot replace the active share.
            try:
                self.guest.call("folder.attach", root=ROOT)
            except Rejected as error:
                return error.code
            raise ValueError("The existing lab folder disappeared")

        self.wait(locked, "Android did not lock. Check the PIN and immediate lock setting", ("locked",))

    def retry(self):
        self.wait(lambda: self.step("status"), "Write did not finish", ("short", "written"))
        self.step("retry")
        self.wait(lambda: self.step("status"), "Open file access was not blocked", ("blocked",))


def pin_case(cases):
    args, guest = cases.args, cases.lab.guest
    args.bytes = 16 << 20
    driver = Worker(guest, args)
    with ExitStack() as stack:
        if not guest.call("notifications.status")["allowed"]:
            driver.shell("cmd", "notification", "allow_listener", LISTENER)
            stack.callback(driver.shell, "cmd", "notification", "disallow_listener", LISTENER)
            driver.wait(lambda: guest.call("notifications.status")["allowed"],
                        "Android did not grant notification access")
        cases.launch("large")
        launch = driver.shell(*start_worker(driver.run))
        require("Status: ok" in launch, "Could not start the file worker")
        check_lock(stack, guest, args, cases.emit, driver)
