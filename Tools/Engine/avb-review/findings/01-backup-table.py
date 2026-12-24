#!/usr/bin/env python3
"""Finding 1: the engine checks one partition table and Android uses the other.

    python3 -B 01-backup-table.py WORK

super.img has two copies of slot 0's table. The engine reads the first.
Android reads the first too, but turns to the second when it refuses the
first, and it refuses more than the engine does. Here the first copy still
points system_b at the signed bytes and carries something only Android
minds. The second copy points system_b at the attacker's bytes. Every
checksum is right. They have no key.
"""

from common import Scene

scene = Scene("backup-table")
layout, evil = scene.layout()
entries = layout.entries
second = layout.table(entries=[entries[0], evil, entries[2]])
cases = {
    "minor version 9": dict(minor=9),
    "header of 128 bytes with minor version 2": dict(header_size=128),
    "no partition group": dict(change=lambda parts: parts["counts"].__setitem__(2, 0)),
    "no block device": dict(change=lambda parts: parts["counts"].__setitem__(3, 0)),
    "unknown attribute bit": dict(entries=[(entries[0][0], entries[0][1] | 0x80000000, entries[0][2])] + entries[1:]),
}
for label, how in cases.items():
    image = layout.build(primary=layout.table(**how), backup=second)
    scene.report(label, scene.engine.ask(scene.folder(label, super=image)), scene.android(image))
scene.done()
