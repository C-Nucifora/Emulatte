#!/usr/bin/env python3
"""Finding 3: an extent length that wraps a sum, and the engine panics.

    python3 -B 03-extent-wrap.py WORK

system_b gets a second extent of 2^55 - 1 sectors. In bytes that is 2^64 - 512.
`start as u64 + len` wraps to a small number, the 2 GiB check passes, the
buffer shrinks and the next slice is out of range. The engine's panic hook
then ends the process with status 101.
"""

from common import Scene

scene = Scene("extent-wrap")
layout, _ = scene.layout()
system_a, system_b, spare = layout.entries
wrap = ("system_b", 1, [system_b[2][0], ((1 << 55) - 1, 0, 0, 0)])
image = layout.build(primary=layout.table(entries=[system_a, spare, wrap]))
answer, _ = scene.engine.once(scene.folder("wrap", super=image))
scene.report("second extent of 2^55 - 1 sectors", answer)
scene.done()
