#!/usr/bin/env python3
"""Finding 4: a file's length or kind decides the engine's memory and its wait.

    python3 -B 04-memory-and-waits.py WORK

Each case is one engine process with 3 GiB of address space and 8 seconds.
A case is bad when the engine uses more than 1 GiB, takes more than 5
seconds, or dies. The large files are holes on disk. Nothing here holds
them in memory but the engine.
"""

import os
import time

from common import Scene

scene = Scene("memory")
layout, _ = scene.layout()
system_a, _, spare = layout.entries


def hole(size):
    def make(path):
        with open(path, "wb") as file:
            file.truncate(size)
    return make


def timed(label, folder):
    begun = time.time()
    answer, peak = scene.engine.once(folder, timeout=8)
    spent = time.time() - begun
    scene.report(f"{label}: {spent:.1f} s, peak {peak} MiB", answer, bad=answer.startswith(("hang", "died", "panic")) or peak > 1024 or spent > 5)


# One extent of 2 GiB in a super image of 3 MiB.
big = ("system_b", 1, [((1 << 31) // 512, 0, 0, 0)])
image = layout.build(primary=layout.table(entries=[system_a, spare, big]))
timed("system_b is one extent of 2 GiB that is not there", scene.folder("extent", super=image))
kinds = {
    "a hole of 2.5 GiB": hole(5 << 29),
    "a pipe": os.mkfifo,
    "a link to /dev/zero": lambda path: os.symlink("/dev/zero", path),
}
for name in ("vbmeta", "boot"):
    for label, make in kinds.items():
        folder = scene.folder(f"{name} {label}")
        path = folder / f"{name}.img"
        path.unlink()
        make(path)
        timed(f"{name}.img is {label}", folder)
        path.unlink()
scene.done()
