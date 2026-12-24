"""What Android maps for a logical partition, by liblp's rules.

A model of `ReadMetadata` in system/fs/fs_mgr/liblp/reader.cpp and of
`CreateLogicalPartitions` in fs_mgr_dm_linear.cpp at android-17.0.0_r2. Each
check has the source's message beside it. The engine reads the same table in
its own way, and the rig compares the two.
"""

import hashlib
import struct

SECTOR = 512
RESERVED = 4096
GEOMETRY_SIZE = 4096
MINOR_MAX = 2
ATTR_READONLY, ATTR_SLOT_SUFFIXED, ATTR_UPDATED, ATTR_DISABLED = 1, 2, 4, 8


class Rejected(Exception):
    pass


def geometry_at(image, at):
    data = image[at:at + GEOMETRY_SIZE]
    if len(data) < 52:
        raise Rejected("short read")
    magic, size, checksum, max_size, slots, block = struct.unpack_from("<II32sIII", data)
    if magic != 0x616C4467:
        raise Rejected("invalid geometry magic signature")
    if size > 52:
        raise Rejected("unrecognized fields")
    blank = bytearray(data[:size])
    blank[8:40] = bytes(32)
    if hashlib.sha256(blank).digest() != checksum:
        raise Rejected("invalid geometry checksum")
    if size != 52:
        raise Rejected("invalid struct size")
    if slots == 0:
        raise Rejected("invalid slot count")
    if max_size % SECTOR:
        raise Rejected("metadata max size is not sector-aligned")
    return dict(max_size=max_size, slots=slots, block=block)


def geometry(image):
    try:
        return geometry_at(image, RESERVED)
    except Rejected:
        return geometry_at(image, RESERVED + GEOMETRY_SIZE)


def metadata_at(image, geo, at):
    header = image[at:at + 128]
    if len(header) < 128:
        raise Rejected("read failed")
    magic, major, minor, header_size = struct.unpack_from("<IHHI", header)
    if magic != 0x414C5030:
        raise Rejected("invalid magic value")
    if major != 10 or minor > MINOR_MAX:
        raise Rejected("incompatible version")
    if header_size != (256 if minor >= 2 else 128):
        raise Rejected("invalid header struct size")
    header = image[at:at + header_size]
    if len(header) < header_size:
        raise Rejected("read failed")
    blank = bytearray(header)
    blank[12:44] = bytes(32)
    if hashlib.sha256(blank).digest() != header[12:44]:
        raise Rejected("invalid checksum")
    tables_size, tables_checksum = struct.unpack_from("<I32s", header, 44)
    described = [struct.unpack_from("<III", header, 80 + 12 * n) for n in range(4)]
    for offset, count, size in described:
        if offset > tables_size or tables_size - offset < count * size:
            raise Rejected("invalid table bounds")
    if described[0][2] != 52:
        raise Rejected("invalid partition table entry size")
    if described[1][2] != 24:
        raise Rejected("invalid extent table entry size")
    if described[2][2] != 48:
        raise Rejected("invalid group table entry size")
    if tables_size > geo["max_size"]:
        raise Rejected("invalid header table size")
    tables = image[at + header_size:at + header_size + tables_size]
    if len(tables) < tables_size:
        raise Rejected("read failed")
    if hashlib.sha256(tables).digest() != tables_checksum:
        raise Rejected("invalid table checksum")
    valid = ATTR_READONLY | ATTR_SLOT_SUFFIXED | (ATTR_UPDATED | ATTR_DISABLED if minor >= 1 else 0)
    partitions, extents = [], []
    offset, count, size = described[0]
    for n in range(count):
        name, attributes, first, number, group = struct.unpack_from("<36sIIII", tables, offset + n * size)
        if attributes & ~valid:
            raise Rejected("invalid attribute set")
        if first + number > 0xFFFF_FFFF:
            raise Rejected("first_extent_index + num_extents overflowed")
        if first + number > described[1][1]:
            raise Rejected("invalid extent list")
        if group >= described[2][1]:
            raise Rejected("invalid group index")
        name = name.decode("latin-1") if name[35] else name.split(b"\0")[0].decode("latin-1")
        partitions.append(dict(name=name, attributes=attributes, first=first, number=number))
    offset, count, size = described[1]
    for n in range(count):
        sectors, kind, data, source = struct.unpack_from("<QIQI", tables, offset + n * size)
        if kind == 0 and source >= described[3][1]:
            raise Rejected("extent has invalid block device")
        extents.append((sectors, kind, data, source))
    offset, count, size = described[3]
    if count == 0:
        raise Rejected("does not specify a super device")
    # The source copies sizeof(LpMetadataBlockDevice) bytes whatever the entry size says.
    first_logical = struct.unpack_from("<Q", tables.ljust(offset + 8, b"\0"), offset)[0]
    region = RESERVED + 2 * (GEOMETRY_SIZE + geo["max_size"] * geo["slots"])
    if region > first_logical * SECTOR:
        raise Rejected("metadata overlaps with logical partition contents")
    return dict(partitions=partitions, extents=extents)


def metadata(image, slot=0):
    """(table, which copy) as `ReadMetadata` returns it, or raises Rejected."""
    geo = geometry(image)
    if slot >= geo["slots"]:
        raise Rejected("invalid metadata slot number")
    primary = RESERVED + 2 * GEOMETRY_SIZE + geo["max_size"] * slot
    backup = RESERVED + 2 * GEOMETRY_SIZE + geo["max_size"] * geo["slots"] + geo["max_size"] * slot
    try:
        return metadata_at(image, geo, primary), "primary"
    except Rejected:
        return metadata_at(image, geo, backup), "backup"


class TooLarge(Exception):
    """More bytes than this model builds in memory."""


MODEL_MAX = 64 << 20


def mapped(image, name, slot=0):
    """The bytes of the device Android makes for `name`.

    None if it makes no such device. Raises Rejected if Android cannot map
    the partitions at all, which ends its start. Only `name` is built. The
    other partitions are checked for bounds alone.
    """
    table, _ = metadata(image, slot)
    made, wanted = set(), None
    for partition in table["partitions"]:
        if not partition["number"]:
            continue  # "Skipping zero-length logical partition"
        if partition["attributes"] & ATTR_DISABLED:
            continue  # "Skipping disabled partition"
        if partition["name"] in made:
            raise Rejected("a device of that name exists")
        made.add(partition["name"])
        pieces, total = [], 0
        for sectors, kind, at, source in table["extents"][partition["first"]:partition["first"] + partition["number"]]:
            if kind not in (0, 1) or (kind == 0 and source != 0):
                raise Rejected("an extent of another kind or device")
            if not sectors:
                raise Rejected("zero-length target")  # the kernel's dm_table_add_target
            if kind == 0 and (at + sectors) * SECTOR > len(image):
                raise Rejected("an extent past the end of super")
            pieces.append((sectors * SECTOR, kind, at * SECTOR))
            total += sectors * SECTOR
        if partition["name"] != name:
            continue
        if total > MODEL_MAX:
            raise TooLarge(f"{total} bytes")
        wanted = b"".join(bytes(size) if kind else image[at:at + size] for size, kind, at in pieces)
    return wanted
