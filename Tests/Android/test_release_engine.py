"""Build tiny signed images and check what the release flow accepts for avo-vmm."""

import hashlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Android/Image/release"), str(ROOT / "Android/Image/remix")]
import engine
import target

INDEX = 1796428803


def be(value, size=4):
    return value.to_bytes(size, "big")


def le(value, size=4):
    return value.to_bytes(size, "little")


def pad(data, size):
    return data + bytes(-len(data) % size)


class Signer:
    """A throwaway RSA 2048 key that lives in a temporary folder."""

    def __init__(self, folder):
        self.path = folder / "key.pem"
        subprocess.run(["openssl", "genrsa", "-out", self.path, "2048"], check=True, capture_output=True)
        out = subprocess.run(["openssl", "rsa", "-in", self.path, "-noout", "-modulus"],
                             check=True, capture_output=True, text=True).stdout
        self.public = be(2048) + bytes(4) + bytes.fromhex(out.strip().split("=")[1]) + bytes(256)

    def sign(self, message):
        return subprocess.run(["openssl", "dgst", "-sha256", "-sign", self.path], input=message,
                              check=True, capture_output=True).stdout


def descriptor(kind, fixed, *variable):
    body = pad(fixed + b"".join(variable), 8)
    return be(kind, 8) + be(len(body), 8) + body


def hash_of(name, data):
    name = name.encode()
    return descriptor(2, be(len(data), 8) + b"sha256".ljust(32, b"\0") + be(len(name)) + be(4) + be(32) + bytes(64),
                      name, b"salt", hashlib.sha256(b"salt" + data).digest())


def tree_of(name, data, algorithm=b"sha256"):
    name = name.encode()
    fixed = be(1) + be(len(data), 8) + bytes(16) + be(4096) * 2 + bytes(20) + algorithm.ljust(32, b"\0")
    return descriptor(1, fixed + be(len(name)) + be(4) + be(32) + bytes(64), name, b"salt",
                      engine.tree_root(data, b"salt"))


def chain(name, location, key):
    name = name.encode()
    return descriptor(4, be(location) + be(len(name)) + be(len(key)) + bytes(64), name, key)


def property_of(name, value):
    name, value = name.encode(), value.encode()
    return descriptor(0, be(len(name), 8) + be(len(value), 8), name + b"\0" + value + b"\0")


def struct(signer, descriptors=b"", index=INDEX, flags=0, algorithm=1, header_bytes=()):
    descriptors = pad(descriptors, 8)
    rest = pad(descriptors + signer.public, 64)
    header = b"AVB0" + be(1) + be(0) + be(320, 8) + be(len(rest), 8) + be(algorithm)
    for at, size in ((0, 32), (32, 256), (len(descriptors), len(signer.public)), (0, 0), (0, len(descriptors))):
        header += be(at, 8) + be(size, 8)
    header = (header + be(index, 8) + be(flags) + be(0)).ljust(256, b"\0")
    for at, value in header_bytes:
        header = header[:at] + bytes([value]) + header[at + 1:]
    message = header + rest
    return header + pad(hashlib.sha256(message).digest() + signer.sign(message), 64) + rest


def footer(data, vbmeta):
    image = pad(data, 4096)
    at = len(image)
    return pad(image + vbmeta, 4096) + bytes(4096 - 64) + (
        b"AVBf" + be(1) + be(0) + be(len(data), 8) + be(at, 8) + be(len(vbmeta), 8)).ljust(64, b"\0")


def sealed(data, at):
    """Put the SHA-256 of data with zeros at that place there."""
    data = bytearray(data)
    data[at:at + 32] = bytes(32)
    data[at:at + 32] = hashlib.sha256(data).digest()
    return bytes(data)


