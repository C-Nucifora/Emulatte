"""Refuse an image that avo-vmm would refuse, by the rules of its avb.rs.

Errors use the engine's words, `<partition>: <word>: <reason>`. Three rules
are stricter. The caller says whether there is a system_other, each chain needs
a rollback location of its own, and every rollback index must be the one asked for.
"""

import hashlib
import re

VBMETA_MAX = 64 << 10
IMAGE_MAX = 1 << 31
TABLE_MAX = 1 << 20
BLOCK = 4096
RUN = ("boot", "init_boot", "vendor_boot")
# ASN.1 prefixes of a PKCS #1 v1.5 signature.
PREFIX = {"sha256": "3031300d060960864801650304020105000420",
          "sha512": "3051300d060960864801650304020305000440"}


class Refused(ValueError):
    def __init__(self, partition, word, reason):
        super().__init__(f"{partition}: {word}: {reason}")
        self.partition, self.word = partition, word


def part(data, at, size):
    if at < 0 or size < 0 or at + size > len(data):
        raise IndexError("range outside the data")
    return data[at:at + size]


def be(data, at, size=4):
    return int.from_bytes(part(data, at, size), "big")


def le(data, at, size=4):
    return int.from_bytes(part(data, at, size), "little")


def read_key(data):
    """Check the format that avbtool extract_public_key writes."""
    if len(data) < 8 or be(data, 0) not in (2048, 4096, 8192) or len(data) != 8 + be(data, 0) // 4:
        raise Refused("vbmeta", "no-key", "not a public key from avbtool extract_public_key")
    return data


def signed(key, algorithm, message, signature):
    size = be(key, 0) // 8
    info = bytes.fromhex(PREFIX[algorithm]) + hashlib.new(algorithm, message).digest()
    expected = b"\0\1" + b"\xff" * (size - len(info) - 3) + b"\0" + info
    modulus = int.from_bytes(key[8:8 + size], "big")
    return len(signature) == size and pow(int.from_bytes(signature, "big"), 65537, modulus) == \
        int.from_bytes(expected, "big")


def descriptors(data):
    """Return the property, hash, hash tree and chain descriptors."""
    found, at = [], 0
    while at < len(data):
        size = be(data, at + 8, 8) + 16
        one = part(data, at, size)
        if size % 8:
            raise IndexError("unaligned descriptor")
        at += size

        def fields(start, *lengths):
            values = []
            for length in lengths:
                values.append(part(one, start, be(one, length)))
                start += len(values[-1])
            return values

        kind = be(one, 0, 8)
        if kind == 0 and size >= 32:
            name, value = be(one, 16, 8), be(one, 24, 8)
            if 33 + name + value <= size:  # One with wrong lengths says nothing, as for libavb.
                found.append(dict(kind="property", name=one[32:32 + name].decode(errors="replace"),
                                  value=one[33 + name:33 + name + value].decode(errors="replace")))
        elif kind == 1:
            name, salt, root = fields(180, 104, 108, 112)
            if be(one, 16) != 1 or be(one, 44) != be(one, 48):
                raise IndexError("unknown kind of hash tree")
            found.append(dict(kind="tree", name=name.decode(), size=be(one, 20, 8), block=be(one, 44),
                              hash=one[72:104].split(b"\0")[0].decode(), salt=salt, digest=root))
        elif kind == 2:
            name, salt, digest = fields(132, 56, 60, 64)
            found.append(dict(kind="hash", name=name.decode(), size=be(one, 16, 8),
                              hash=one[24:56].split(b"\0")[0].decode(), salt=salt, digest=digest))
        elif kind == 4:
            name, key = fields(92, 20, 24)
            found.append(dict(kind="chain", name=name.decode(), location=be(one, 16), key=key))
    return found


def signed_android(found):
    """Return the Android version and patch dates that signatures cover, by build property name.

    The engine's update reads them here and refuses a release that lacks one or has a lower
    one. A value it would not take is None.
    """
    def value(name, form):
        first = next((one["value"] for one in found if one["kind"] == "property"
                      and one["name"] == f"com.android.build.{name}"), "")
        return first if re.fullmatch(form, first) else None

    return {"os_version": value("system.os_version", r"[0-9.]{1,32}"),
            **{part: value(f"{part}.security_patch", r"[0-9]{4}-[0-9]{2}-[0-9]{2}") for part in ("system", "vendor", "boot")}}


