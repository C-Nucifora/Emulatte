#!/usr/bin/env python3
"""What a full APFS volume does, on a hosted Mac that is thrown away afterwards.

Never run this on a Mac that somebody uses. It has no limits of its own.

For a small and a larger disk image: fills it, checks that a waiting write is
refused, deletes the filler and times how soon the write goes through. Then again,
but the waiting process is killed first. Last, how much room F_PREALLOCATE leaves
to want, and what each step costs the disk below the image. Prints one JSON line
for each finding. Only a part that broke makes the job red, and no finding does.
"""
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import time

MB, PIECE, BLOCK = 10 ** 6, 4 << 20, 4096
NO_ROOM = (errno.ENOSPC, errno.EDQUOT)


def say(what, **more):
    print(json.dumps({"what": what, **more}), flush=True)


def put(file, size, offset):
    """None, or the call that had no room and its error, as in write:ENOSPC."""
    data, done, where = os.urandom(BLOCK) * (size // BLOCK), 0, "write"
    try:
        while done < size:
            done += os.pwrite(file, data[done:], offset + done)
        where = "fsync"
        os.fsync(file)
    except OSError as error:
        if error.errno not in NO_ROOM:
            raise
        return f"{where}:{errno.errorcode[error.errno]}"


def waiter(path):
    """Tries one new block every 10 ms and says each result. The engine does
    the same less often. The file is there already: a full volume makes no new one."""
    file = os.open(path, os.O_RDWR)
    while True:
        where = put(file, BLOCK, BLOCK)
        print(where or "written", time.time(), flush=True)
        if not where:
            return
        time.sleep(0.01)


def fill(path):
    file, size, offset = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600), PIECE, 0
    try:
        while True:
            where = put(file, size, offset)
            if not where:
                offset += size
            elif size > BLOCK:
                size = max(BLOCK, size // 16)
            else:
                return offset, where
    finally:
        os.close(file)


def new_file(path):
    """Makes, closes and removes an empty file. Which of the calls failed, and how."""
    failed = []

    def attempt(call, *more):
        try:
            return getattr(os, call)(*more)
        except OSError as error:
            failed.append(f"{call}:{errno.errorcode[error.errno]}")

    file = attempt("open", path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
    if file is not None:
        attempt("close", file)
        attempt("unlink", path)
    return failed or "made and removed"


def old_block(path):
    """Whether a block that is there already can be written again."""
    file = os.open(path, os.O_RDWR)
    try:
        return put(file, BLOCK, 0) or "written"
    finally:
        os.close(file)


def allocate(path, size):
    """The error of F_PREALLOCATE with F_ALLOCATEALL, or None."""
    class Store(ctypes.Structure):
        _fields_ = [("flags", ctypes.c_uint32), ("mode", ctypes.c_int32), ("offset", ctypes.c_int64),
                    ("length", ctypes.c_int64), ("allocated", ctypes.c_int64)]
    with open(path, "wb") as file:
        try:
            fcntl.fcntl(file, 42, bytes(Store(4, 3, 0, size, 0)))
            return None
        except OSError as error:
            return error.errno


class Image:
    def __init__(self, folder, size):
        self.path, self.point = folder / f"{size // MB}.sparseimage", folder / f"at-{size // MB}"
        self.point.mkdir()
        subprocess.run(["hdiutil", "create", "-quiet", "-size", f"{size // 512}b", "-type", "SPARSE", "-fs", "APFS",
                        "-volname", "FULL", self.path], check=True)
        subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", self.point, self.path], check=True)

    def free(self):
        space = os.statvfs(self.point)
        return space.f_bavail * space.f_frsize

    def taken(self):
        """What the image takes on the disk below it."""
        os.sync()
        return self.path.stat().st_blocks * 512

    def detach(self):
        subprocess.run(["hdiutil", "detach", "-quiet", "-force", self.point])


def start(late):
    return subprocess.Popen([sys.executable, "-B", __file__, "waiter", late], stdout=subprocess.PIPE, bufsize=0)


def rounds(image, size):
    for killed in (False, False, True, True):
        late, filler = image.point / f"late-{time.time_ns()}", image.point / "filler"
        with open(late, "wb") as file:
            put(file.fileno(), BLOCK, 0)
        free, below, began = image.free(), image.taken(), time.time()
        asked, where = fill(filler)
        say("full", volume=size, free_before=free, asked=asked, refused_at=where, says_free=image.free(),
            seconds=round(time.time() - began, 2), image_grew=image.taken() - below)
        say("on the full volume", volume=size, new_file=new_file(image.point / f"new-{time.time_ns()}"), old_block=old_block(late))
        child = start(late)
        first = [child.stdout.readline().split()[0].decode() for _ in range(20)]
        say("a waiting block", volume=size, tries={word: first.count(word) for word in set(first)})
        if killed:
            child.send_signal(signal.SIGKILL)
            child.wait()
        began = time.time()
        try:
            os.unlink(filler)
        except OSError as why:
            say("THE FULL VOLUME KEEPS ITS FILE", volume=size, error=str(why))
            child.kill()
            return
        gone = time.time()
        if killed:
            child = start(late)
        # Both from the return of the delete: when a write gets new space, and
        # when the volume says so. Before the return is negative.
        tries, at, told, rest = 0, None, None, b""
        output = child.stdout.fileno()
        while time.time() - gone < 60 and (at is None or told is None):
            if told is None and image.free() > free * 0.9:
                told = time.time()
            if at is None and select.select([output], [], [], 0.002)[0]:
                more = os.read(output, 4096)
                if not more:
                    raise RuntimeError("the waiting process ended")
                *lines, rest = (rest + more).split(b"\n")
                for word, when in map(bytes.split, lines):
                    tries += word != b"written" or at is None
                    at = float(when) if word == b"written" else at
        child.kill()
        child.wait()
        say("room again" if at and told else "NOT ALL ROOM WITHIN A MINUTE", volume=size, killed=killed, delete_seconds=round(gone - began, 3),
            write_after=at and round(at - gone, 3), free_told_after=told and round(told - gone, 3), tries=tries,
            free_before=free, says_free=image.free())


def headroom(folder, size):
    """The least that has to stay free for F_PREALLOCATE, on a new volume."""
    image = Image(folder, size)
    try:
        for leave in (0, 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048):
            free, below = image.free(), image.taken()
            if leave * MB >= free:
                break
            error = allocate(image.point / "all", free - leave * MB)
            left, grew = image.free(), image.taken() - below
            say("F_PREALLOCATE", volume=size, free=free, leave_mb=leave, error=error and errno.errorcode[error], says_free=left, image_grew=grew)
            os.unlink(image.point / "all")
            if not error:
                break
    finally:
        image.detach()


def main():
    folder, broken = Path(tempfile.mkdtemp(prefix="full.")), 0
    for size in (250 * MB, 4000 * MB):
        # One part that breaks does not cost the others.
        for part in (filled, headroom):
            try:
                part(folder, size + (12 * MB if part is headroom else 0))
            except Exception as why:
                broken += 1
                say("THIS PART BROKE", part=part.__name__, volume=size, error=repr(why))
    say("done", broken=broken)
    return 1 if broken else 0


def filled(folder, size):
    image = Image(folder, size)
    try:
        rounds(image, size)
    finally:
        image.detach()


if __name__ == "__main__":
    waiter(sys.argv[2]) if sys.argv[1:2] == ["waiter"] else sys.exit(main())
