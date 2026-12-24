#!/usr/bin/env python3
"""Copy the Vulkan layer that avo-vmm carries inside itself into a file.

The engine embeds libVkLayer_avo_native_astc.dylib and writes it to the
temporary folder before it starts gfxstream. That copy is signed ad hoc, so a
Developer ID engine can't load it. package.sh takes the same bytes out of the
engine, signs them with the release identity and puts them in the bundle.

Usage: extract-layer.py ENGINE OUTPUT
"""

import struct
import sys
from pathlib import Path

MAGIC = struct.pack("<I", 0xFEEDFACF)  # 64-bit little-endian Mach-O
ARM64 = 0x0100000C
DYLIB = 6
SEGMENT_64 = 0x19
ID_DYLIB = 0xD
NAME = b"libVkLayer_avo_native_astc.dylib"
MANIFEST = Path(__file__).resolve().parent / "VkLayer_avo_native_astc.json"


def embedded_dylib(data, start):
    """Return the dylib that begins at start, or None if it is not one."""
    if start + 32 > len(data):
        return None
    cpu, _, filetype, count, commands_size = struct.unpack_from("<IIIII", data, start + 4)
    if cpu != ARM64 or filetype != DYLIB or commands_size > len(data) - start - 32:
        return None
    offset, end, name = start + 32, 0, None
    limit = offset + commands_size
    for _ in range(count):
        if offset + 8 > limit:
            return None
        command, size = struct.unpack_from("<II", data, offset)
        if size < 8 or offset + size > limit:
            return None
        if command == SEGMENT_64 and size >= 72:
            file_offset, file_size = struct.unpack_from("<QQ", data, offset + 40)
            end = max(end, file_offset + file_size)
        elif command == ID_DYLIB and size >= 24:
            at = struct.unpack_from("<I", data, offset + 8)[0]
            name = data[offset + at:offset + size].split(b"\0", 1)[0]
        offset += size
    if not name or not name.endswith(NAME) or not end or start + end > len(data):
        return None
    return data[start:start + end]


def manifest_matches(data):
    """Whether the engine still describes the layer as our manifest does."""
    text = MANIFEST.read_bytes()
    tail = text[text.index(b'"api_version"'):].rstrip()
    return tail in data


def find(data):
    found = []
    start = data.find(MAGIC, 1)
    while start != -1:
        dylib = embedded_dylib(data, start)
        if dylib:
            found.append(dylib)
        start = data.find(MAGIC, start + 1)
    return found


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__.strip().splitlines()[-1])
    data = Path(sys.argv[1]).read_bytes()
    found = find(data)
    if len(found) != 1:
        sys.exit("Expected one embedded layer in %s and found %d. Check the engine's astc.rs." % (sys.argv[1], len(found)))
    if not manifest_matches(data):
        sys.exit("The engine's layer manifest no longer matches %s. Update that file from astc.rs." % MANIFEST.name)
    Path(sys.argv[2]).write_bytes(found[0])


if __name__ == "__main__":
    main()
