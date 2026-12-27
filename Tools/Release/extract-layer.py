#!/usr/bin/env python3
"""Extract avo-vmm's Vulkan layer or check a packaged renderer.

The engine embeds libVkLayer_avo_native_astc.dylib and writes it to the
temporary folder before it starts gfxstream. That copy is signed ad hoc, so a
Developer ID engine can't load it. package.sh takes the same bytes out of the
engine, signs them with the release identity and puts them in the bundle.

Usage: extract-layer.py ENGINE OUTPUT | extract-layer.py --verify CONTENTS
"""

import json
import struct
import sys
from pathlib import Path

MAGIC = struct.pack("<I", 0xFEEDFACF)  # 64-bit little-endian Mach-O
ARM64 = 0x0100000C
DYLIB = 6
SEGMENT_64 = 0x19
ID_DYLIB = 0xD
NAME = b"libVkLayer_avo_native_astc.dylib"
LAYER = b"VK_LAYER_AVO_native_astc"
MANIFEST = Path(__file__).resolve().parent / "VkLayer_avo_native_astc.json"
MOLTENVK = {
    "file_format_version": "1.0.0",
    "ICD": {"library_path": "./libMoltenVK.dylib", "api_version": "1.4.0", "is_portability_driver": True},
}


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
    if not name or name.rpartition(b"/")[2] != NAME or not end or start + end > len(data):
        return None
    return data[start:start + end]


def read_manifest(path):
    def unique(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise ValueError("duplicate key")
        return result

    try:
        return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
    except (OSError, ValueError, RecursionError) as error:
        raise ValueError("Cannot read %s: %s" % (path.name, error)) from error


def manifest_matches(data):
    """astc.rs formats two constants into three literals. Rust may store them separately."""
    text = json.dumps(read_manifest(MANIFEST)).encode()
    start, layer, rest = text.partition(LAYER)
    middle, library, end = rest.partition(NAME)
    return all(part and part in data for part in (start, layer, middle, library, end))


def verify_renderer(contents):
    view = contents / "Resources/Renderer"
    if not manifest_matches((contents / "Helpers/avo-vmm").read_bytes()):
        raise ValueError("The bundled engine does not match %s" % MANIFEST.name)
    for path, expected in (
        (view / "avo-layer" / MANIFEST.name, read_manifest(MANIFEST)),
        (view / "lib64/vulkan/MoltenVK_icd.json", MOLTENVK),
    ):
        # Compare JSON types too. Python treats true and 1 as equal.
        if (path.is_symlink() or not path.is_file()
                or json.dumps(read_manifest(path), sort_keys=True) != json.dumps(expected, sort_keys=True)):
            raise ValueError("%s does not match the packaged renderer" % path.name)

    for folder, name in (
        ("lib64", "libgfxstream_backend.dylib"),
        ("lib64/vulkan", "libvulkan.dylib"),
        ("lib64/vulkan", "libMoltenVK.dylib"),
        ("avo-layer", NAME.decode()),
    ):
        link = view / folder / name
        target = contents / "Frameworks" / name
        if (not link.is_symlink() or link.readlink().is_absolute() or target.is_symlink()
                or not link.is_file() or not link.stat().st_size or link.resolve(strict=True) != target):
            raise ValueError("Renderer/%s/%s must link to Frameworks/%s" % (folder, name, name))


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
    if sys.argv[1] == "--verify":
        verify_renderer(Path(sys.argv[2]).resolve())
        return
    data = Path(sys.argv[1]).read_bytes()
    found = find(data)
    if len(found) != 1:
        sys.exit("Expected one embedded layer in %s and found %d. Check the engine's astc.rs." % (sys.argv[1], len(found)))
    if not manifest_matches(data):
        sys.exit("The engine's layer manifest no longer matches %s. Update that file from astc.rs." % MANIFEST.name)
    Path(sys.argv[2]).write_bytes(found[0])


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError) as error:
        sys.exit(str(error))