def vbmeta(partition, data, key):
    """Check the struct at the start of data and return it."""
    if len(data) < 256 or not data.startswith(b"AVB0"):
        raise Refused(partition, "missing", "it has no verified boot data")
    try:
        if be(data, 4) != 1 or be(data, 8) > 3:
            raise Refused(partition, "malformed", "it needs a newer version of verified boot")
        authentication, auxiliary = be(data, 12, 8), be(data, 20, 8)
        total = 256 + authentication + auxiliary
        if total > min(VBMETA_MAX, len(data)) or authentication % 64 or auxiliary % 64:
            raise Refused(partition, "malformed", f"its verified boot data takes {total} bytes")
        data = data[:total]
        signatures, rest = data[256:256 + authentication], data[256 + authentication:]
        algorithm = be(data, 28)
        if algorithm == 0:
            raise Refused(partition, "unsigned", "nobody signed it")
        if algorithm > 6:
            raise Refused(partition, "malformed", "unknown signature algorithm")
        name, bits = "sha256" if algorithm <= 3 else "sha512", 2048 << (algorithm - 1) % 3
        public = part(rest, be(data, 64, 8), be(data, 72, 8))
        part(rest, be(data, 80, 8), be(data, 88, 8))
        if data[175]:  # The release string needs an end, as libavb wants it.
            raise IndexError("its header has no end")
        if public != key:
            raise Refused(partition, "key", "another key signed it")
        if be(read_key(public), 0) != bits:
            raise Refused(partition, "malformed", "its key has another size than its algorithm")
        message = data[:256] + rest
        stored = part(signatures, be(data, 32, 8), be(data, 40, 8))
        signature = part(signatures, be(data, 48, 8), be(data, 56, 8))
        if stored != hashlib.new(name, message).digest() or not signed(key, name, message, signature):
            raise Refused(partition, "signature", "its contents changed after it was signed")
        if be(data, 120):
            raise Refused(partition, "flags", "it turns verification off")
        return dict(bytes=data, index=be(data, 112, 8), location=be(data, 124),
                    descriptors=descriptors(part(rest, be(data, 96, 8), be(data, 104, 8))))
    except (IndexError, UnicodeDecodeError) as error:
        raise Refused(partition, "malformed", str(error)) from error


def behind_footer(data):
    """Return the vbmeta that the footer at the end of a partition points to."""
    footer = data[-64:]
    if len(footer) != 64 or not footer.startswith(b"AVBf") or be(footer, 4) != 1:
        return b""
    at, size = be(footer, 20, 8), be(footer, 28, 8)
    return data[at:at + size] if size <= VBMETA_MAX else b""


def read(folder, partition):
    path = folder / f"{partition}.img"
    if not path.is_file():
        raise Refused(partition, "missing", "there is no such image")
    if path.stat().st_size > IMAGE_MAX:
        raise Refused(partition, "malformed", "it is too large")
    return path.read_bytes()


