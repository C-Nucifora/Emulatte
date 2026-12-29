"""Exercise the phone kernel report without real keys, compilers or an Android build."""

from contextlib import redirect_stdout
import gzip
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import compare_phone_build as phone
import module_btf as btf


def section(types, names):
    return struct.pack("<HBB5I", 0xEB9F, 1, 0, 24, 0, len(types), len(types), len(names)) + types + names


def record(name, kind, value, *words, count=0):
    return struct.pack("<3I", name, kind << 24 | count, value) + struct.pack(f"<{len(words)}I", *words)


def module(payload):
    # Minimal ELF64 with a string table, a final .BTF section and alignment padding.
    names = b"\0.BTF\0"
    start = 64 + len(names)
    table = (start + len(payload) + 7) & ~7
    data = bytearray(table + 3 * 64)
    data[:7] = b"\x7fELF\x02\x01\x01"
    struct.pack_into("<HH", data, 16, 1, 183)
    struct.pack_into("<Q", data, 40, table)
    struct.pack_into("<HHH", data, 58, 64, 3, 1)
    data[64:start] = names
    data[start:start + len(payload)] = payload
    struct.pack_into("<IIQQQQIIQQ", data, table + 64, 0, 3, 0, 0, 64, len(names), 0, 0, 1, 0)
    struct.pack_into("<IIQQQQIIQQ", data, table + 128, 1, 1, 0, 0, start, len(payload), 0, 0, 1, 0)
    return bytes(data)


BASE = section(record(1, 1, 4, 32), b"\0int\0")
# Base IDs are void and int. Local IDs 2 and 3 form a cycle.
BUILT = module(section(record(5, 4, 8, 10, 3, 0, count=1) + record(0, 2, 2), b"node\0next\0"))
STOCK = module(section(record(0, 2, 3) + record(10, 4, 8, 5, 2, 0, count=1), b"next\0node\0"))
OTHER = module(section(record(0, 2, 1), b""))
ELF = b"\x7fELFbody"
SIGNED = ELF + b"sig" + struct.pack(">8BI", 0, 0, 2, 0, 0, 0, 0, 0, 3) + phone.TRAILER


class TypeTests(unittest.TestCase):
    def setUp(self):
        self.base = btf.base_types(BASE)
        self.assertEqual(self.base, (2, b"\0int\0"))

    def test_reordered_names_types_and_recursive_links(self):
        self.assertEqual(btf.compare(BUILT, STOCK, self.base),
                         dict(comparison="reordered", builtTypes=2, stockTypes=2))
        self.assertEqual(btf.compare(OTHER, STOCK, self.base),
                         dict(comparison="unresolved", builtTypes=1, stockTypes=2))

    def test_same_group_sizes_cannot_prove_matching_cycles(self):
        two_pairs = [("x", (i,)) for i in (1, 0, 3, 2)]
        one_cycle = [("x", (i,)) for i in (1, 2, 3, 0)]
        self.assertFalse(btf.reordered(two_pairs, one_cycle))

    def test_resolve_ties_using_the_references(self):
        def pointers(first, second):
            types = record(0, 2, first) + record(0, 2, second) + record(0, 2, 1) * 2
            return module(section(types, b""))

        report = btf.compare(pointers(4, 5), pointers(5, 4), self.base)
        self.assertEqual(report["comparison"], "reordered")
        # The first choice pairs a two-node cycle with a three-node cycle.
        left = [("x", (i,)) for i in (1, 0, 3, 4, 2)]
        right = [("x", (i,)) for i in (1, 2, 0, 4, 3)]
        self.assertTrue(btf.reordered(left, right))

    def test_pointer_name_must_be_zero_even_at_a_string_terminator(self):
        for offset in (1, 4):
            with self.subTest(offset=offset), self.assertRaisesRegex(ValueError, "name"):
                btf.compare(module(section(record(offset, 2, 1), b"")), OTHER, self.base)
        with self.assertRaisesRegex(ValueError, "empty BTF name"):
            btf.decode(section(record(4, 4, 8, 1, 1, 0, count=1), b""), self.base)

    def test_ordered_links_constants_and_unused_strings_matter(self):
        def graph(first=2, second=3, count=5, pool=b""):
            types = record(0, 2, 1) + record(0, 2, 0) + record(0, 3, 0, first, second, count)
            return module(section(types, pool))

        for changed in (graph(3, 2), graph(count=3), graph(pool=b"unused\0")):
            self.assertEqual(btf.compare(graph(), changed, self.base)["comparison"], "unresolved")

    def test_only_type_ids_are_remapped(self):
        cases = (
            (record(0, 6, 4, 1, 2, count=1), (b"", 6 << 24 | 1, 4, b"int", 2), ()),
            (record(0, 19, 8, 1, 3, 2, count=1), (b"", 19 << 24 | 1, 8, b"int", 3, 2), ()),
            (record(0, 13, 2, 1, 2, count=1), (b"", 13 << 24 | 1, None, b"int", None), (0, 0)),
            (record(0, 15, 8, 2, 3, 4, count=1), (b"", 15 << 24 | 1, 8, None, 3, 4), (0,)),
            (record(0, 17, 2, 2), (b"", 17 << 24, None, 2), (0,)),
        )
        for data, fields, links in cases:
            nodes, _ = btf.decode(section(data, b""), self.base)
            self.assertEqual(nodes, [(fields, links)])

    def test_bad_btf_names_types_headers_and_records(self):
        for bad in (section(record(5, 2, 1), b""), section(record(5, 2, 1), b"name"),
                    section(record(0, 2, 3), b""), section(record(0, 20, 1), b""),
                    section(record(0, 3, 0), b""), BASE[:-1], b"\0" + BASE[1:]):
            with self.assertRaises((ValueError, struct.error)):
                btf.decode(bad, self.base)

    def test_bad_padding_headers_and_changes_outside_type_metadata(self):
        table, = struct.unpack_from("<Q", BUILT, 40)
        for offset in (0, 18, 40, 58, 65, table - 1, table + 128 + 32, table + 128 + 48):
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                changed = bytearray(BUILT)
                changed[offset] ^= 1
                btf.compare(changed, STOCK, self.base)
        changed = bytearray(BUILT)
        changed[30] = 1
        with self.assertRaisesRegex(ValueError, "outside BTF"):
            btf.compare(changed, STOCK, self.base)


class PhoneBuildTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.gki, self.device, self.external, self.llvm = (self.root / d for d in ("gki", "device", "ext", "bin"))
        self.zip = self.root / "target.zip"
        self.argv = [str(self.zip), str(self.gki), str(self.device), str(self.external),
                     "--llvm-bin", str(self.llvm)]
        self.config = b"CONFIG_MODULES=y\n"
        self.cert = b"\x30\x82\x05\x28" + b"B" * 1320
        self.stock = (struct.pack("<III4s", 4, 20, 3, b"GNU\0") + b"s" * 20 + b"image"
                      + self.cert[:4] + b"A" * 1320 + struct.pack("<Q", 1324)
                      + b"IKCFG_ST" + gzip.compress(self.config) + b"IKCFG_ED")
        self.built = self.stock[:16] + b"b" * 20 + b"image" + self.cert + self.stock[1365:]
        self.calls = []
        self.llvm.mkdir()
        (self.llvm / "llvm-objcopy").write_bytes(b"llvm")
        (self.llvm / "llvm-strip").symlink_to("llvm-objcopy")
        for root, total in ((self.gki, 105), (self.device, 156)):
            root.mkdir()
            (root / ".config").write_bytes(self.config)
            (root / "modules.order").write_text("".join(f"m{i}.o\n" for i in range(total)))
        for path, data in (("arch/arm64/boot/Image", self.built), ("certs/signing_key.x509", self.cert)):
            (self.gki / path).parent.mkdir(parents=True)
            (self.gki / path).write_bytes(data)
        self.files = {"BOOT/kernel": self.stock, "META/kernel_configs.txt": self.config}
        for i in range(156):
            self.files[f"drivers/m{i}.ko"] = SIGNED if i < 105 else STOCK
            if i < 8:
                self.files[f"ramdisk/m{i}.ko"] = SIGNED
        for name in phone.EXTERNAL:
            self.files[name] = ELF
        self.write_target()

        def pins(root):
            return {name: phone.remix.sha256(root / name) for name in (".config", "modules.order")}

        for mock in (patch.multiple(phone, LLVM=phone.sha256(b"llvm"), BASE_BTF=phone.sha256(BASE),
                                    IMAGE=phone.sha256(self.stock), GKI=pins(self.gki), DEVICE=pins(self.device),
                                    BUILD_ID=16, CERTIFICATE=41, CERTIFICATE_SIZE=1365),
                     patch.object(phone.remix, "pins", side_effect=lambda _: ({"target": (self.pin, "")}, "", "target")),
                     patch.object(phone.subprocess, "run", side_effect=self.llvm_call)):
            mock.start()
            self.addCleanup(mock.stop)

    def write_target(self):
        with ZipFile(self.zip, "w") as archive:
            for path, data in self.files.items():
                archive.writestr(path, data)
        self.pin = phone.remix.sha256(self.zip)

    def llvm_call(self, args, *, check):
        self.assertTrue(check)
        self.calls.append(args)
        if args[0] == self.llvm / "llvm-objcopy":
            self.assertEqual(args[1:-1], ["-O", "binary", "--only-section=.BTF", self.gki / "vmlinux"])
            args[-1].write_bytes(BASE)
        else:
            tool, strip, src, option, dst = args
            self.assertEqual((tool, strip, option), (self.llvm / "llvm-strip", "--strip-debug", "-o"))
            self.assertNotEqual(src, dst)
            dst.write_bytes((OTHER if src.name == "m155.ko" else BUILT) if src.parent == self.device else ELF)

    def test_report_keeps_unresolved_module_and_exact_hashes(self):
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(phone.main(self.argv), 2)
        report = json.loads(out.getvalue())
        self.assertEqual(len(self.calls), 162)
        self.assertFalse(self.calls[0][-1].parent.exists())
        self.assertFalse(report["image"]["exact"])
        self.assertEqual(report["counts"], dict(beforeSigning=105, exact=5, reordered=50, unresolved=1))
        self.assertEqual(report["unresolved"], ["m155.ko"])
        self.assertEqual(report["modules"]["m7.ko"]["paths"], ["drivers/m7.ko", "ramdisk/m7.ko"])
        self.assertEqual(report["modules"]["m7.ko"]["stockSha256"], phone.sha256(SIGNED))
        self.assertEqual(report["modules"]["m7.ko"]["builtSha256"], phone.sha256(ELF))
        self.assertEqual((self.gki / "arch/arm64/boot/Image").read_bytes(), self.built)
        self.files["drivers/m155.ko"] = OTHER
        self.write_target()
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(phone.main(self.argv), 0)
        self.assertEqual(json.loads(out.getvalue())["unresolved"], [])

    def test_input_checks_precede_llvm(self):
        for file in (self.zip, self.llvm / "llvm-objcopy", self.gki / ".config", self.device / "modules.order"):
            original = file.read_bytes()
            file.write_bytes(b"changed")
            with self.subTest(file=file), self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                phone.main(self.argv)
            file.write_bytes(original)
        (self.llvm / "llvm-strip").unlink()
        (self.llvm / "llvm-strip").write_bytes(b"different")
        with self.assertRaisesRegex(ValueError, "llvm-strip"):
            phone.main(self.argv)
        self.assertEqual(self.calls, [])

    def test_no_other_image_bytes_can_differ(self):
        for index in (0, 36, 41, 1365, -1):
            changed = bytearray(self.built)
            changed[index] ^= 1
            with self.subTest(index=index), self.assertRaises(ValueError):
                phone.compare_image(changed, self.stock, self.cert)
        with self.assertRaisesRegex(ValueError, "certificate"):
            phone.compare_image(self.built, self.stock, b"other")
        with self.assertRaisesRegex(ValueError, "BOOT/kernel"):
            phone.compare_image(self.built, self.built, self.cert)

    def test_invalid_signatures_and_changed_code_fail(self):
        self.assertEqual(phone.before_signing(SIGNED), ELF)
        for data in (ELF, SIGNED[:-1], SIGNED.replace(b"\x02", b"\x03"),
                     SIGNED.replace(b"\x03", b"\0"), SIGNED.replace(b"\x03", b"\xff")):
            with self.assertRaises(ValueError):
                phone.before_signing(data)
        for group, stock in (("gki", SIGNED), ("external", ELF)):
            with self.assertRaisesRegex(ValueError, "differs"):
                phone.compare_module(group, ELF + b"change", stock, None)

    def test_missing_and_conflicting_ramdisk_copies(self):
        self.files["ramdisk/m0.ko"] += b"change"
        self.write_target()
        with self.assertRaisesRegex(ValueError, "conflicting copies"):
            phone.main(self.argv)
        del self.files["ramdisk/m0.ko"]
        self.write_target()
        with self.assertRaisesRegex(ValueError, "module lists differ"):
            phone.main(self.argv)

    def test_different_base_types_never_reach_module_comparison(self):
        with patch.object(phone, "BASE_BTF", phone.sha256(b"other")), self.assertRaisesRegex(ValueError, "base.btf"):
            phone.main(self.argv)
        self.assertEqual(len(self.calls), 1)


if __name__ == "__main__":
    unittest.main()
