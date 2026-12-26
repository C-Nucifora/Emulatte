"""ram_probe.py on Linux: a folder is the volume, and a smaller one. $HURT names
what goes wrong."""
import errno
import os
from pathlib import Path
import signal
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ram_probe as probe

MAC, HURT = Path(os.environ["MAC"]), os.environ.get("HURT")
probe.PROGRAM, probe.VOLUMES = [os.path.abspath(__file__)], os.environ["VOLUMES"]
probe.SIZE, probe.CEILING = 20 * probe.MB, 50 * probe.MB
probe.REQUEST, probe.ROOM, probe.SILENCE = 3, 1, 4
if HURT == "long":
    probe.TOTAL = 1
used = lambda folder: sum(path.stat().st_size for path in Path(folder).iterdir())
pwrite, fsync, unlink = os.pwrite, os.fsync, os.unlink


def capped(file, data, offset):
    path = Path(os.readlink(f"/proc/self/fd/{file}"))
    if HURT == "hang" and offset > 8 * probe.MB:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        time.sleep(60)
    if HURT == "input-output" and offset > 8 * probe.MB:
        raise OSError(errno.EIO, "Input/output error")
    waits = HURT == "late-room" and path.name.startswith("late") and not list(path.parent.glob("filler*")) and not (MAC / "waited").exists()
    if waits:
        (MAC / "waited").touch()
        time.sleep(1.5)
    room = probe.SIZE - used(path.parent) + (path.stat().st_size - offset if offset < path.stat().st_size else 0)
    (MAC / "written").touch()
    if HURT not in ("endless", "sync") and room < len(data):
        raise OSError(errno.ENOSPC, "No space left on device")
    with open(MAC / "bytes", "a") as log:
        log.write(f"{len(data)}\n")
    return pwrite(file, data, offset)


def synced(file):
    if HURT == "sync" and used(Path(os.readlink(f"/proc/self/fd/{file}")).parent) > probe.SIZE:
        raise OSError(errno.ENOSPC, "No space left on device")
    fsync(file)


def removed(path, **more):
    if HURT == "stuck":
        raise OSError(errno.ENOSPC, "No space left on device")
    if HURT == "silent":
        time.sleep(60)
    if HURT in ("keeper", "watch"):
        os.kill({"keeper": here.keeper, "watch": here.watch}[HURT].child.pid, signal.SIGKILL)
    if HURT == "die":
        os.kill(os.getpid(), signal.SIGKILL)
    if HURT == "interrupt":
        os.kill(os.getpid(), signal.SIGTERM)
    unlink(path, **more)


class Probe(probe.Probe):
    def __init__(self):
        global here
        super().__init__()
        here = self

    def free(self):
        return max(0, probe.SIZE - used(self.point))


os.pwrite, os.fsync, os.unlink, probe.Probe = capped, synced, removed, Probe
sys.exit(probe.main(sys.argv[1:]))
