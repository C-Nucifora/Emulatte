#!/usr/bin/env python3
"""Finding 2: two entries named system_b, and Android maps the second.

    python3 -B 02-two-entries.py WORK

The engine takes the first entry of that name. Android passes over an entry
with no extents and one marked disabled, then maps the next. The first entry
here is empty, or disabled and pointing at the signed bytes. The second
points at the attacker's bytes. Both copies of the table say the same.
"""

from common import Scene

scene = Scene("two-entries")
layout, evil = scene.layout()
system_a, system_b, spare = layout.entries
cases = {
    "first entry has no extents": ("system_b", 1, []),
    "first entry is disabled": ("system_b", 1 | 8, system_b[2]),
    "plain duplicate, which Android refuses itself": system_b,
}
for label, first in cases.items():
    image = layout.build(primary=layout.table(entries=[system_a, spare, first, evil]))
    scene.report(label, scene.engine.ask(scene.folder(label, super=image)), scene.android(image))
scene.done()
