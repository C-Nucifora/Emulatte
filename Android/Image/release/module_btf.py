"""Compare split BTF from the ARM64 modules in Android kernel build 16041044."""

from collections import Counter, defaultdict
import struct


def split_module(data):
    """Separate the final .BTF section without rewriting either ELF file."""
    if len(data) < 64 or data[:7] != b"\x7fELF\x02\x01\x01" or data[16:20] != b"\x01\0\xb7\0":
        raise ValueError("expected a little-endian ARM64 ELF module")
    table, = struct.unpack_from("<Q", data, 40)
    width, count, names = struct.unpack_from("<HHH", data, 58)
    if width != 64 or not 0 < names < count - 1 or table + width * count != len(data):
        raise ValueError("unexpected module section table")
    last = len(data) - width
    name, kind, flags, address, start, size, link, info, align, stride = struct.unpack_from(
        "<IIQQQQIIQQ", data, last)
    pool, length = struct.unpack_from("<QQ", data, table + names * width + 24)
    end = start + size
    if (name + 5 > length or pool + length > start or data[pool + name:pool + name + 5] != b".BTF\0"
            or (kind, flags, address, link, info, align, stride) != (1, 0, 0, 0, 0, 1, 0)
            or start < 64 or table != (end + 7) // 8 * 8 or any(data[end:table])):
        raise ValueError("expected the final .BTF section followed by zero padding")
    # Only e_shoff and this section's sh_size can move with the payload.
    outside = data[:40], data[48:start], data[table:last + 32], data[last + 40:]
    return outside, data[start:end]


def sections(data):
    magic, version, flags, header, offset, size, strings, length = struct.unpack_from("<HBB5I", data)
    if ((magic, version, flags, header, offset) != (0xEB9F, 1, 0, 24, 0)
            or strings != size or header + size + length != len(data) or (length and data[-1])):
        raise ValueError("unexpected BTF header")
    return data[header:header + size], data[header + size:]


def records(data):
    """Read the kind-specific words described in include/uapi/linux/btf.h."""
    offset = 0
    while offset < len(data):
        name, info, value = struct.unpack_from("<3I", data, offset)
        kind = (info >> 24) & 31
        count = info & 0xffff
        if not 1 <= kind <= 19:
            raise ValueError(f"unknown BTF kind {kind}")
        words = {1: 1, 3: 3, 4: 3 * count, 5: 3 * count, 6: 2 * count, 13: 2 * count,
                 14: 1, 15: 3 * count, 17: 1, 19: 3 * count}.get(kind, 0)
        rest = struct.unpack_from(f"<{words}I", data, offset + 12)
        yield name, info, value, kind, rest
        offset += 12 + 4 * words


def base_types(data):
    types, strings = sections(data)
    # ID 0 denotes void. Local IDs start after the last vmlinux type.
    return 1 + sum(1 for _ in records(types)), strings


def decode(data, base):
    """Keep base type IDs, resolve names and retain ordered links to local types."""
    first, pool = base
    types, strings = sections(data)
    names = pool + strings

    def name(start):
        end = names.find(b"\0", start)
        if end < 0:
            raise ValueError("unknown BTF string")
        if start and start == end:
            raise ValueError("empty BTF name at a nonzero offset")
        return names[start:end]

    nodes = []
    for start, info, value, kind, extra in records(types):
        if start and kind in (2, 3, 9, 10, 11, 13):
            raise ValueError("expected a zero BTF name offset")
        links = []

        def ref(number):
            if number < first:
                return number
            links.append(number - first)
            return None

        if kind in (2, 8, 9, 10, 11, 12, 13, 14, 17, 18):
            value = ref(value)
        fields = [name(start), info, value]
        if kind == 3:  # Array element and index types.
            fields.extend((ref(extra[0]), ref(extra[1]), extra[2]))
        elif kind in (4, 5, 6, 13, 15, 19):
            # Members, enumerators, parameters and data section entries.
            width = 2 if kind in (6, 13) else 3
            for i in range(0, len(extra), width):
                fields.append(ref(extra[i]) if kind == 15 else name(extra[i]))
                fields.append(ref(extra[i + 1]) if kind in (4, 5, 13) else extra[i + 1])
                if width == 3:
                    fields.append(extra[i + 2])
        else:
            fields.extend(extra)
        nodes.append((tuple(fields), tuple(links)))
    if any(link >= len(nodes) for _, links in nodes for link in links):
        raise ValueError("unknown local BTF type")
    return nodes, Counter(strings.split(b"\0"))


def reordered(left, right):
    """Prove a one-to-one match even when types refer to each other in cycles."""
    if len(left) != len(right):
        return False
    # Group by contents, then refine each group by its neighbours until stable.
    groups = [[0] * len(left), [0] * len(right)]
    incoming = []
    for nodes in (left, right):
        parents = [[] for _ in nodes]
        for index, (_, links) in enumerate(nodes):
            for slot, target in enumerate(links):
                parents[target].append((index, slot))
        incoming.append(parents)
    previous = 0
    while True:
        labels = {}
        for side, nodes in enumerate((left, right)):
            old = groups[side]
            new = []
            for index, (fields, links) in enumerate(nodes):
                parents = sorted((old[i], slot) for i, slot in incoming[side][index])
                key = old[index], fields, tuple(old[i] for i in links), tuple(parents)
                new.append(labels.setdefault(key, len(labels)))
            groups[side] = new
        if Counter(groups[0]) != Counter(groups[1]):
            return False
        if len(labels) == len(left) or len(labels) == previous:
            break
        previous = len(labels)

    return match_groups(left, right, *groups)


def match_groups(left, right, source, target):
    """Follow ordered links to resolve ties, undoing a choice if it conflicts."""
    positions = defaultdict(list)
    for index, label in enumerate(target):
        positions[label].append(index)
    mapping, used = {}, set()

    def pair(a, b):
        pending = [(a, b)]
        while pending:
            i, j = pending.pop()
            if i in mapping:
                if mapping[i] != j:
                    return False
                continue
            if j in used or source[i] != target[j]:
                return False
            mapping[i] = j
            used.add(j)
            # Members of a group have identical fields and link counts.
            pending.extend(zip(left[i][1], right[j][1], strict=True))
        return True

    order = sorted(range(len(left)), key=lambda i: len(positions[source[i]]))
    choices = []
    index = 0
    while index < len(order):
        choices.append((index, iter(positions[source[order[index]]]), len(mapping)))
        while choices:
            index, candidates, checkpoint = choices[-1]
            while len(mapping) > checkpoint:
                used.remove(mapping.popitem()[1])
            candidate = next(candidates, None)
            if candidate is None:
                choices.pop()
            elif pair(order[index], candidate):
                break
        else:
            return False
        while index < len(order) and order[index] in mapping:
            index += 1
    return True


def compare(built, stock, base):
    other, actual = split_module(built)
    expected, original = split_module(stock)
    if other != expected:
        raise ValueError("module differs outside BTF")
    left, names = decode(actual, base)
    right, original_names = decode(original, base)
    same = names == original_names and reordered(left, right)
    return dict(comparison="reordered" if same else "unresolved",
                builtTypes=len(left), stockTypes=len(right))
