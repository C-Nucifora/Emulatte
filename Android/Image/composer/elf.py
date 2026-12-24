#!/usr/bin/env -S python3 -B
"""Compare a built service with the stock one, and check that its imports exist on the device.

    elf.py compare STOCK BUILT
    elf.py imports READELF BINARY LIBRARY_DIRECTORY...

compare exits 1 when anything but the build ID and the compressed debug symbols differs.
READELF is llvm-readelf from the pinned toolchain.
"""

import re
import struct
import subprocess
import sys
from pathlib import Path

# Sections whose content may differ from stock. The build ID hashes the unstripped file, debug
# information included. .gnu_debugdata holds compressed symbol names for backtraces.
TOLERATED = {".note.gnu.build-id", ".gnu_debugdata"}
ALLOC = 2
NOBITS = 8


def layout(path):
    """The file header, the program headers and each section as (type, flags, address, offset, size, bytes)."""
    data = Path(path).read_bytes()
    if data[:6] != b"\x7fELF\x02\x01":
        raise ValueError(f"expected a little-endian ELF64 file: {path}")
    phoff, shoff = struct.unpack_from("<QQ", data, 0x20)
    phentsize, phnum, shentsize, shnum, shstrndx = struct.unpack_from("<HHHHH", data, 0x36)
    headers = [struct.unpack_from("<IIQQQQ", data, shoff + i * shentsize) for i in range(shnum)]
    names = headers[shstrndx]
    strings = data[names[4]:names[4] + names[5]]
    sections = {}
    for name, kind, flags, address, offset, size in headers:
        label = strings[name:strings.index(b"\0", name)].decode()
        sections[label] = (kind, flags, address, offset, size, b"" if kind == NOBITS else data[offset:offset + size])
    # The section header table sits behind the unmapped sections. Its offset is left out.
    return data[:0x28] + data[0x30:0x40], data[phoff:phoff + phentsize * phnum], sections


def comparable(name, section):
    """What must equal stock: all of a mapped section, the content of an unmapped one."""
    if section is None:
        return None
    kind, flags, address, offset, size, content = section
    if flags & ALLOC:
        return (kind, flags, address, offset, size, None if name in TOLERATED else content)
    return (kind, flags) if name in TOLERATED else (kind, flags, size, content)


def differences(stock, built):
    """What differs beyond the tolerated content: section names, "header" and "segments"."""
    (old_header, old_segments, old), (new_header, new_segments, new) = layout(stock), layout(built)
    names = [name for name in sorted(old.keys() | new.keys())
             if comparable(name, old.get(name)) != comparable(name, new.get(name))]
    return (names + (["header"] if old_header != new_header else [])
            + (["segments"] if old_segments != new_segments else []))


def tolerated_differences(stock, built):
    """The tolerated sections whose content differs."""
    old, new = layout(stock)[2], layout(built)[2]
    return sorted(name for name in TOLERATED if name in old and name in new and old[name][5] != new[name][5])


def readelf(tool, *args):
    return subprocess.run([str(tool), *map(str, args)], check=True, capture_output=True, text=True).stdout


def needed(tool, path):
    return re.findall(r"\(NEEDED\)\s+Shared library: \[(.+?)\]", readelf(tool, "-d", path))


def symbols(text):
    """Split llvm-readelf --dyn-syms output into imports and definitions.

    Imports are (name, version, binding). Definitions map a name to its versions.
    """
    imports, definitions = [], {}
    for line in text.splitlines():
        fields = line.split()
        if len(fields) < 8 or not fields[0].rstrip(":").isdigit():
            continue
        name, _, version = fields[7].partition("@")
        if fields[6] == "UND":
            imports.append((name, version.lstrip("@"), fields[4]))
        else:
            definitions.setdefault(name, set()).add(version.lstrip("@"))
    return imports, definitions


def unresolved(imports, libraries):
    """Imports that no library defines. `libraries` is a list of (definitions, has versions).

    A versioned import needs that version, unless the library defines no versions at all.
    bionic accepts that, and the stock service already relies on it for libsync.so.
    """
    missing = []
    for name, version, binding in imports:
        found = any(name in definitions and (not version or version in definitions[name] or not versioned)
                    for definitions, versioned in libraries)
        if not found and binding != "WEAK":
            missing.append(f"{name}@{version}" if version else name)
    return missing


def check_imports(tool, binary, directories):
    """Resolve every import against the DT_NEEDED libraries found in the given directories."""
    libraries = []
    for library in needed(tool, binary):
        path = next((Path(d, library) for d in directories if Path(d, library).is_file()), None)
        if not path:
            raise ValueError(f"{binary} needs {library}, which is in none of the library directories")
        versioned = "Version definition section" in readelf(tool, "-V", path)
        libraries.append((symbols(readelf(tool, "--dyn-syms", "-W", path))[1], versioned))
    imports = [i for i in symbols(readelf(tool, "--dyn-syms", "-W", binary))[0] if i[0]]
    missing = unresolved(imports, libraries)
    if missing:
        raise ValueError(f"{binary} imports symbols the image does not provide: {', '.join(missing)}")
    return len(imports), len(libraries)


def main(argv):
    if len(argv) == 3 and argv[0] == "compare":
        different, tolerated = differences(*argv[1:]), tolerated_differences(*argv[1:])
        print("differs from stock: " + (", ".join(different) or "nothing"))
        print("tolerated differences: " + (", ".join(tolerated) or "none"))
        return 1 if different else 0
    if len(argv) >= 4 and argv[0] == "imports":
        imports, libraries = check_imports(argv[1], argv[2], argv[3:])
        print(f"{imports} imports resolve in {libraries} libraries")
        return 0
    sys.exit(__doc__.strip())


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"elf: {error}")