def logical_partition(file, name):
    """Read a partition's data through slot 0's table in a raw super image.

    Android turns to the second copy of the geometry or the table when it refuses
    the first, for more reasons than a wrong checksum. So both must be the same.
    """
    def at(offset, size):
        file.seek(offset)
        return file.read(size)

    def intact(data, where):
        return hashlib.sha256(data[:where] + bytes(32) + data[where + 32:]).digest() == data[where:where + 32]

    try:
        geometry = at(4096, 52)
        limit, slots = le(geometry, 40), le(geometry, 44)
        if le(geometry, 0) != 0x616C4467 or le(geometry, 4) != 52 or not intact(geometry, 8) or \
                not 256 <= limit <= TABLE_MAX or not slots or at(2 * 4096, 52) != geometry:
            raise IndexError("bad geometry, or two that differ")
        table = at(3 * 4096, limit)
        size = le(table, 8)
        header = part(table, 0, size)
        body = part(table, size, le(header, 44))
        if le(header, 0) != 0x414C5030 or header[4:6] != b"\x0a\0" or not 128 <= size <= 256 or \
                not intact(header, 12) or hashlib.sha256(body).digest() != header[48:80]:
            raise IndexError("bad table")
        # The second copies come after every slot's first.
        if at(3 * 4096 + limit * slots, size + len(body)) != header + body:
            raise IndexError("its two copies differ")

        def rows(index):
            offset, count, width = (le(header, 80 + index * 12 + n) for n in (0, 4, 8))
            return [part(body, offset + n * width, width) for n in range(count)]

        partitions, extents = rows(0), rows(1)
        named = [row for row in partitions if row[:36].split(b"\0")[0] == name.encode()]
        # Android passes over an empty or disabled entry and maps the next of that name.
        if len(named) > 1:
            raise IndexError(f"it names {name} {len(named)} times")
        end, data = file.seek(0, 2), b""
        for row in named:
            for extent in extents[le(row, 40):le(row, 40) + le(row, 44)]:
                start, length = le(extent, 12, 8) * 512, le(extent, 0, 8) * 512
                if le(extent, 8) or le(extent, 20):
                    raise IndexError("extent is not linear")
                if start + length > end:
                    raise IndexError("extent is outside the image")
                if len(data) + length > IMAGE_MAX:
                    raise Refused("system_other", "malformed", "it is too large")
                data += at(start, length)
        return data
    except IndexError as error:
        raise Refused("super", "malformed", f"its table of partitions is damaged: {error}") from error


def tree_root(data, salt):
    """Return the root of dm-verity's SHA-256 hash tree."""
    while True:
        data = b"".join(hashlib.sha256(salt + data[n:n + BLOCK].ljust(BLOCK, b"\0")).digest()
                        for n in range(0, len(data), BLOCK))
        if len(data) <= 32:
            return data


def system_other(data, key):
    """Check slot B's system against the tree in its own footer. Return its struct."""
    struct = vbmeta("system_other", behind_footer(data), key)
    trees = [one for one in struct["descriptors"] if one["kind"] == "tree" and one["name"] == "system_other"
             and one["hash"] == "sha256" and one["block"] == BLOCK]
    if len(trees) != 1:
        raise Refused("system_other", "unsigned", "no SHA-256 hash tree covers it")
    tree = trees[0]
    if tree["size"] > len(data) or tree_root(data[:tree["size"]], tree["salt"]) != tree["digest"]:
        raise Refused("system_other", "hash", "it is not what was signed")
    return struct


def verify(key, folder, raw_super, index, other=True):
    """Check a folder of images. Return the size and digest that Android gets to compare."""
    key = read_key(key)
    top = vbmeta("vbmeta", read(folder, "vbmeta"), key)
    structs = {"vbmeta": top}
    whole, named, locations = top["bytes"], [], {top["location"]}
    for one in top["descriptors"]:
        if one["kind"] != "chain":
            named.append(one)
            continue
        name = one["name"]
        if one["location"] in locations or not name.replace("_", "").isalnum():
            raise Refused("vbmeta", "malformed", f"{name} needs a rollback location of its own")
        locations.add(one["location"])
        data = read(folder, name)
        child = vbmeta(name, data if name.startswith("vbmeta") else behind_footer(data), one["key"])
        if any(inner["kind"] == "chain" for inner in child["descriptors"]):
            raise Refused(name, "malformed", "it chains further")
        structs[name] = child
        whole += child["bytes"]
        named += child["descriptors"]
    for name in RUN:
        data, covered = read(folder, name), False
        for one in named:
            if one["kind"] != "hash" or one["name"] != name:
                continue
            if one["hash"] not in PREFIX:
                raise Refused(name, "malformed", "its hash is of an unknown kind")
            if one["size"] > len(data) or \
                    hashlib.new(one["hash"], one["salt"] + data[:one["size"]]).digest() != one["digest"]:
                raise Refused(name, "hash", "it is not what was signed")
            covered = True
        if not covered:
            raise Refused(name, "unsigned", "no signature covers it")

    with raw_super.open("rb") as file:
        data = logical_partition(file, "system_b")
    if bool(data) != other:
        raise Refused("system_other", *(("missing", "this release needs one") if other else ("unsigned", "this release has none")))
    if other:
        structs["system_other"] = system_other(data, key)
    for name, struct in structs.items():
        if struct["index"] != index:
            raise Refused(name, "rollback", f"its index is {struct['index']} and not {index}")
    return len(whole), hashlib.sha256(whole).hexdigest()
