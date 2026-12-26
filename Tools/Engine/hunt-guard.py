#!/usr/bin/env python3
"""hunt-guard.py GB COMMAND... runs a command that may write so much and no more.

It counts what the whole Mac writes to all its disks from the start, from the
same counters as Tests/PunchLab. It looks once a second and ends the command and
all it started at the limit, or as soon as nobody can say how much was written.

The command can also ask before it goes on. AVO_GUARD has two descriptors: it
writes a line to the second and reads `go` or `stop` from the first. `stop` comes
when less than two rounds of the hunt are left, so that it can end by itself.

The counter is read afterwards, so by itself it enforces nothing. What bounds the
hunt is that a round has a known size: see ROUND in hunt.rs. For the checkout and
the build there is no such bound, only the look once a second.
"""
import os
import plistlib
import select
import shutil
import signal
import subprocess
import sys
import time
from xml.parsers.expat import ExpatError

GB = 10 ** 9
ROUND = 0.25  # GB, what a round gives macOS to write at most, with its finds: ROUND_MB in hunt.rs
RESERVE = 2 * ROUND
FLOOR = 20  # GB that have to be free on the disk of /tmp, at the start and all the time
OVER = 3  # exit status


class Unknown(Exception):
    pass


class Meter:
    def __init__(self):
        self.total, self.last = 0, self.disks()
        self.room()

    @staticmethod
    def room():
        free = shutil.disk_usage("/tmp").free / GB
        if free < FLOOR:
            raise Unknown(f"only {free:.0f} GB are free, and {FLOOR} are the least")

    @staticmethod
    def disks():
        """{disk: bytes written since it came}"""
        done = subprocess.run(["ioreg", "-a", "-l", "-r", "-c", "IOBlockStorageDriver", "-d", "2"], capture_output=True, timeout=5)
        if done.returncode:
            raise Unknown(f"ioreg ended with {done.returncode}")
        out = done.stdout
        try:
            found = {row["IORegistryEntryID"]: int(row["Statistics"]["Bytes (Write)"]) for row in (plistlib.loads(out) if out else [])}
        except (KeyError, TypeError, ValueError, ExpatError, plistlib.InvalidFileException):
            found = {}
        if not found:
            raise Unknown("ioreg does not say how much was written")
        return found

    def used(self):
        """Since the start. A disk that comes counts with all it has written."""
        self.room()
        now = self.disks()
        for disk, before in self.last.items():
            if disk not in now:
                raise Unknown("a disk went away, so nobody knows what was written to it")
            if now[disk] < before:
                raise Unknown("the counter of a disk went backwards")
        self.total += sum(written - self.last.get(disk, 0) for disk, written in now.items())
        self.last = now
        return self.total / GB


def end(child):
    """All that the command started has its process group."""
    for number, seconds in ((signal.SIGTERM, 15), (signal.SIGKILL, 15)):
        try:
            os.killpg(child.pid, number)
        except ProcessLookupError:
            return
        try:
            child.wait(seconds)
        except subprocess.TimeoutExpired:
            continue


def main():
    try:
        budget, command = float(sys.argv[1]), sys.argv[2:]
        if not RESERVE < budget < 1000 or not command:
            raise ValueError
    except (IndexError, ValueError):
        print(f"hunt-guard: needs a budget in GB, more than {RESERVE}, and a command", file=sys.stderr)
        return 2
    try:
        meter = Meter()
    except (Unknown, OSError, subprocess.SubprocessError) as why:
        print(f"hunt-guard: REFUSED: {why}", file=sys.stderr)
        return 2
    asks, asked = os.pipe()
    answers, answered = os.pipe()
    child = subprocess.Popen(command, start_new_session=True, pass_fds=(answers, asked),
                             env={**os.environ, "AVO_GUARD": f"{answers},{asked}", "AVO_GUARD_PID": str(os.getpid())})
    os.close(answers)
    os.close(asked)

    def interrupted(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    used, why = 0, None
    try:
        while child.poll() is None:
            ready, _, _ = select.select([asks], [], [], 1)
            question = os.read(asks, 4096) if ready else b""
            used = meter.used()
            if used > budget:
                why = f"{used:.2f} GB written, the budget is {budget:g} GB"
                break
            if question:
                os.write(answered, b"stop\n" if used > budget - RESERVE else b"go\n")
            elif ready:
                time.sleep(0.5)  # nobody has the other end now
    except KeyboardInterrupt:
        why = "interrupted"
    except (Unknown, OSError, subprocess.SubprocessError) as error:
        why = f"cannot check the budget: {error}"
    if why:
        end(child)
    else:
        os.sync()
        try:
            used = meter.used()
            if used > budget:
                why = f"{used:.2f} GB written by the end, the budget is {budget:g} GB"
        except (Unknown, OSError, subprocess.SubprocessError) as error:
            why = f"cannot check the budget: {error}"
    print(f"hunt-guard: {used:.2f} of {budget:g} GB written by the whole Mac", flush=True)
    if why:
        print(f"hunt-guard: NOT WITHIN ITS LIMITS: {why}", file=sys.stderr)
        return OVER
    return child.returncode


if __name__ == "__main__":
    sys.exit(main())
