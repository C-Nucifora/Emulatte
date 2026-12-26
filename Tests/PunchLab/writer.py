"""Writes to one open file for punch_lab.py, in a process that it can end.

  writer.py fill FD    one piece for each line on standard input
  writer.py wait FD    one block, tried until there is room, as the engine does

It never writes without being asked. `fill` answers each line with the bytes it
wrote or the error it got, once they are on the drive. If punch_lab.py goes, standard
input ends, and so does this.
"""
import errno
import os
import select
import sys

PIECE = 4 << 20
BLOCK = 4096
NO_ROOM = (errno.ENOSPC, errno.EDQUOT)


def put(file, data, at):
    """All of it or an error. The end of a full disk can take a part."""
    done = 0
    while done < len(data):
        done += os.pwrite(file, data[done:], at + done)


def fill(file):
    at, size = 0, PIECE
    for _ in sys.stdin:
        # Not all zeros, and not twice the same: nothing may save it for free.
        data = os.urandom(BLOCK) * (size // BLOCK)
        try:
            put(file, data, at)
            os.fsync(file)
            at += size
            print("wrote", size, flush=True)
        except OSError as error:
            if error.errno not in NO_ROOM:
                print("failed", error.errno, flush=True)
            elif size > BLOCK:
                size = max(BLOCK, size // 16)  # what is left takes smaller ones
                print("wrote", 0, flush=True)
            else:
                print("full", at, flush=True)


def wait(file):
    data, refused = os.urandom(BLOCK), 0
    while not select.select([sys.stdin], [], [], 0.1)[0]:
        try:
            put(file, data, 0)
            os.fsync(file)
        except OSError as error:
            if error.errno not in NO_ROOM:
                print("failed", error.errno, flush=True)
                return
            refused += 1
            print("refused", refused, flush=True)
            continue
        print("wrote", refused, flush=True)
        return


if __name__ == "__main__":
    {"fill": fill, "wait": wait}[sys.argv[1]](int(sys.argv[2]))
