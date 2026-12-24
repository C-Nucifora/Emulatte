#!/usr/bin/env python3
"""Finding 5: an older signed set starts after a newer one ran.

    python3 -B 05-rollback.py WORK

Two sets signed with the same key, with rollback index 7 and 6. The instance
runs the newer one and records it in avb.rollback. Then the attacker puts the
older set back. Each case shows one way to make the engine accept it. The
record sits in the folder the attacker writes to.
"""

import os
import shutil

import avbrig
from common import Scene

scene = Scene("rollback")
older = avbrig.Baseline(scene.work, name="older", index=6, fill=2)
newer = scene.folder("newer")
old = older.copy(scene.root / "older")


def instance(label, before=None):
    """A new instance that ran the newer set once."""
    folder = scene.root / f"instance-{label.replace(' ', '-')}"
    folder.mkdir(parents=True)
    if before:
        before(folder)
    ran, _ = scene.engine.once(newer, folder, mode="accept")
    return folder, ran.split(" rollback=")[1] if " rollback=" in ran else ran


def tried(label, folder, note=""):
    answer, _ = scene.engine.once(old, folder)
    scene.report(f"{label}{note}", answer, bad=answer.startswith("ok "))


folder, ran = instance("untouched")
print(f"the newer set ran: {ran}\nrecord:\n{(folder / 'avb.rollback').read_text()}")
tried("the older set, record untouched", folder)

folder, _ = instance("deleted")
(folder / "avb.rollback").unlink()
tried("the record deleted", folder)

folder, _ = instance("second line")
with open(folder / "avb.rollback", "a") as record:
    record.write("".join(f"{line.split()[0]} 0\n" for line in (folder / "avb.rollback").read_text().splitlines()))
tried("each location named again with index 0", folder)

folder, ran = instance("never saved", lambda folder: os.mkdir(folder / ".avb.rollback"))
tried("a folder named .avb.rollback put there before the first start", folder, f" (the newer set then ran with: {ran})")
scene.done()
