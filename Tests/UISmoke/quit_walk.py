"""Quit while the offline manager is waiting for its first instance check."""

from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import subprocess


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


@contextmanager
def hold(trace, instance):
    gate = Path(f"{trace}.hold-quit")
    receipts = Path(f"{trace}.quit")

    def helpers(manager):
        checks = {}
        if receipts.exists():
            for line in receipts.read_text().splitlines(keepends=True):
                if not line.endswith("\n"):
                    continue
                event = json.loads(line)
                if event["manager"] != manager or not instance.samefile(event["instance"]):
                    raise RuntimeError(f"Unexpected state helper: {event}")
                checks.setdefault(event["pid"], []).append(event["event"])
        return checks

    def check_quit(manager, wait, quit_manager):
        def waiting():
            return any(events == ["waiting"] and alive(pid) for pid, events in helpers(manager).items())

        wait("Manager is checking the stopped instance", waiting)
        quit_manager()
        checks = helpers(manager)
        if not checks or any(events != ["waiting", "cancelled"] or alive(pid) for pid, events in checks.items()):
            raise RuntimeError(f"Quit did not cancel and reap every state helper: {checks}")
        # A second helper may still be starting Python, before it writes its PID.
        # A set-aside copy starts with the same UUID and has its own helpers.
        command = f"avo-vmm state --instance .*/{instance.name}/?[[:space:]]*$"
        remaining = subprocess.run(["pgrep", "-f", command], text=True, capture_output=True, timeout=5)
        if remaining.returncode != 1:
            raise RuntimeError(f"Unexpected state helpers after Quit: {remaining.stdout} {remaining.stderr}")

    with gate.open("x") as held:
        try:
            fcntl.flock(held, fcntl.LOCK_EX)
            held.write(str(instance))
            held.flush()
            yield check_quit
        finally:
            gate.unlink(missing_ok=True)
