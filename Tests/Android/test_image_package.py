import contextlib
import hashlib
import importlib.util
import io
import json
import lzma
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("image_package", ROOT / "Tools/Release/image-package.py")
image_package = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(image_package)

sys.path.insert(0, str(ROOT / "Tests/Fixtures"))
import image_fixture

CHUNK = 1024


def contents():
    """Nine small images: random data, a long run of zeros, repeats and odd sizes."""
    images = {name: name.encode() * 40 for name in image_package.IMAGE_NAMES}
    noise = b"".join(hashlib.sha256(bytes([n])).digest() for n in range(100))
    images["super.img"] = noise[:CHUNK] + bytes(3 * CHUNK) + noise[:CHUNK] + b"tail"
    images["userdata.img"] = bytes(2 * CHUNK)
    images["boot.img"] = b"x"
    images.update({name: image_fixture.vbmeta(image_fixture.android_key(), 1000) for name in image_fixture.VBMETA})
    return images


def build(images, output, key, version="test-1", sequence=1, minimum="0.1.0", *, facts, replaces_from=1, **options):
    return image_package.build(
        images, output, key, version, sequence, minimum, facts, replaces_from, **{"chunk_size": CHUNK, **options})


@unittest.skipUnless(shutil.which("openssl"), "signatures need openssl")
class ImagePackageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = tempfile.TemporaryDirectory()
        base = Path(cls.shared.name)
        cls.key, cls.public = base / "key.pem", base / "key.pub.pem"
        cls.other_key, cls.other_public = base / "other.pem", base / "other.pub.pem"
        image_package.keygen(cls.key, cls.public)
        image_package.keygen(cls.other_key, cls.other_public)
        cls.images = base / "images"
        cls.images.mkdir()
        for name, data in contents().items():
            (cls.images / name).write_bytes(data)
        cls.built = base / "package"
        cls.facts = base / "images.facts.json"
        image_fixture.write_facts(cls.images, cls.facts, image_fixture.android_key(), 1000)
        build(cls.images, cls.built, cls.key, facts=cls.facts)

    @classmethod
    def tearDownClass(cls):
        cls.shared.cleanup()

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.package = self.folder / "package"
        shutil.copytree(self.built, self.package)

    def manifest(self):
        return json.loads((self.package / "manifest.json").read_bytes())

    def resign(self, manifest):
        """A validly signed manifest with whatever a test put in it."""
        path = self.package / "manifest.json"
        path.write_text(json.dumps(manifest))
        image_package.sign(path, self.package / "manifest.json.sig", self.key)

    def rejects(self, pattern, **options):
        with self.assertRaisesRegex(image_package.PackageError, pattern):
            image_package.verify(self.package, self.public, **options)

    def stored_chunk(self, name="super.img", number=0):
        entry = next(f for f in self.manifest()["files"] if f["name"] == name)
        return self.package / "chunks" / (entry["chunks"][number]["compressedSha256"] + ".xz")

    def test_extracts_the_same_bytes(self):
        output = self.folder / "out"
        manifest = image_package.verify(self.package, self.public, extract=output)
        self.assertEqual({p.name: p.read_bytes() for p in output.iterdir()}, contents())
        self.assertEqual(manifest["version"], "test-1")

    def test_identity_matches_the_apps_instance_digest(self):
        listing = "".join(
            "%s\0%s\n" % (name, hashlib.sha256(data).hexdigest()) for name, data in sorted(contents().items()))
        self.assertEqual(self.manifest()["identity"], hashlib.sha256(listing.encode()).hexdigest())

    def test_image_names_match_the_app(self):
        def names(path, field):
            source = (ROOT / path).read_text()
            block = re.search(rf"let {field} = \[(.*?)\]", source, re.DOTALL)
            self.assertIsNotNone(block, field)
            return tuple(sorted(re.findall(r'"([^"]+)"', block[1])))

        self.assertEqual(names("Runtime/ImageStore/ImageFiles.swift", "names"), image_package.IMAGE_NAMES)
        # Updates keep the instance's data disks.
        system = tuple(name for name in image_package.IMAGE_NAMES if name != "userdata.img")
        self.assertEqual(names("Shared/PlayerCore/InstanceEngine.swift", "systemImages"), system)

    def test_zero_runs_and_repeats_are_not_stored_twice(self):
        files = {f["name"]: f for f in self.manifest()["files"]}
        chunks = files["super.img"]["chunks"]
        self.assertEqual([c.get("zero", False) for c in chunks], [False, True, True, True, False, False])
        self.assertEqual(chunks[0]["compressedSha256"], chunks[4]["compressedSha256"])
        self.assertTrue(all(c["zero"] for c in files["userdata.img"]["chunks"]))

    def test_building_twice_gives_the_same_manifest(self):
        again = self.folder / "again"
        build(self.images, again, self.key, facts=self.facts, jobs=1)
        self.assertEqual((again / "manifest.json").read_bytes(), (self.built / "manifest.json").read_bytes())

    def test_rejects_a_changed_manifest(self):
        path = self.package / "manifest.json"
        path.write_bytes(path.read_bytes().replace(b'"test-1"', b'"test-2"'))
        self.rejects("signature")

    def test_rejects_another_key(self):
        with self.assertRaisesRegex(image_package.PackageError, "signature"):
            image_package.verify(self.package, self.other_public)

    def test_checks_the_file_it_wrote(self):
        def bad_open(path, mode):
            file = open(path, mode)
            if "x" not in mode:
                return file
            disk = mock.MagicMock(wraps=file)
            disk.write.side_effect = lambda data: file.write(bytes(len(data)))
            return disk

        with mock.patch.object(image_package, "open", bad_open, create=True):
            self.rejects("does not match its SHA-256", extract=self.folder / "out")
        self.assertEqual(sorted(p.name for p in self.folder.iterdir()), ["package"])

    def test_flushes_every_image_before_the_folder_appears(self):
        output, flushed = self.folder / "out", []
        real = os.fsync

        def fsync(descriptor):
            flushed.append((os.fstat(descriptor).st_ino, output.exists()))
            real(descriptor)

        with mock.patch.object(image_package.os, "fsync", fsync):
            image_package.verify(self.package, self.public, extract=output)
        before = {inode for inode, published in flushed if not published}
        self.assertLessEqual({p.stat().st_ino for p in [output, *output.iterdir()]}, before)

    def test_names_a_bad_public_key(self):
        private = self.folder / "p384.pem"
        image_package.run_openssl(
            "openssl", ["ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", str(private)], "")
        other = self.folder / "p384.pub.pem"
        image_package.run_openssl("openssl", ["ec", "-in", str(private), "-pubout", "-out", str(other)], "")
        for key, pattern in ((self.folder / "none.pem", "Cannot read the public key"), (other, "P-256")):
            with self.subTest(pattern), self.assertRaisesRegex(image_package.PackageError, pattern):
                image_package.verify(self.package, key)

    def test_errors_say_what_to_do(self):
        self.rejects("Update Emulatte", app_version="0.0.9")
        self.rejects("choose another folder", extract=self.folder)
        self.stored_chunk().write_bytes(b"")
        self.rejects("download it again")
        self.stored_chunk().unlink()
        self.rejects("download it again")
        manifest = self.manifest()
        manifest["format"] = 2
        self.resign(manifest)
        self.rejects("Update Emulatte")
        path = self.package / "manifest.json"
        path.write_bytes(path.read_bytes() + b" ")
        self.rejects("again.*check that the key")

    def test_rejects_a_damaged_chunk(self):
        path = self.stored_chunk()
        path.write_bytes(path.read_bytes()[:-1] + b"?")
        self.rejects("damaged")

    def test_rejects_a_partial_chunk(self):
        path = self.stored_chunk()
        path.write_bytes(path.read_bytes()[:10])
        self.rejects("incomplete")

    def test_rejects_a_missing_chunk_and_leaves_no_output(self):
        self.stored_chunk("vendor_boot.img").unlink()
        self.rejects("Cannot read", extract=self.folder / "out")
        self.assertEqual(sorted(p.name for p in self.folder.iterdir()), ["package"])

    def test_rejects_a_chunk_that_inflates_past_its_size(self):
        manifest = self.manifest()
        chunk = manifest["files"][0]["chunks"][0]
        bomb = lzma.compress(bytes(1 << 24), format=lzma.FORMAT_XZ)
        # Small enough to pass the bound on compressed size, so only inflating it can tell.
        self.assertLessEqual(len(bomb), image_package.compressed_limit(chunk["size"]))
        chunk.update(compressedSize=len(bomb), compressedSha256=hashlib.sha256(bomb).hexdigest())
        (self.package / "chunks" / (chunk["compressedSha256"] + ".xz")).write_bytes(bomb)
        self.resign(manifest)
        self.rejects("size the manifest gives")

    def test_rejects_signed_manifests_that_are_unsafe(self):
        def change(edit):
            manifest = self.manifest()
            edit(manifest)
            return manifest

        cases = {
            "nine images": lambda m: m["files"][0].update(name="../boot.img"),
            "number of chunks": lambda m: m["files"][2]["chunks"].pop(),
            "chunk size": lambda m: m["files"][2]["chunks"][0].update(size=CHUNK + 1),
            "chunkSize": lambda m: m.update(chunkSize=1 << 40),
            "minimumReplaceableSequence": lambda m: m.update(minimumReplaceableSequence=2),
            "minimumReplaceableSequence must": lambda m: m.pop("minimumReplaceableSequence"),
            "android is missing": lambda m: m.pop("android"),
            "avbKeySha256": lambda m: m["android"].update(avbKeySha256="ABC"),
            "build fingerprint": lambda m: m["android"].update(fingerprint="a/b/c:17/T/1:user/release keys"),
            "fingerprint must": lambda m: m["android"].update(fingerprint="a/b/c:17/T/%s:user/k" % ("1" * 255)),
            "rollbackIndex": lambda m: m["android"].update(rollbackIndex=0),
            "securityPatch is": lambda m: m["android"].pop("securityPatch"),
            "vendor security patch": lambda m: m["android"]["securityPatch"].pop("vendor"),
            "boot security patch": lambda m: m["android"]["securityPatch"].update(boot="2026-13-05"),
            "SHA-256": lambda m: m["files"][2]["chunks"][0].update(compressedSha256="../../etc/passwd"),
            "identity": lambda m: m.update(identity="0" * 64),
            "format": lambda m: m.update(format=2),
            "sequence": lambda m: m.update(sequence=True),
            "printable": lambda m: m.update(version="\x1b[2J"),
            "too long": lambda m: m.update(minimumAppVersion="9" * 5000),
        }
        original = (self.package / "manifest.json").read_bytes()
        for pattern, edit in cases.items():
            with self.subTest(pattern):
                (self.package / "manifest.json").write_bytes(original)
                self.resign(change(edit))
                self.rejects(pattern)

    def sign_text(self, text):
        path = self.package / "manifest.json"
        path.write_bytes(text.encode())
        image_package.sign(path, self.package / "manifest.json.sig", self.key)

    def test_rejects_a_repeated_field_name(self):
        text = (self.package / "manifest.json").read_text()
        for field, repeated in (
            ('"sequence": 1', '"sequence": 9, "sequence": 1'),
            ('"sequence": 1', '"s\\u0065quence": 9, "sequence": 1'),
            ('"zero": true', '"zero": true, "zero": true'),
            ('"format": 1', '"format": 1, "later": {"a": [{"b": 1, "b": 1}]}'),
        ):
            with self.subTest(repeated):
                self.assertIn(field, text)
                self.sign_text(text.replace(field, repeated, 1))
                self.rejects("repeats the field name")

    def test_rejects_a_byte_order_mark(self):
        self.sign_text("\ufeff" + (self.package / "manifest.json").read_text())
        self.rejects("byte order mark")

    def test_build_signs_no_repeated_field_name(self):
        def check(pairs):
            self.assertEqual(len(pairs), len({name for name, _ in pairs}))
            return dict(pairs)

        json.loads((self.built / "manifest.json").read_bytes(), object_pairs_hook=check)
        text = (self.built / "manifest.json").read_text().replace('"sequence": 1', '"sequence": 9, "sequence": 1')
        output = self.folder / "out"
        with mock.patch.object(image_package.json, "dumps", return_value=text):
            with self.assertRaisesRegex(image_package.PackageError, "repeats the field name"):
                build(self.images, output, self.key, facts=self.facts)
        self.assertFalse(output.exists())

    def test_rejects_a_manifest_that_is_not_utf_8(self):
        path = self.package / "manifest.json"
        path.write_bytes(path.read_text().encode("utf-16"))
        image_package.sign(path, self.package / "manifest.json.sig", self.key)
        self.rejects("utf-8")

    def test_build_refuses_what_a_reader_would(self):
        for pattern, options in {
            "sequence": {"sequence": 2**53 + 1},
            "printable": {"version": "a\nb"},
            "chunk size": {"chunk_size": 0},
            "one job": {"jobs": -1},
        }.items():
            with self.subTest(pattern):
                settings = {"version": "v", "sequence": 1, "chunk_size": CHUNK, **options}
                with self.assertRaisesRegex(image_package.PackageError, pattern):
                    build(self.images, self.folder / "out", self.key, facts=self.facts, **settings)
                self.assertFalse((self.folder / "out").exists())

    def test_requires_a_new_enough_app(self):
        image_package.verify(self.package, self.public, app_version="0.1.0")
        image_package.verify(self.package, self.public, app_version="1.0")
        self.rejects("app version 0.1.0", app_version="0.0.9")

    def key_file(self, name, seed):
        path = self.folder / name
        path.write_bytes(image_fixture.android_key(seed))
        return path

    def test_says_what_android_it_carries(self):
        manifest = self.manifest()
        self.assertEqual(manifest["android"], json.loads(self.facts.read_text())["android"])
        self.assertEqual(manifest["android"]["rollbackIndex"], 1000)
        self.assertEqual(manifest["minimumReplaceableSequence"], 1)

    def test_another_android_key_is_refused_before_any_chunk(self):
        ours, other = self.key_file("a", b"release"), self.key_file("b", b"other")
        image_package.verify(self.package, self.public, avb_key=ours)
        shutil.rmtree(self.package / "chunks")
        self.rejects("The engine would refuse them", avb_key=other)
        with self.assertRaisesRegex(image_package.PackageError, "--avb-key is another one"):
            build(self.images, self.folder / "out", self.key, facts=self.facts, avb_key=other)
        build(self.images, self.folder / "out", self.key, facts=self.facts, avb_key=ours)

    def test_the_minimum_sequence_wins(self):
        image_package.verify(self.package, self.public, minimum_sequence=1)
        self.rejects("this app takes 2 or later", minimum_sequence=2)

    def test_the_engine_must_be_able_to_start_the_images(self):
        image_package.verify(self.package, self.public, minimum_rollback_index=1000)
        shutil.rmtree(self.package / "chunks")
        self.rejects("the engine would start only 1001 or later", minimum_rollback_index=1001)
        with self.assertRaises(SystemExit) as failure:
            image_package.main([
                "verify", str(self.package), "--public-key", str(self.public), "--minimum-rollback-index", "1001"])
        self.assertIn("1001 or later", str(failure.exception))

    def test_build_checks_the_facts_against_the_images(self):
        images, facts = self.folder / "images", self.folder / "facts.json"
        good = json.loads(self.facts.read_text())

        def refuses(pattern, change=lambda f: None, **options):
            changed = json.loads(json.dumps(good))
            change(changed)
            facts.write_text(json.dumps(changed))
            with self.subTest(pattern), self.assertRaisesRegex(image_package.PackageError, pattern):
                build(images, self.folder / "out", self.key, facts=facts, **options)
            self.assertFalse((self.folder / "out").exists())

        shutil.copytree(self.images, images)
        refuses("written for other images", lambda f: f.update(identity="0" * 64))
        refuses("signed with the Android key", lambda f: f["android"].update(avbKeySha256="0" * 64))
        refuses("has rollback index 1000", lambda f: f["android"].update(rollbackIndex=1001))
        refuses("not a facts file", lambda f: f.update(kind="other"))
        refuses("format is not 1", lambda f: f.update(format=2))
        refuses("unknown field later", lambda f: f["android"].update(later=1))
        refuses("unknown field odm", lambda f: f["android"]["securityPatch"].update(odm="2026-12-05"))
        refuses("rollbackIndex must be a number", lambda f: f["android"].update(rollbackIndex="1000"))
        refuses("--replaces-from", replaces_from=2)
        refuses("--replaces-from", replaces_from=0)
        (images / "vbmeta_system.img").write_bytes(image_fixture.vbmeta(image_fixture.android_key(), 999))
        refuses("vbmeta_system.img has rollback index 999")
        for data in (b"vbmeta", b"AVB0" + bytes(400)):
            (images / "vbmeta.img").write_bytes(data)
            refuses("not signed for verified boot")
        facts.unlink()
        with self.assertRaisesRegex(image_package.PackageError, "Cannot use the facts file"):
            build(images, self.folder / "out", self.key, facts=facts)

    def test_a_release_that_replaces_nothing(self):
        out = self.folder / "out"
        build(self.images, out, self.key, sequence=7, facts=self.facts, replaces_from=7)
        self.assertEqual(image_package.verify(out, self.public)["minimumReplaceableSequence"], 7)

    def test_refuses_an_older_package_than_the_installed_one(self):
        output = self.folder / "out"
        self.rejects("older than the installed 2", installed_sequence=2, extract=output)
        self.assertFalse(output.exists())
        image_package.verify(self.package, self.public, installed_sequence=1)
        with self.assertRaises(SystemExit) as failure:
            image_package.main([
                "verify", str(self.package), "--public-key", str(self.public), "--installed-sequence", "2"])
        self.assertIn("older", str(failure.exception))

    def test_build_refuses_sparse_super_even_with_matching_facts(self):
        images, facts = self.folder / "images", self.folder / "facts.json"
        shutil.copytree(self.images, images)
        (images / "super.img").write_bytes(bytes.fromhex("3aff26ed") + bytes(4096))
        image_fixture.write_facts(images, facts, image_fixture.android_key(), 1000)
        with self.assertRaisesRegex(image_package.PackageError, "super.img is Android sparse.*release.py"):
            build(images, self.folder / "out", self.key, facts=facts)
        self.assertFalse((self.folder / "out").exists())

    def test_build_refuses_bad_inputs(self):
        images = self.folder / "images"
        shutil.copytree(self.images, images)
        output = self.folder / "out"

        def refuses(pattern, key=self.key, target=output):
            with self.assertRaisesRegex(image_package.PackageError, pattern):
                build(images, target, key, facts=self.facts)

        refuses("already exists", target=self.package)
        (images / "boot.img").write_bytes(b"")
        refuses("empty")
        (images / "boot.img").unlink()
        os.symlink(self.images / "boot.img", images / "boot.img")
        refuses("regular file")
        (images / "boot.img").unlink()
        refuses("missing boot.img")
        self.assertFalse(output.exists())
        self.assertEqual(sorted(p.name for p in self.folder.iterdir()), ["images", "package"])

    def test_keygen_keeps_an_existing_key(self):
        before = self.key.read_bytes()
        with self.assertRaisesRegex(image_package.PackageError, "never overwritten"):
            image_package.keygen(self.key, self.folder / "new.pub")
        self.assertEqual(self.key.read_bytes(), before)
        self.assertEqual(self.key.stat().st_mode & 0o777, 0o600)

    def test_encrypted_keygen_and_rotation(self):
        key, public = self.folder / "new.pem", self.folder / "new.pub"
        password = self.folder / "password"
        password.write_text("test passphrase for encrypted key\n")
        with contextlib.redirect_stdout(io.StringIO()):
            image_package.main(["keygen", "--private", str(key), "--public", str(public),
                                "--passphrase-file", str(password)])
        self.assertTrue(key.read_bytes().startswith(b"-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        self.assertEqual(key.stat().st_mode & 0o777, 0o600)
        encoded = subprocess.check_output(["openssl", "asn1parse", "-in", str(key)], text=True)
        self.assertRegex(encoded, r"INTEGER +:0927C0")
        manifest = self.package / "manifest.json"
        signature = self.package / "manifest.json.sig"
        with self.assertRaisesRegex(image_package.PackageError, "Cannot read the signing key"):
            image_package.sign(manifest, signature, key)
        image_package.sign(manifest, signature, key, password)
        for pair in ((public, self.public), (self.public, public)):
            with contextlib.redirect_stdout(io.StringIO()):
                image_package.main(["verify", str(self.package), "--public-key", str(pair[0]),
                                    "--public-key", str(pair[1])])
        with self.assertRaisesRegex(image_package.PackageError, "signature"):
            image_package.verify(self.package, [self.public, self.other_public])
        with self.assertRaisesRegex(image_package.PackageError, "PEM public key"):
            image_package.verify(self.package, [public, key])

    @unittest.skipUnless(shutil.which("swift"), "Foundation needs Swift")
    def test_download_hosts_match_foundation(self):
        hosts = ("<h>", "a%", "h|x", "images.example.org", "a-b.test:443", "[2001:db8::1]:8443")
        urls = ["https://%s/manifest.json" % host for host in hosts]
        urls.extend(["HTTPS://images.example.org/manifest.json", "Https://images.example.org/manifest.json"])
        # ImageSource parses the address. Downloader also requires the exact lowercase scheme.
        swift = """
import Foundation
for text in CommandLine.arguments.dropFirst() {
    if let url = URL(string: text), url.host() != nil, url.lastPathComponent == "manifest.json",
       url.query == nil, url.fragment == nil, url.scheme == "https" {
        print(text)
    }
}
"""
        accepted = subprocess.check_output(["swift", "-", *urls], input=swift, text=True).splitlines()
        for url in urls:
            with self.subTest(url):
                if url in accepted:
                    image_package.check_manifest_url(url)
                else:
                    with self.assertRaises(image_package.PackageError):
                        image_package.check_manifest_url(url)

    def test_keygen_checks_the_rounds_on_disk(self):
        key, public = self.folder / "new.pem", self.folder / "new.pub"
        password = self.folder / "password"
        password.write_text("test passphrase for encrypted key\n")
        real = image_package.run_openssl

        def ignores_iterations(openssl, arguments, *args):
            if arguments[0] == "pkcs8":
                i = arguments.index("-iter")
                arguments = arguments[:i] + ["-iter", "2048"] + arguments[i + 2:]
            return real(openssl, arguments, *args)

        with mock.patch.object(image_package, "run_openssl", ignores_iterations):
            with self.assertRaisesRegex(image_package.PackageError, "600000 PBKDF2"):
                image_package.keygen(key, public, passphrase_file=password)
        self.assertFalse(key.exists() or public.exists())

    def test_passphrase_file_encoding_and_size(self):
        key, public = self.folder / "new.pem", self.folder / "new.pub"
        password = self.folder / "password"
        for line, error in ((b"\xef\xbb\xbf" + b"x" * 20, "byte order mark"),
                            (b"x" * 1023, "1022 UTF-8 bytes"), ("é".encode() * 512, "1022 UTF-8 bytes"),
                            (b"x" * 20 + b"\nextra", "one line")):
            password.write_bytes(line + b"\n")
            with self.assertRaisesRegex(image_package.PackageError, error):
                image_package.keygen(key, public, passphrase_file=password)
            self.assertFalse(key.exists() or public.exists())
        password.write_bytes(b"x" * 1022 + b"\n")
        image_package.keygen(key, public, passphrase_file=password)
        restored = subprocess.check_output(["openssl", "pkey", "-in", str(key), "-passin", "stdin", "-pubout"],
                                           input=password.read_bytes())
        self.assertEqual(restored, public.read_bytes())

    def test_failed_public_write_leaves_no_private_key(self):
        key = self.folder / "new.pem"
        for public in (self.folder / "missing/new.pub", key):
            with self.assertRaises(OSError):
                image_package.keygen(key, public)
            self.assertFalse(key.exists() or public.exists())

    def test_short_and_windows_passphrases_are_refused(self):
        key, public = self.folder / "new.pem", self.folder / "new.pub"
        password = self.folder / "password"
        for line, error in (("a", "20 characters"), ("é" * 19, "20 characters"), ("x" * 20 + "\r", "carriage")):
            password.write_bytes((line + "\n").encode())
            with self.assertRaisesRegex(image_package.PackageError, error):
                image_package.keygen(key, public, passphrase_file=password)
            self.assertFalse(key.exists() or public.exists())

    def test_broken_plist_has_a_readable_error(self):
        plist = self.folder / "Info.plist"
        plist.write_bytes(b'<?xml version="1.0"?><plist><dict>')
        with self.assertRaisesRegex(SystemExit, "Cannot read the app plist"):
            image_package.main(["fits", str(self.package / "manifest.json"), "--info-plist", str(plist),
                                "--app-version", "0.1.0", "--minimum-sequence", "1",
                                "--minimum-rollback-index", "0", "--avb-digest", "0" * 64])

    def test_repeated_chunks_must_have_consistent_sizes(self):
        manifest = self.manifest()
        chunks = next(f for f in manifest["files"] if f["name"] == "super.img")["chunks"]
        chunks[4]["compressedSize"] -= 1
        with self.assertRaisesRegex(image_package.PackageError, "different sizes"):
            image_package.validate(manifest)
        chunks[4]["compressedSize"] += 1
        chunks[-1].update(compressedSha256=chunks[0]["compressedSha256"], compressedSize=chunks[0]["compressedSize"])
        with self.assertRaisesRegex(image_package.PackageError, "different sizes"):
            image_package.validate(manifest)

    def test_empty_passphrase_creates_no_files(self):
        password = self.folder / "password"
        password.write_text("\n")
        key, public = self.folder / "new.pem", self.folder / "new.pub"
        with self.assertRaisesRegex(image_package.PackageError, "empty"):
            image_package.keygen(key, public, passphrase_file=password)
        self.assertFalse(key.exists() or public.exists())

    def test_command_line(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            image_package.main(["verify", str(self.package), "--public-key", str(self.public)])
        self.assertIn("all nine images match", output.getvalue())
        with self.assertRaises(SystemExit) as failure:
            image_package.main(["verify", str(self.package), "--public-key", str(self.other_public)])
        self.assertIn("signature", str(failure.exception))


if __name__ == "__main__":
    unittest.main()