def super_image(partitions, limit=65536, first=None, entries=None):
    """A liblp image with one linear extent for each partition and two copies of its tables.

    first changes the first copy of the table alone, entries the partition rows of both.
    """
    rows, extents, blobs, sector = b"", b"", b"", (1 << 20) // 512
    for n, (name, data) in enumerate(partitions):
        rows += name.encode().ljust(36, b"\0") + le(1) + le(n) + le(1) + le(0)
        extents += le(len(data) // 512, 8) + le(0) + le(sector + len(blobs) // 512, 8) + le(0)
        blobs += data
    rows = entries(rows) if entries else rows
    tables = rows + extents
    header = bytearray(le(0x414C5030) + b"\x0a\0\2\0" + le(128) + bytes(32) + le(len(tables)) +
                       hashlib.sha256(tables).digest() + le(0) + le(len(partitions)) + le(52) +
                       le(len(rows)) + le(len(partitions)) + le(24) + bytes(24))
    second = sealed(header, 12) + tables
    first = first(second) if first else second
    geometry = sealed(le(0x616C4467) + le(52) + bytes(32) + le(limit) + le(3) + le(4096), 8)
    image = bytearray(1 << 20)
    for at in (4096, 8192):
        image[at:at + 52] = geometry
    image[12288:12288 + len(first)] = first
    at = 12288 + 3 * limit
    if at + len(second) > len(image):  # The largest limit puts the second copy past the extents.
        return bytes(image) + blobs + bytes(at - len(image) - len(blobs)) + second
    image[at:at + len(second)] = second
    return bytes(image) + blobs


class EngineRules(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temporary.cleanup)
        root = Path(cls.temporary.name)
        for name in ("ours", "theirs"):
            (root / name).mkdir()
        cls.ours, cls.theirs = Signer(root / "ours"), Signer(root / "theirs")

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.data = {name: bytes([n + 1]) * 9000 for n, name in enumerate(engine.RUN)}
        self.other = b"o" * (300 * 4096)
        self.build()

    def build(self, **changes):
        """Write a good set. Keyword arguments replace single parts."""
        get = changes.get
        key = self.ours
        for name in ("boot", "init_boot"):
            self.write(name, footer(self.data[name], struct(key, get(name, hash_of(name, self.data[name])))))
        self.write("vendor_boot", footer(self.data["vendor_boot"], b""))
        self.write("vbmeta_system", get("vbmeta_system", struct(key, tree_of("system", b"s" * 4096))))
        top = (chain("boot", 2, key.public) + chain("init_boot", 3, key.public) +
               chain("vbmeta_system", get("location", 1), key.public) +
               get("vendor_boot", hash_of("vendor_boot", self.data["vendor_boot"])))
        self.write("vbmeta", struct(key, top, get("index", INDEX), get("flags", 0)))
        signature = get("other", struct(key, tree_of("system_other", self.other)))
        self.super = self.folder / "super.raw"
        self.super.write_bytes(super_image([("system_a", b"a" * 4096), ("system_b", footer(self.other, signature))],
                                           get("limit", 65536)))

    def write(self, name, data):
        (self.folder / f"{name}.img").write_bytes(data)

    def check(self, key=None, index=INDEX, other=True):
        return engine.verify(key or self.ours.public, self.folder, self.super, index, other)

    def refused(self, partition, word, **arguments):
        with self.assertRaises(engine.Refused) as caught:
            self.check(**arguments)
        self.assertEqual((caught.exception.partition, caught.exception.word), (partition, word), caught.exception)

    def flip(self, path, at):
        data = bytearray(path.read_bytes())
        data[at] ^= 1
        path.write_bytes(data)

    def test_a_good_set_and_its_digest(self):
        # The order is vbmeta, then each chained struct as vbmeta names it.
        whole = b"".join(
            data[:256 + int.from_bytes(data[12:20], "big") + int.from_bytes(data[20:28], "big")]
            for data in [(self.folder / "vbmeta.img").read_bytes(),
                         *(engine.behind_footer((self.folder / f"{n}.img").read_bytes()) for n in ("boot", "init_boot")),
                         (self.folder / "vbmeta_system.img").read_bytes()])
        self.assertEqual(self.check(), (len(whole), hashlib.sha256(whole).hexdigest()))

    def test_key(self):
        self.refused("vbmeta", "key", key=self.theirs.public)
        self.refused("vbmeta", "no-key", key=b"-----BEGIN PUBLIC KEY-----")
        self.build(other=struct(self.theirs, tree_of("system_other", self.other)))
        self.refused("system_other", "key")
        self.build(vbmeta_system=struct(self.theirs))
        self.refused("vbmeta_system", "key")

    def test_changed_contents(self):
        for name, at, word in (("vbmeta", 300, "signature"), ("vbmeta", 700, "signature"), ("boot", 5, "hash"),
                               ("init_boot", 8999, "hash"), ("vendor_boot", 0, "hash"),
                               ("vbmeta_system", 200, "signature")):
            with self.subTest(name=name, at=at):
                self.build()
                self.flip(self.folder / f"{name}.img", at)
                self.refused(name, word)
        self.build()
        self.flip(self.super, (1 << 20) + 4096 + 77)
        self.refused("system_other", "hash")

    def test_every_boot_image_needs_a_descriptor(self):
        # libavb passes over a partition that no descriptor names.
        for name in engine.RUN:
            with self.subTest(name=name):
                self.build(**{name: b""})
                self.refused(name, "unsigned")
        (self.folder / "vendor_boot.img").unlink()
        self.build()
        (self.folder / "vbmeta_system.img").unlink()
        self.refused("vbmeta_system", "missing")

    def test_flags_and_unsigned_structs(self):
        for flags in (1, 2):
            self.build(flags=flags)
            self.refused("vbmeta", "flags")
        self.build(vbmeta_system=struct(self.ours, flags=1))
        self.refused("vbmeta_system", "flags")
        self.build(vbmeta_system=struct(self.ours, algorithm=0))
        self.refused("vbmeta_system", "unsigned")

    def test_header_rules_of_libavb(self):
        # Key metadata inside its block and a release string of 47 bytes are fine.
        for good in ((95, 8), (174, 120)):
            engine.vbmeta("vbmeta", struct(self.ours, header_bytes=[good]), self.ours.public)
        for bad in ((94, 0x10), (175, 120)):
            self.build(vbmeta_system=struct(self.ours, header_bytes=[bad]))
            self.refused("vbmeta_system", "malformed")

    def test_signed_android(self):
        good = {"system.os_version": "17", "system.security_patch": "2026-12-05",
                "vendor.security_patch": "2026-12-05", "boot.security_patch": "2027-01-05"}

        def read(changes=None, extra=b""):
            values = {**good, **(changes or {})}
            data = b"".join(property_of(f"com.android.build.{n}", v) for n, v in values.items() if v is not None)
            vbmeta = struct(self.ours, tree_of("system", b"s" * 4096) + data + extra)
            return engine.signed_android(engine.vbmeta("vbmeta", vbmeta, self.ours.public)["descriptors"])

        self.assertEqual(read(), {"os_version": "17", "system": "2026-12-05", "vendor": "2026-12-05", "boot": "2027-01-05"})
        # The first one counts, as in the engine.
        self.assertEqual(read(extra=property_of("com.android.build.system.os_version", "18"))["os_version"], "17")
        for name, key in (("system.os_version", "os_version"), ("boot.security_patch", "boot")):
            for value in (None, "", "soon", "1" * 33):
                self.assertIsNone(read({name: value})[key], value)
        # Wrong lengths say nothing and stop nothing.
        self.assertEqual(read(extra=descriptor(0, be(99, 8) + be(1, 8)))["system"], "2026-12-05")

    def test_chain_rules(self):
        self.build(vbmeta_system=struct(self.ours, chain("boot", 9, self.ours.public)))
        self.refused("vbmeta_system", "malformed")
        for location in (0, 2):
            self.build(location=location)
            self.refused("vbmeta", "malformed")

    def test_system_other(self):
        self.build(other=b"")
        self.refused("system_other", "missing")
        self.build(other=struct(self.ours, algorithm=0))
        self.refused("system_other", "unsigned")
        for wrong in (b"", tree_of("system", self.other), tree_of("system_other", self.other, b"blake2b-256")):
            self.build(other=struct(self.ours, wrong))
            self.refused("system_other", "unsigned")
        self.super.write_bytes(super_image([("system_a", b"a" * 4096)]))
        self.refused("system_other", "missing")
        self.assertTrue(self.check(other=False))
        self.build()
        self.refused("system_other", "unsigned", other=False)

    def test_both_copies_of_the_table_say_the_same(self):
        # Android reads the second copy when it refuses the first, here for a version it does not know.
        good = self.super.read_bytes()
        for at in (4096 + 40, 8192 + 40, 12288 + 6, 12288 + 3 * 65536 + 6):
            image = bytearray(good)
            image[at] ^= 9
            start, size, seal = (at - 40, 52, 8) if at < 12288 else (at - 6, 128, 12)
            image[start:start + size] = sealed(image[start:start + size], seal)
            self.super.write_bytes(image)
            self.refused("super", "malformed")

    def test_one_name_is_one_partition(self):
        partitions = [("system_a", b"a" * 4096), ("system_b", footer(self.other, struct(
            self.ours, tree_of("system_other", self.other)))), ("system_b", b"e" * 8192)]

        def empty(rows):  # The first system_b has no extents, so Android maps the second.
            return rows[:52 + 44] + le(0) + rows[52 + 48:]

        def disabled(rows):
            return rows[:52 + 36] + le(1 | 8) + rows[52 + 40:]

        for entries in (None, empty, disabled):
            self.super.write_bytes(super_image(partitions, entries=entries))
            self.refused("super", "malformed")

    def test_extents_stay_inside_the_image(self):
        self.super.write_bytes(self.super.read_bytes()[:-4096])
        self.refused("super", "malformed")

    def test_limits(self):
        self.build(vbmeta_system=struct(self.ours, descriptor(0, bytes(engine.VBMETA_MAX))))
        self.refused("vbmeta_system", "malformed")
        self.build(limit=engine.TABLE_MAX)
        self.check()
        self.build(limit=engine.TABLE_MAX + 512)
        self.refused("super", "malformed")
        self.build()
        self.flip(self.super, 12288 + 130)
        self.refused("super", "malformed")
        # Sparse, so this takes no space.
        with (self.folder / "boot.img").open("r+b") as f:
            f.truncate(engine.IMAGE_MAX + 1)
        self.refused("boot", "malformed")

    def test_every_index_is_the_one_asked_for(self):
        self.refused("vbmeta", "rollback", index=INDEX + 1)
        self.build(vbmeta_system=struct(self.ours, index=INDEX - 1))
        self.refused("vbmeta_system", "rollback")
        self.build(other=struct(self.ours, tree_of("system_other", self.other), INDEX - 1))
        self.refused("system_other", "rollback")


class RollbackIndex(unittest.TestCase):
    def misc_info(self, **changes):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "misc_info.txt"
        lines = [f"{key}=--padding_size 4096 --rollback_index {changes.get(key, 1796428800)}"
                 for key in sorted(target.ROLLBACK) if changes.get(key, 1) is not None]
        lines += [f"avb_{name}_key_path=test.pem" for name in target.DLKM]
        path.write_text("\n".join(lines) + "\n")
        return path

    def test_releases_raise_every_index(self):
        found = []
        for rollback in (1, 2, 7):
            path = self.misc_info()
            index = target.set_misc_info(path, Path("/k/avb.pem"), "17174557", 7, rollback)
            self.assertEqual(path.read_text().count(f"--rollback_index {index}\n"), len(target.ROLLBACK))
            self.assertNotIn("1796428800", path.read_text())
            found.append(index)
        self.assertEqual(found, [1796428801, 1796428802, 1796428807])

    def test_an_unknown_or_missing_index_stops_the_build(self):
        for changes in ({"avb_boot_add_hash_footer_args": 5}, {"avb_vbmeta_system_args": None}):
            with self.assertRaisesRegex(ValueError, "one rollback index"):
                target.set_misc_info(self.misc_info(**changes), Path("/k/avb.pem"), "17174557", 1, 1)


if __name__ == "__main__":
    unittest.main()
