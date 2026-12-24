#!/usr/bin/env python3
"""Mutate a signed image set and compare the engine with its oracles.

    python3 -B run.py WORK [--random N] [--seed N] [--only TEXT] [--fixed]

Two kinds of change. An attacker's change keeps no signature right, so the
engine must refuse it, or start exactly what the unchanged set starts. A
signer's change is signed again with the test key, so the engine may accept
it, and then `avbtool verify_image` must accept it too.

Every case is a label and a function. The function builds the changed images
when its turn comes, and nothing keeps them afterwards. This process and the
engine each get 3 GiB of address space (avbrig.LIMIT), one engine at a time.

The exit status is 0 when nothing unexpected turned up. What the review
already reported is counted under its finding number and does not fail the
run. With the fixes applied, pass --fixed: then those cases must be gone too,
but for number 7, which is by design.
"""

import argparse
import os
import random
import resource
import shutil
import struct
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent))

import avbrig
import liblp
from avbrig import BLOCK, DESCRIPTOR_FIELDS, FIELDS, HEADER, INTERESTING, SECTOR, Super, get, put


def known(label, verdict):
    """The number of the reported finding that a case belongs to, if any."""
    if "panic" in verdict and ("extent wrap" in label or "sectors=0x7fffffffffffff" in label):
        return 3
    if "maps other bytes" in verdict and "super backup" in label:
        return 1
    if "maps other bytes" in verdict and "super twice" in label:
        return 2
    # Signed by the key's owner, and left to Android or ignored on purpose:
    # hash trees that dm-verity checks, properties, a hash name with bytes
    # after its end, and the key's metadata, which fix 07 checks.
    by_design = ("(tag 1).", "(tag 0).", ".tag=0x0", "hash name with tail", "key_metadata")
    if "avbtool refuses" in verdict and any(part in label for part in by_design):
        return 7
    return None


class Rig:
    def __init__(self, work, arguments):
        self.work, self.arguments = work, arguments
        self.base = avbrig.Baseline(work)
        self.engine = avbrig.Engine(work, self.base.key)
        self.oracles = avbrig.Oracles(work, self.base)
        self.cases = work / "rig" / "cases"
        shutil.rmtree(self.cases, ignore_errors=True)
        self.cases.mkdir(parents=True)
        self.good = self.engine.ask(self.base.folder)
        if not self.good.startswith("ok "):
            sys.exit(f"the engine refuses the unchanged set: {self.good}")
        tree = [d for _, d in avbrig.descriptors(self.struct("system_other")) if get(d, 0, 8) == 1][0]
        self.other_size = get(tree, 20, 8)
        self.count, self.findings, self.tally, self.started = 0, [], {}, time.time()
        self.stricter, self.label = {}, ""

    def note(self, kind, what):
        self.tally[(kind, what)] = self.tally.get((kind, what), 0) + 1

    # Where each struct is, and how to put a changed one back.

    def struct(self, holder):
        image = self.base.files[holder]
        if holder.startswith("vbmeta"):
            return image[:avbrig.vbmeta_size(image)]
        at, size = avbrig.footed(image)
        return image[at:at + size]

    def with_struct(self, holder, changed):
        """The files that differ once `holder` carries the struct `changed`."""
        if holder.startswith("vbmeta"):
            return {holder: changed + bytes(-len(changed) % BLOCK)}
        image = bytearray(self.base.files[holder])
        at, _ = avbrig.footed(image)
        if at + len(changed) > len(image) - 64:
            return None
        image[at:at + len(changed)] = changed
        image[-64:] = avbrig.footer(at, len(changed), get(image, len(image) - 64 + 12, 8))
        return self.with_image(holder, bytes(image))

    def with_image(self, holder, image):
        if holder != "system_other":
            return {holder: image}
        return {holder: image, "super": Super([("system_a", self.base.files["system"]), ("system_b", image)]).build()}

    # One case

    def case(self, label, make, kind):
        """`make()` maps an image name to its new bytes, or to None to remove it."""
        if self.arguments.only and self.arguments.only not in label:
            return
        changed = make()
        if changed is None:
            return
        self.count += 1
        if self.count % 1000 == 0:
            peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024
            print(f"... {self.count} cases, {time.time() - self.started:.0f} s, {peak} MiB", file=sys.stderr, flush=True)
        folder = self.cases / f"{self.count:06d}"
        folder.mkdir()
        for name in self.base.NAMES:
            if name not in changed:
                os.link(self.base.folder / f"{name}.img", folder / f"{name}.img")
            elif changed[name] is not None:
                (folder / f"{name}.img").write_bytes(changed[name])
        answer = self.engine.ask(folder)
        self.label = label
        verdict = self.judge(kind, changed, folder, answer)
        self.note(kind, verdict.split(":")[0])
        if verdict.startswith("FINDING"):
            self.findings.append((label, verdict, answer[:200]))
        shutil.rmtree(folder)

    def judge(self, kind, changed, folder, answer):
        word = answer.split()[0]
        if word in ("panic", "hang", "died"):
            return f"FINDING {word}"
        if word == "refused":
            if kind == "signer" and self.arguments.stricter and self.oracles.avbtool_says(folder) is None:
                self.note("stricter than avbtool", " ".join(answer.split()[1:3]))
                # Which change it was, without its value.
                if not self.label.startswith("random"):
                    self.stricter.setdefault(" ".join(answer.split()[1:3]), set()).add(self.label.split("=")[0])
            return self.mirror(folder, answer, "refused")
        if kind == "attacker":
            runs = lambda line: line.split(" boot=")[1].split(" rollback=")[0]
            if runs(answer) != runs(self.good):
                return "FINDING starts something else"
            if changed.get("super") is not None:
                try:
                    guest = liblp.mapped(changed["super"], "system_b")
                except liblp.Rejected:
                    guest = None  # Android does not come up.
                except liblp.TooLarge:
                    return "accepted, too large for the model of Android"
                if guest is not None and guest[:self.other_size] != self.base.files["system_other"][:self.other_size]:
                    return "FINDING Android maps other bytes"
            if answer.split(" boot=")[0] != self.good.split(" boot=")[0]:
                # Padding that no signature covers, or another struct of the
                # same key in a chained one's place. libavb takes both too.
                if self.oracles.avbtool_says(folder) is None:
                    return "accepted with another vbmeta digest, as avbtool"
                return "FINDING another vbmeta digest"
            return "accepted, unchanged"
        complaint = self.oracles.avbtool_says(folder)
        if complaint is not None:
            return f"FINDING avbtool refuses: {complaint}"
        return self.mirror(folder, answer, "accepted, as avbtool")

    def mirror(self, folder, answer, verdict):
        """Notes where engine.py answers otherwise than the engine."""
        if not self.arguments.mirror:
            return verdict
        said = self.oracles.engine_py_says(folder)
        if said == "absent":
            return verdict
        ours = None if answer.startswith("ok ") else tuple(answer.split()[1:3])
        if (said is None) != (ours is None):
            self.note("engine.py differs", f"engine {' '.join(ours) if ours else 'accepts'}, engine.py {' '.join(said) if said else 'accepts'}")
        return verdict

    # Attacker: no key.

    def flips(self):
        files = self.base.files
        flip = lambda name, at: (f"flip {name}@{at}", lambda: {name: flipped(files[name], at)})
        for name in ("vbmeta", "vbmeta_system"):
            for at in range(len(files[name])):
                yield flip(name, at)
        for name in ("boot", "init_boot", "vendor_boot"):
            where, _ = avbrig.footed(files[name])
            places = set(range(0, where, 97)) | set(range(where, where + 2048)) | set(range(len(files[name]) - 64, len(files[name])))
            for at in sorted(places):
                yield flip(name, at)
        image = files["super"]
        other = image.index(files["system_other"][:BLOCK])
        size = len(files["system_other"])
        where, _ = avbrig.footed(files["system_other"])
        places = set(range(4096, 4096 + 52)) | set(range(8192, 8192 + 52))
        for base in (12288, 12288 + 65536, 12288 + 2 * 65536, 12288 + 3 * 65536):
            places |= set(range(base, base + 256 + 400))
        places |= set(range(other, other + size, 509)) | set(range(other + where, other + where + 1024))
        places |= set(range(other + size - 64, other + size))
        for at in sorted(places):
            yield flip("super", at)

    def unsigned_fields(self):
        """Every number of every struct and footer, changed without a new signature."""
        def struct_field(holder, at, width, value):
            data = bytearray(self.struct(holder))
            put(data, at, width, value)
            return self.with_struct(holder, bytes(data))

        def footer_field(holder, at, width, value):
            data = bytearray(self.base.files[holder])
            put(data, len(data) - 64 + at, width, value)
            return self.with_image(holder, bytes(data))

        for holder in ("vbmeta", "vbmeta_system", "boot", "init_boot", "system_other"):
            for name, at, width in FIELDS:
                for value in INTERESTING[width]:
                    yield f"unsigned {holder}.{name}={value:#x}", lambda h=holder, a=at, w=width, v=value: struct_field(h, a, w, v)
        for holder in ("boot", "init_boot", "system_other"):
            size = len(self.base.files[holder])
            for name, at, width in (("major", 4, 4), ("minor", 8, 4), ("original", 12, 8), ("offset", 20, 8), ("size", 28, 8)):
                for value in INTERESTING[width] + [size, size - 64, size - 65]:
                    yield f"footer {holder}.{name}={value:#x}", lambda h=holder, a=at, w=width, v=value: footer_field(h, a, w, v)

    def sizes(self):
        files = self.base.files
        for name in ("vbmeta", "vbmeta_system", "boot", "init_boot", "vendor_boot", "super"):
            length = len(files[name])
            for size in (0, 1, 63, 64, 255, 256, 4095, length - 4096, length - 64, length - 1):
                yield f"size {name}={size}", lambda n=name, s=size: {n: files[n][:s]}
            for more in (1, 63, 64, 4096):
                yield f"size {name}+{more}", lambda n=name, m=more: {n: files[n] + bytes(m)}
            yield f"size {name} gone", lambda n=name: {n: None}

    def swaps(self):
        """Structs the same key signed, in each other's place."""
        holders = ("vbmeta", "vbmeta_system", "boot", "init_boot", "system_other")
        for holder in holders:
            for donor in holders:
                if donor != holder:
                    yield f"swap {donor} into {holder}", lambda h=holder, d=donor: self.with_struct(h, self.struct(d))
        for name in ("boot", "init_boot", "vendor_boot"):
            for donor in ("boot", "init_boot", "vendor_boot", "system_other"):
                if donor != name:
                    yield f"swap file {donor} as {name}", lambda n=name, d=donor: {n: self.base.files[d]}

    def layout(self):
        """super with a spare partition of the attacker's own bytes at its end."""
        files = self.base.files
        layout = Super([("system_a", files["system"]), ("system_b", files["system_other"])])
        spare = layout.add("spare", b"\xee" * len(files["system_other"]))
        evil = ("system_b", 1, [(len(files["system_other"]) // SECTOR, 0, spare, 0)])
        return layout, evil

    def tables(self):
        """Every number in super's geometry and tables, with right checksums."""
        layout, evil = self.layout()
        entries = layout.entries
        system_b, others = entries[1], [entries[0], entries[2]]
        evil_table = lambda: layout.table(entries=[entries[0], evil, entries[2]])
        yield "super unchanged layout", lambda: {"super": layout.build()}

        def changes():
            for key in ("counts", "sizes"):
                for index in range(4):
                    for value in INTERESTING[4]:
                        yield f"{key}[{index}]={value:#x}", lambda parts, k=key, i=index, v=value: parts[k].__setitem__(i, v)
            for key in ("minor", "header_size", "flags"):
                for value in (0, 1, 2, 3, 9, 127, 128, 129, 255, 256, 257, 0xffff):
                    yield f"{key}={value}", lambda parts, k=key, v=value: parts.__setitem__(k, v)
            for entry in (0, 1):
                for name, at in (("attributes", 36), ("first", 40), ("number", 44), ("group", 48)):
                    for value in INTERESTING[4]:
                        yield f"partition{entry}.{name}={value:#x}", lambda parts, e=entry, a=at, v=value: patch(parts, "partitions", e * 52 + a, "<I", v)
            for extent in (0, 1):
                for name, at, form in (("sectors", 0, "<Q"), ("type", 8, "<I"), ("data", 12, "<Q"), ("source", 20, "<I")):
                    for value in INTERESTING[8 if form == "<Q" else 4] + [(1 << 55) - 1, 1 << 22, (1 << 22) + 8]:
                        yield f"extent{extent}.{name}={value:#x}", lambda parts, e=extent, a=at, f=form, v=value: patch(parts, "extents", e * 24 + a, f, v)

        for label, change in changes():
            yield f"super primary {label}", lambda c=change: {"super": layout.build(primary=layout.table(change=c))}
            # The attacker's own table sits where Android looks second.
            yield f"super backup {label}", lambda c=change: {"super": layout.build(primary=layout.table(change=c), backup=evil_table())}

        def geometry(at, value, both):
            data = bytearray(layout.geometry())
            struct.pack_into("<I", data, at, value)
            changed = avbrig.sealed(bytes(data), 8)
            return {"super": layout.build(geometry=changed, backup_geometry=None if both else layout.geometry())}

        for name, at in (("magic", 0), ("size", 4), ("max", 40), ("slots", 44), ("block", 48)):
            for value in INTERESTING[4] + [52, 65536, 65537, 1 << 20, (1 << 20) + 512]:
                yield f"super geometry {name}={value:#x}", lambda a=at, v=value: geometry(a, v, False)
                yield f"super geometry both {name}={value:#x}", lambda a=at, v=value: geometry(a, v, True)
        twice = {
            "empty first": ("system_b", 1, []),
            "disabled first": ("system_b", 1 | 8, system_b[2]),
            "same again": system_b,
            "slot suffixed": ("system", 1 | 2, system_b[2]),
        }
        for label, first in twice.items():
            yield f"super twice {label}", lambda f=first: {"super": layout.build(primary=layout.table(entries=others + [f, evil]))}
        wrap = ("system_b", 1, [system_b[2][0], ((1 << 55) - 1, 0, 0, 0)])
        yield "super extent wrap", lambda: {"super": layout.build(primary=layout.table(entries=others + [wrap]))}
        for label, pieces in (("zero extent", [(8, 1, 0, 0)]), ("past the end", [(1 << 20, 0, 1 << 30, 0)]),
                              ("overlaps system_a", entries[0][2]), ("the table itself", [(128, 0, 0, 0)])):
            yield f"super system_b {label}", lambda p=pieces: {"super": layout.build(primary=layout.table(entries=others + [("system_b", 1, p)]))}

    # Signer: the test key signs the change.

    def signed_fields(self):
        signer = self.base.ours

        def field(holder, at, width, value):
            data = bytearray(self.struct(holder))
            put(data, at, width, value)
            return self.with_struct(holder, avbrig.resign(bytes(data), signer))

        for holder in ("vbmeta", "vbmeta_system", "boot", "system_other"):
            good = self.struct(holder)
            for name, at, width in FIELDS:
                for value in INTERESTING[width] + [5, 6, 9]:
                    yield f"signed {holder}.{name}={value:#x}", lambda h=holder, a=at, w=width, v=value: field(h, a, w, v)
            for index, (at, descriptor) in enumerate(avbrig.descriptors(good)):
                tag = get(descriptor, 0, 8)
                for name, offset, width in [("tag", 0, 8), ("following", 8, 8)] + DESCRIPTOR_FIELDS.get(tag, []):
                    for value in INTERESTING[width] + [5, 6]:
                        yield (f"signed {holder}.descriptor{index}(tag {tag}).{name}={value:#x}",
                               lambda h=holder, a=at + offset, w=width, v=value: field(h, a, w, v))

    def shapes(self):
        """Whole descriptors added, dropped, doubled and reordered."""
        base, signer = self.base, self.base.ours
        top = self.struct("vbmeta")
        found = [d for _, d in avbrig.descriptors(top)]
        chains = [d for d in found if get(d, 0, 8) == 4]
        boot_hash = [d for _, d in avbrig.descriptors(self.struct("boot"))][0]

        def chain(name, location, key, flags=0):
            body = struct.pack(">IIII", location, len(name), len(key), flags) + bytes(60) + name + key
            body += bytes(-len(body) % 8)
            return struct.pack(">QQ", 4, len(body)) + body

        def algorithm(descriptor, name):
            data = bytearray(descriptor)
            data[24:56] = name.ljust(32, b"\0")
            return bytes(data)

        ours, theirs = base.ours.blob, base.theirs.blob
        without = lambda *gone: [d for d in found if d not in gone]
        shapes = {
            "none": [],
            "reversed": found[::-1],
            "doubled": found + found,
            "chain to itself": found + [chain(b"vbmeta", 9, ours)],
            "chain location 0": found + [chain(b"vbmeta_system", 0, ours)],
            "chain location twice": without(*chains) + [chains[0], chain(b"init_boot", 2, ours), chains[2]],
            "chain other key": without(chains[0]) + [chain(b"boot", 2, theirs)],
            "chain empty key": without(chains[0]) + [chain(b"boot", 2, b"")],
            "chain short key": without(chains[0]) + [chain(b"boot", 2, ours[:-1])],
            "chain odd name": found + [chain(b"../boot", 9, ours)],
            "chain empty name": found + [chain(b"", 9, ours)],
            "chain missing image": found + [chain(b"vbmeta_vendor", 9, ours)],
            "chain flags": without(chains[0]) + [chain(b"boot", 2, ours, 1)],
            "chained and hashed": found + [boot_hash],
            "chained and hashed wrong": found + [boot_hash[:-8] + bytes(8)],
            "hash sha512 name": found + [algorithm(boot_hash, b"sha512")],
            "hash sha1 name": found + [algorithm(boot_hash, b"sha1")],
            "hash name with tail": found + [algorithm(boot_hash, b"sha256\0x")],
            "unknown tag": found + [struct.pack(">QQ", 99, 8) + bytes(8)],
            "cmdline": found + [struct.pack(">QQII", 3, 24, 0, 13) + b"dm=verity ok\0" + bytes(3)],
            "no vendor_boot hash": [d for d in found if get(d, 0, 8) != 2],
            "no boot chain": without(chains[0]),
        }
        for label, parts in shapes.items():
            yield f"shape top {label}", lambda p=parts: self.with_struct("vbmeta", rebuilt(top, b"".join(p), signer))
        inner = self.struct("vbmeta_system")
        tree = [d for _, d in avbrig.descriptors(inner)]
        for label, parts in (("chain in chain", tree + [chains[0]]), ("hash for boot", tree + [boot_hash]),
                             ("none", []), ("tree doubled", tree + tree)):
            yield f"shape vbmeta_system {label}", lambda p=parts: self.with_struct("vbmeta_system", rebuilt(inner, b"".join(p), signer))
        other = self.struct("system_other")
        own = [d for _, d in avbrig.descriptors(other)]
        for label, parts in (("none", []), ("tree doubled", own + own), ("tree and hash", own + [boot_hash]), ("tree of system", tree)):
            yield f"shape system_other {label}", lambda p=parts: self.with_struct("system_other", rebuilt(other, b"".join(p), signer))

        def numbered(holder, value):
            data = bytearray(self.struct(holder))
            put(data, 28, 4, value)
            return self.with_struct(holder, avbrig.resign(bytes(data), signer))

        # Other keys and other algorithm numbers over the same content.
        for holder in ("vbmeta", "vbmeta_system", "boot", "system_other"):
            yield f"shape {holder} their key", lambda h=holder: self.with_struct(h, rekeyed(self.struct(h), base.theirs))
            for value in range(0, 9):
                yield f"shape {holder} algorithm {value}", lambda h=holder, v=value: numbered(h, v)

    def randoms(self, count, seed):
        """Several changes at once, from the lists above. The seed fixes them."""
        if not count:
            return
        chooser = random.Random(seed)
        # Labels and functions only. No image is built until its case runs.
        attacker = list(self.flips()) + list(self.unsigned_fields()) + list(self.tables())
        signer = list(self.signed_fields()) + list(self.shapes())
        for n in range(count):
            pool, kind = (attacker, "attacker") if n % 2 else (signer, "signer")
            picked = chooser.sample(pool, chooser.randint(2, 3))

            def make(picked=picked):
                changed = {}
                for _, one in picked:
                    changed.update(one() or {})
                return changed

            yield "random " + " + ".join(label for label, _ in picked), make, kind

    # Things that are not plain files where the engine reads images. A process
    # each, timed. The two that cost memory run for vbmeta.img alone: every
    # image goes through the same `read`.

    def special(self):
        cheap = (("fifo", lambda path: os.mkfifo(path)),
                 ("folder", lambda path: os.mkdir(path)),
                 ("dangling link", lambda path: os.symlink("nowhere", path)),
                 ("link loop", lambda path: os.symlink(path.name, path)),
                 ("1 TiB of nothing", lambda path: sparse(path, 1 << 40)))
        costly = (("link to /dev/zero", lambda path: os.symlink("/dev/zero", path)),
                  ("2.5 GiB of nothing", lambda path: sparse(path, 5 << 29)))
        plans = [(name, kind) for name in ("vbmeta", "boot", "vbmeta_system", "vendor_boot", "super") for kind in cheap]
        plans += [("vbmeta", kind) for kind in costly]
        for name, (label, make) in plans:
            folder = self.cases / "special"
            self.base.copy(folder)
            path = folder / f"{name}.img"
            path.unlink()
            make(path)
            begun = time.time()
            answer, peak = self.engine.once(folder, timeout=8)
            spent = time.time() - begun
            shutil.rmtree(folder)
            bad = answer == "hang" or answer.startswith(("died", "panic")) or peak > 1024 or spent > 5
            yield f"{name}.img is a {label}", answer[:90], spent, peak, bad


def flipped(data, at):
    data = bytearray(data)
    data[at] ^= 1 << (at % 8)
    return bytes(data)


def patch(parts, key, at, form, value):
    data = bytearray(parts[key])
    if at + struct.calcsize(form) <= len(data):
        struct.pack_into(form, data, at, value % (1 << (8 * struct.calcsize(form))))
    parts[key] = bytes(data)


def sparse(path, size):
    with open(path, "wb") as file:
        file.truncate(size)


def rebuilt(good, descriptors, signer):
    """The struct `good` with other descriptors, laid out and signed again."""
    authentication = get(good, 12, 8)
    key = good[HEADER + authentication + get(good, 64, 8):][:get(good, 72, 8)]
    auxiliary = descriptors + key
    auxiliary += bytes(-len(auxiliary) % 64)
    data = bytearray(good[:HEADER + authentication]) + auxiliary
    put(data, 20, 8, len(auxiliary))
    put(data, 64, 8, len(descriptors))
    put(data, 96, 8, 0)
    put(data, 104, 8, len(descriptors))
    return avbrig.resign(bytes(data), signer)


def rekeyed(good, signer):
    """The same struct with another key in it, signed with that key."""
    data = bytearray(good)
    at = HEADER + get(good, 12, 8) + get(good, 64, 8)
    data[at:at + len(signer.blob)] = signer.blob
    return avbrig.resign(bytes(data), signer)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("work")
    parser.add_argument("--random", type=int, default=2000, help="cases with several changes at once")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--only", help="run the cases whose label has this text")
    parser.add_argument("--kind", choices=("attacker", "signer"), help="run one kind of change alone")
    parser.add_argument("--fixed", action="store_true", help="the fixes are applied: known findings must be gone")
    parser.add_argument("--no-stricter", dest="stricter", action="store_false", help="skip asking avbtool about refusals")
    parser.add_argument("--no-mirror", dest="mirror", action="store_false", help="skip engine.py")
    parser.add_argument("--no-special", dest="special", action="store_false", help="skip the special files")
    arguments = parser.parse_args()
    resource.setrlimit(resource.RLIMIT_AS, (avbrig.LIMIT, avbrig.LIMIT))
    rig = Rig(avbrig.work_folder(), arguments)
    plans = [("attacker", rig.flips()), ("attacker", rig.unsigned_fields()), ("attacker", rig.sizes()),
             ("attacker", rig.swaps()), ("attacker", rig.tables()), ("signer", rig.signed_fields()),
             ("signer", rig.shapes())]
    wanted = lambda kind: arguments.kind in (None, kind)
    for kind, plan in plans:
        for label, make in plan if wanted(kind) else ():
            rig.case(label, make, kind)
    for label, make, kind in rig.randoms(0 if arguments.only else arguments.random, arguments.seed):
        if wanted(kind):
            rig.case(label, make, kind)
    special = list(rig.special()) if arguments.special and not arguments.only and wanted("attacker") else []
    rig.engine.close()

    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024
    print(f"{rig.count} cases in {time.time() - rig.started:.0f} s, seed {arguments.seed}, this process peaked at {peak} MiB")
    for (kind, verdict), count in sorted(rig.tally.items()):
        print(f"  {count:7}  {kind}: {verdict}")
    for refusal, labels in sorted(rig.stricter.items()):
        print(f"  the engine says `{refusal}` and avbtool accepts:")
        for label in sorted(labels):
            print(f"      {label}")
    unexpected, seen = 0, {}
    for label, verdict, answer in rig.findings:
        number = known(label, verdict)
        if number is None or (arguments.fixed and number != 7):
            unexpected += 1
            print(f"UNEXPECTED {verdict}\n    {label}\n    {answer}")
        else:
            seen[number] = seen.get(number, 0) + 1
    for label, answer, spent, peak, bad in special:
        if bad and arguments.fixed:
            unexpected += 1
        elif bad:
            seen[4] = seen.get(4, 0) + 1
        print(f"  {'BAD ' if bad else 'fine'} {label}: {answer} ({spent:.1f} s, {peak} MiB)")
    for number, count in sorted(seen.items()):
        print(f"  finding {number}: {count} cases" + (", signed changes the engine leaves to Android (REPORT.md)" if number == 7 else ""))
    print("nothing unexpected" if not unexpected else f"{unexpected} unexpected")
    sys.exit(1 if unexpected else 0)


if __name__ == "__main__":
    main()
