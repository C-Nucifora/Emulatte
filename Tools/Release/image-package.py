#!/usr/bin/env python3
"""Build and check the signed download that carries the nine Android images.

The format is described in image-package.md. Needs Python 3.9 or later and an
openssl command for signatures. See keys.md for tested versions.

    image-package.py keygen --private image-key.pem --public image-key.pub.pem
    image-package.py build IMAGE_DIR PACKAGE_DIR --key image-key.pem --facts IMAGE_DIR.facts.json \
        --version 2026.12.1 --sequence 1 --replaces-from 1
    image-package.py verify PACKAGE_DIR --public-key image-key.pub.pem [--extract IMAGE_DIR]
"""

import argparse
import codecs
import collections
import hashlib
import importlib.util
import ipaddress
import json
import lzma
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import urlsplit
from xml.parsers.expat import ExpatError

FORMAT = 1
KIND = "emulatte-android-image"
FACTS_KIND = "emulatte-image-facts"
# The app checks these names in Manifest and the system disks in InstanceEngine.
IMAGE_NAMES = (
    "boot.img", "init_boot.img", "super.img", "userdata.img", "vbmeta.img",
    "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img", "vendor_boot.img",
)
DEFAULT_CHUNK = 64 << 20
# Bounds a downloader can rely on before it allocates anything.
MAX_CHUNK = 256 << 20
MAX_IMAGE = 1 << 40
MAX_MANIFEST = 16 << 20
MAX_SIGNATURE = 1024
# Leave space for a newline and a terminator in OpenSSL's 1024-byte input buffer.
MAX_PASSPHRASE_BYTES = 1022
PBKDF2_ROUNDS = 600_000
MAX_SEQUENCE = 2**53
MAX_FACTS = 64 << 10
DECODER_MEMORY = 128 << 20
# DER header of a P-256 public key, the one kind CryptoKit's P256 type reads.
P256_PUBLIC_KEY = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
HEX = re.compile(r"[0-9a-f]{64}")
VERSION = re.compile(r"[0-9]+(\.[0-9]+){0,3}")
# brand/product/device:release/id/incremental:type/tags, in ASCII without spaces.
FINGERPRINT = re.compile(r"P/P/P:P/P/P:P/P".replace("P", "[!-.0-9;-~]+"))
MAX_FINGERPRINT = 255
PATCH = re.compile(r"[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])")
PATCHES = ("system", "vendor", "boot")
VBMETA = ("vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")
WRONG = "The signed package itself is wrong, so downloading it again won't help. Tell whoever published it."


class PackageError(Exception):
    pass


def load_avb_key():
    spec = importlib.util.spec_from_file_location("avb_key", Path(__file__).resolve().parent / "avb-key.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


avb = load_avb_key()


def avb_digest(path):
    try:
        return avb.file_digest(path)
    except avb.KeyProblem as error:
        raise PackageError(str(error)) from error


def read_facts(path):
    """The facts file that the release image flow writes beside the images."""
    path = Path(path)
    try:
        facts = parse(read_bounded(path, MAX_FACTS))
        require(isinstance(facts, dict) and facts.get("kind") == FACTS_KIND, "it is not a facts file")
        require(facts.get("format") == FORMAT, "its format is not %d" % FORMAT)
        hex_digest(facts.get("identity"), "identity")
        check_android(facts.get("android"))
        # A field this tool doesn't know would get lost on the way to the app.
        known = {"avbKeySha256", "fingerprint", "rollbackIndex", "securityPatch"}
        unknown = sorted(set(facts["android"]) - known) + sorted(set(facts["android"]["securityPatch"]) - set(PATCHES))
        require(not unknown, "it has the unknown field %s" % ", ".join(unknown))
    except PackageError as error:
        problem = str(error).replace("Bad manifest: ", "").replace(" " + WRONG, "")
        raise PackageError("Cannot use the facts file %s: %s Write it again for these images." % (path.name, problem)) from error
    return facts


def check_images(images, android):
    """Compare the facts with what the images say. release.py and compare.py check the rest."""
    for name in VBMETA:
        try:
            key, index = avb.signer(images / name)
        except avb.KeyProblem as error:
            raise PackageError(str(error)) from error
        # vbmeta.img names the keys of the other three.
        if name == "vbmeta.img" and key != android["avbKeySha256"]:
            raise PackageError("vbmeta.img is signed with the Android key %s, but the facts file says %s." % (
                key, android["avbKeySha256"]))
        if index != android["rollbackIndex"]:
            raise PackageError("%s has rollback index %d, but the facts file says %d." % (
                name, index, android["rollbackIndex"]))


def compressed_limit(size):
    """More than xz ever needs for size bytes."""
    return size + size // 64 + 4096


def identity(files):
    """The same digest InstanceStore records, so the app can spot an image set it has."""
    listing = "".join("%s\0%s\n" % (f["name"], f["sha256"]) for f in sorted(files, key=lambda f: f["name"]))
    return hashlib.sha256(listing.encode()).hexdigest()


def version_tuple(text):
    if not isinstance(text, str) or not VERSION.fullmatch(text):
        raise PackageError("%r is not a version number like 1.2.3" % (text,))
    try:
        parts = [int(part) for part in text.split(".")]
    except ValueError as error:  # Python refuses to convert thousands of digits.
        raise PackageError("A version number is too long: %s" % error) from error
    return tuple(parts + [0] * (4 - len(parts)))


def valid_version(text):
    """People see this text, so it can't carry control characters."""
    return isinstance(text, str) and 1 <= len(text) <= 64 and text.isprintable()


# Signatures

def run_openssl(openssl, arguments, what, data=None):
    try:
        result = subprocess.run(
            [openssl, *arguments], input=data, stdin=subprocess.DEVNULL if data is None else None,
            capture_output=True, check=False)
    except OSError as error:
        raise PackageError("Cannot run %s: %s" % (openssl, error)) from error
    if result.returncode != 0:
        detail = result.stderr.decode(errors="replace").strip().splitlines()
        raise PackageError("%s%s" % (what, " (%s)" % detail[-1] if detail else ""))
    return result.stdout


def passphrase(path):
    # An explicit empty passphrase stops openssl asking for one on the terminal.
    return ["-passin", "file:%s" % path if path else "pass:"]


def check_encryption(private, openssl):
    # The first integer in PBKDF2 parameters is the iteration count, after the salt.
    fields = run_openssl(openssl, ["asn1parse", "-in", str(private)], "Cannot inspect the encrypted key.")
    _, marker, parameters = fields.partition(b":PBKDF2")
    rounds = re.search(rb"prim:\s+INTEGER\s+:([0-9a-fA-F]+)\s*$", parameters, re.MULTILINE)
    if not marker or not rounds or int(rounds[1], 16) != PBKDF2_ROUNDS:
        raise PackageError("The encrypted key must use %d PBKDF2 rounds." % PBKDF2_ROUNDS)


def keygen(private, public, openssl="openssl", passphrase_file=None):
    private, public = Path(private), Path(public)
    for path in (private, public):
        if os.path.lexists(path):
            raise PackageError("%s already exists. A signing key is never overwritten." % path)
    if passphrase_file is not None:
        with open(passphrase_file, "rb") as source:
            line = source.read(MAX_PASSPHRASE_BYTES + 2).removesuffix(b"\n")
        if line.startswith(codecs.BOM_UTF8):
            raise PackageError("Save the passphrase as UTF-8 without a byte order mark.")
        if len(line) > MAX_PASSPHRASE_BYTES:
            raise PackageError("The passphrase must be at most %d UTF-8 bytes." % MAX_PASSPHRASE_BYTES)
        if b"\n" in line:
            raise PackageError("Use just one line in the passphrase file.")
        if not line:
            raise PackageError("The signing key passphrase is empty.")
        if b"\r" in line:
            raise PackageError("Remove the carriage return from the passphrase file. Use Unix line endings.")
        try:
            password = line.decode("utf-8")
        except UnicodeDecodeError:
            raise PackageError("Use a UTF-8 passphrase file.") from None
        if "\0" in password or len(password) < 20:
            raise PackageError("Use at least 20 characters without null bytes for the passphrase.")
    pem = run_openssl(openssl, ["ecparam", "-name", "prime256v1", "-genkey", "-noout"],
                      "Could not make a key.")
    if passphrase_file is not None:
        # Send the plaintext key through a pipe. Only encrypted PKCS#8 reaches disk.
        pem = run_openssl(
            openssl, ["pkcs8", "-topk8", "-v2", "aes-256-cbc", "-iter", str(PBKDF2_ROUNDS),
                      "-passout", "file:%s" % passphrase_file], "Could not encrypt the key.", pem)
        if not pem.startswith(b"-----BEGIN ENCRYPTED PRIVATE KEY-----"):
            raise PackageError("OpenSSL did not encrypt the key.")
    public_pem = run_openssl(
        openssl, ["ec", *passphrase(passphrase_file), "-pubout"], "Could not read the key.", pem)
    created = []
    try:
        for path, contents in ((private, pem), (public, public_pem)):
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            created.append(path)
            with os.fdopen(fd, "wb") as output:
                output.write(contents)
            if path == private and passphrase_file is not None:
                check_encryption(private, openssl)
    except BaseException:
        for path in created:
            path.unlink(missing_ok=True)
        raise


def sign(manifest, signature, key, passphrase_file=None, openssl="openssl"):
    der = run_openssl(
        openssl, ["ec", "-in", str(key), *passphrase(passphrase_file), "-pubout", "-outform", "DER"],
        "Cannot read the signing key. Check --key and --passphrase-file.")
    if not der.startswith(P256_PUBLIC_KEY):
        raise PackageError("The signing key must be an ECDSA P-256 key. Make one with keygen.")
    run_openssl(
        openssl, ["dgst", "-sha256", "-sign", str(key), *passphrase(passphrase_file),
                  "-out", str(signature), str(manifest)],
        "Could not sign the manifest.")


def public_keys(paths):
    if isinstance(paths, (str, os.PathLike)):
        paths = [paths]
    try:
        return [Path(path).read_text(encoding="ascii") for path in paths]
    except (OSError, UnicodeError) as error:
        raise PackageError("Cannot read the public key: %s" % error) from error


def check_signature(data, signature, keys, openssl="openssl"):
    if not keys:
        raise PackageError("Pass at least one --public-key for image downloads.")
    # Like ImageSource, reject a broken pin even if another one matches.
    with tempfile.TemporaryDirectory() as folder:
        message, detached = Path(folder, "manifest"), Path(folder, "signature")
        message.write_bytes(data)
        detached.write_bytes(signature)
        paths = []
        cleaned, digests = [], []
        for index, pem in enumerate(keys):
            key = Path(folder, "public-%d.pem" % index)
            # Never copy extra PEM blocks or a private key into the app.
            if not isinstance(pem, str) or not re.fullmatch(
                    r"-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+-----END PUBLIC KEY-----\n?", pem):
                raise PackageError("Expected a single PEM public key.")
            der = run_openssl(
                openssl, ["ec", "-pubin", "-pubout", "-outform", "DER"],
                "Cannot read the public key.", pem.encode("ascii"))
            if not der.startswith(P256_PUBLIC_KEY):
                raise PackageError("The public key must be an ECDSA P-256 key, the kind keygen makes.")
            canonical = run_openssl(openssl, ["ec", "-pubin", "-inform", "DER", "-pubout"],
                                    "Cannot encode the public key.", der)
            key.write_bytes(canonical)
            cleaned.append(canonical.decode("ascii"))
            digests.append(hashlib.sha256(der).hexdigest())
            paths.append(key)
        for key in paths:
            try:
                run_openssl(
                    openssl, ["dgst", "-sha256", "-verify", str(key), "-signature", str(detached), str(message)],
                    "Cannot verify the manifest.")
                return cleaned, digests
            except PackageError as error:
                failure = error
        raise PackageError(
            "The manifest signature does not match any public key. Download manifest.json and manifest.json.sig "
            "again, and check that the key belongs to this package.") from failure


# Building

def open_image(path):
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError as error:
        raise PackageError("Cannot open %s. It must be a regular file: %s" % (path.name, error)) from error
    source = os.fdopen(descriptor, "rb")
    info = os.fstat(source.fileno())
    if not stat.S_ISREG(info.st_mode) or info.st_size == 0:
        source.close()
        raise PackageError("%s is empty or is not a regular file." % path.name)
    return source, info


def store_chunk(block, chunks):
    """Compress one block into chunks/ and describe it."""
    if block.count(0) == len(block):
        return {"size": len(block), "zero": True}
    packed = lzma.compress(block, format=lzma.FORMAT_XZ, preset=6)
    digest = hashlib.sha256(packed).hexdigest()
    handle, partial = tempfile.mkstemp(dir=chunks)
    with os.fdopen(handle, "wb") as output:
        output.write(packed)
    os.chmod(partial, 0o644)
    os.replace(partial, chunks / (digest + ".xz"))
    return {"size": len(block), "compressedSize": len(packed), "compressedSha256": digest}


def pack_image(path, chunks, chunk_size, pool, jobs):
    source, before = open_image(path)
    whole, size, results, pending = hashlib.sha256(), 0, [], collections.deque()
    with source:
        if path.name == "super.img" and source.peek(4).startswith(bytes.fromhex("3aff26ed")):
            raise PackageError("super.img is Android sparse. Rebuild with Android/Image/release/release.py "
                               "and use its raw images and matching facts file.")
        while True:
            block = source.read(chunk_size)
            if not block:
                break
            whole.update(block)
            size += len(block)
            pending.append(pool.submit(store_chunk, block, chunks))
            # One block per worker in memory, however large the image is.
            if len(pending) >= jobs:
                results.append(pending.popleft().result())
        results.extend(future.result() for future in pending)
        after = os.fstat(source.fileno())
    if (size, after.st_size, after.st_mtime_ns) != (before.st_size, before.st_size, before.st_mtime_ns):
        raise PackageError("%s changed while it was read." % path.name)
    return {"name": path.name, "size": size, "sha256": whole.hexdigest(), "chunks": results}


def build(images, output, key, version, sequence, minimum_app_version, facts, replaces_from,
          chunk_size=DEFAULT_CHUNK, jobs=None, passphrase_file=None, openssl="openssl", avb_key=None):
    images, output = Path(images), Path(output)
    jobs = jobs or os.cpu_count() or 1
    # Look before compressing for minutes. validate() holds the same rules.
    version_tuple(minimum_app_version)
    if not valid_version(version):
        raise PackageError("The image version must be 1 to 64 printable characters.")
    if not 1 <= sequence <= MAX_SEQUENCE:
        raise PackageError("The sequence number starts at 1 and goes up with each image, to at most %d." % MAX_SEQUENCE)
    if not 1 <= replaces_from <= sequence:
        raise PackageError(
            "--replaces-from must be from 1 to the package's own sequence. Use its own sequence if it replaces nothing in place.")
    if not 0 < chunk_size <= MAX_CHUNK:
        raise PackageError("The chunk size must be from 1 to %d bytes." % MAX_CHUNK)
    if jobs < 1:
        raise PackageError("Use at least one job.")
    if os.path.lexists(output):
        raise PackageError("%s already exists. Move it away or choose another folder." % output)
    missing = [name for name in IMAGE_NAMES if not (images / name).is_file()]
    if missing:
        raise PackageError("%s is missing %s." % (images, ", ".join(missing)))
    facts = read_facts(facts)
    android = facts["android"]
    if avb_key and avb_digest(avb_key) != android["avbKeySha256"]:
        raise PackageError(
            "The images are signed with the Android key %s, and --avb-key is another one. "
            "The app that carries that key would refuse them." % android["avbKeySha256"])
    check_images(images, android)

    output.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".image-package.", dir=output.parent))
    try:
        staging.chmod(0o755)
        chunks = staging / "chunks"
        chunks.mkdir()
        with ThreadPoolExecutor(jobs) as pool:
            files = [pack_image(images / name, chunks, chunk_size, pool, jobs) for name in IMAGE_NAMES]
        manifest = {
            "format": FORMAT,
            "kind": KIND,
            "version": version,
            "sequence": sequence,
            "minimumReplaceableSequence": replaces_from,
            "android": android,
            "architecture": "arm64",
            "identity": identity(files),
            "minimumAppVersion": minimum_app_version,
            "compression": "xz",
            "chunkSize": chunk_size,
            "files": files,
        }
        if manifest["identity"] != facts["identity"]:
            raise PackageError("The facts file was written for other images. Write it again for these.")
        path = staging / "manifest.json"
        path.write_bytes((json.dumps(manifest, indent=1, sort_keys=True) + "\n").encode())
        if path.stat().st_size > MAX_MANIFEST:
            raise PackageError("The manifest is too large. Use bigger chunks.")
        # Sign only bytes that a reader accepts.
        validate(parse(path.read_bytes()))
        sign(path, staging / "manifest.json.sig", key, passphrase_file, openssl)
        os.rename(staging, output)
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    return manifest


# Checking

def read_bounded(path, limit):
    try:
        with open(path, "rb") as source:
            data = source.read(limit + 1)
    except OSError as error:
        raise PackageError("Cannot read %s. If it is missing, download it again: %s" % (path.name, error)) from error
    if len(data) > limit:
        raise PackageError("%s is larger than %d bytes. Download it again." % (path.name, limit))
    return data


def require(condition, message):
    if not condition:
        raise PackageError("Bad manifest: %s. %s" % (message, WRONG))


def integer(value, low, high, name):
    require(type(value) is int and low <= value <= high, "%s must be a number from %d to %d" % (name, low, high))
    return value


def hex_digest(value, name):
    require(isinstance(value, str) and HEX.fullmatch(value) is not None, "%s must be a SHA-256" % name)


def check_android(android):
    """What a release says about its Android system."""
    require(isinstance(android, dict), "android is missing")
    hex_digest(android.get("avbKeySha256"), "avbKeySha256")
    fingerprint = android.get("fingerprint")
    require(isinstance(fingerprint, str) and len(fingerprint) <= MAX_FINGERPRINT
            and FINGERPRINT.fullmatch(fingerprint) is not None, "fingerprint must be an Android build fingerprint")
    integer(android.get("rollbackIndex"), 1, MAX_SEQUENCE, "rollbackIndex")
    patches = android.get("securityPatch")
    require(isinstance(patches, dict), "securityPatch is missing")
    for name in PATCHES:
        value = patches.get(name)
        require(isinstance(value, str) and PATCH.fullmatch(value) is not None,
                "the %s security patch must be a date like 2026-12-05" % name)


def validate(manifest):
    """Everything a downloader must check before it uses a field."""
    require(isinstance(manifest, dict), "it is not an object")
    require(manifest.get("kind") == KIND, "it is not an Emulatte image package")
    if manifest.get("format") != FORMAT:
        raise PackageError("This package has format %r and only format %d is supported. Update Emulatte." % (
            manifest.get("format"), FORMAT))
    require(manifest.get("architecture") == "arm64", "the images are not for arm64")
    require(manifest.get("compression") == "xz", "the compression is not xz")
    require(valid_version(manifest.get("version")), "version must be 1 to 64 printable characters")
    sequence = integer(manifest.get("sequence"), 1, MAX_SEQUENCE, "sequence")
    integer(manifest.get("minimumReplaceableSequence"), 1, sequence, "minimumReplaceableSequence")
    check_android(manifest.get("android"))
    version_tuple(manifest.get("minimumAppVersion"))
    chunk_size = integer(manifest.get("chunkSize"), 1, MAX_CHUNK, "chunkSize")
    files = manifest.get("files")
    require(isinstance(files, list) and all(isinstance(f, dict) for f in files), "files is not a list")
    # Names come only from our own list, so a manifest can't choose a path.
    require(sorted(str(f.get("name")) for f in files) == list(IMAGE_NAMES), "files must be the nine images")
    sizes = {}
    for entry in files:
        name = entry["name"]
        size = integer(entry.get("size"), 1, MAX_IMAGE, name + " size")
        hex_digest(entry.get("sha256"), name + " sha256")
        chunks = entry.get("chunks")
        require(isinstance(chunks, list) and len(chunks) == (size + chunk_size - 1) // chunk_size,
                name + " has the wrong number of chunks")
        for number, chunk in enumerate(chunks):
            require(isinstance(chunk, dict), name + " has a chunk that is not an object")
            expected = min(chunk_size, size - number * chunk_size)
            integer(chunk.get("size"), expected, expected, name + " chunk size")
            if "zero" in chunk:
                require(chunk["zero"] is True, name + " has a bad zero flag")
                continue
            integer(chunk.get("compressedSize"), 1, compressed_limit(expected), name + " compressedSize")
            hex_digest(chunk.get("compressedSha256"), name + " compressedSha256")
            pair = (expected, chunk["compressedSize"])
            require(sizes.setdefault(chunk["compressedSha256"], pair) == pair,
                    "the same chunk has different sizes")
    require(manifest.get("identity") == identity(files), "identity does not match the files")
    return manifest


def read_chunk(package, chunk):
    """The raw bytes of one chunk, checked against the manifest."""
    if chunk.get("zero"):
        return bytes(chunk["size"])
    name = chunk["compressedSha256"] + ".xz"
    packed = read_bounded(package / "chunks" / name, chunk["compressedSize"])
    if len(packed) != chunk["compressedSize"] or hashlib.sha256(packed).hexdigest() != chunk["compressedSha256"]:
        raise PackageError("Chunk %s is damaged or incomplete. Delete it and download it again." % name)
    decoder = lzma.LZMADecompressor(format=lzma.FORMAT_XZ, memlimit=DECODER_MEMORY)
    try:
        # Never inflate past the declared size.
        block = decoder.decompress(packed, max_length=chunk["size"] + 1)
    except lzma.LZMAError as error:
        raise PackageError("Chunk %s does not decompress: %s. %s" % (name, error, WRONG)) from error
    if len(block) != chunk["size"] or not decoder.eof or decoder.unused_data:
        raise PackageError("Chunk %s does not have the size the manifest gives. %s" % (name, WRONG))
    return block


def flush(file):
    """A power cut after the rename must not leave a finished folder with unfinished files."""
    file.flush()
    os.fsync(file.fileno())


def flush_folder(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def unique_names(pairs):
    """An object's fields. Readers disagree on which of two equal names counts."""
    fields = {}
    for name, value in pairs:
        if name in fields:
            raise ValueError("it repeats the field name %r" % name)
        fields[name] = value
    return fields


def parse(data):
    try:
        if data.startswith(codecs.BOM_UTF8):
            raise ValueError("it starts with a byte order mark")
        # json.loads also takes UTF-16 and UTF-32, which the format doesn't allow.
        return json.loads(data.decode("utf-8"), object_pairs_hook=unique_names)
    except (ValueError, RecursionError) as error:
        raise PackageError("Bad manifest: %s. %s" % (error, WRONG)) from error


def load(package, public_key, openssl="openssl"):
    package = Path(package)
    data = read_bounded(package / "manifest.json", MAX_MANIFEST)
    signature = read_bounded(package / "manifest.json.sig", MAX_SIGNATURE)
    check_signature(data, signature, public_keys(public_key), openssl)
    return validate(parse(data))


def check_app(manifest, app_version=None, avb_digest=None, minimum_sequence=1, minimum_rollback_index=0):
    """Fail if an app with these settings would refuse the release that a manifest describes."""
    if app_version and version_tuple(app_version) < version_tuple(manifest["minimumAppVersion"]):
        raise PackageError("These images need app version %s or later. Update Emulatte first." % manifest["minimumAppVersion"])
    if manifest["sequence"] < minimum_sequence:
        raise PackageError("This package has sequence %d, and this app takes %d or later. Download the newest package." % (
            manifest["sequence"], minimum_sequence))
    index = manifest["android"]["rollbackIndex"]
    if index < minimum_rollback_index:
        raise PackageError("This package has rollback index %d, and the engine would start only %d or later. Download the newest package." % (
            index, minimum_rollback_index))
    found = manifest["android"]["avbKeySha256"]
    if avb_digest and found != avb_digest:
        raise PackageError(
            "The images are signed with the Android key %s, but this app has %s. The engine would refuse them. "
            "Get the package and the app from the same release." % (found, avb_digest))


def verify(package, public_key, extract=None, app_version=None, openssl="openssl", installed_sequence=None,
           avb_key=None, minimum_sequence=1, minimum_rollback_index=0):
    package = Path(package)
    manifest = load(package, public_key, openssl)
    # An old package keeps its valid signature, so only the sequence shows that it is old.
    if installed_sequence is not None and manifest["sequence"] < installed_sequence:
        raise PackageError("This package has sequence %d, older than the installed %d. Download the newest package." % (
            manifest["sequence"], installed_sequence))
    # Before any chunk, so that nobody fetches gigabytes the engine would refuse.
    check_app(manifest, app_version, avb_digest(avb_key) if avb_key else None, minimum_sequence, minimum_rollback_index)
    staging = None
    if extract:
        extract = Path(extract)
        if os.path.lexists(extract):
            raise PackageError("%s already exists. Move it away or choose another folder." % extract)
        extract.parent.mkdir(parents=True, exist_ok=True)
        staging = Path(tempfile.mkdtemp(prefix=".image-package.", dir=extract.parent))
    try:
        for entry in manifest["files"]:
            whole = hashlib.sha256()
            output = open(staging / entry["name"], "xb+") if staging else None
            try:
                for chunk in entry["chunks"]:
                    block = read_chunk(package, chunk)
                    if not output:
                        whole.update(block)
                    elif chunk.get("zero"):
                        output.seek(len(block), os.SEEK_CUR)  # leaves a hole
                    else:
                        output.write(block)
                if output:
                    output.truncate(entry["size"])
                    flush(output)
                    # Hash the file itself, since that is what gets published.
                    output.seek(0)
                    for block in iter(lambda: output.read(1 << 20), b""):
                        whole.update(block)
            finally:
                if output:
                    output.close()
            if whole.hexdigest() != entry["sha256"]:
                raise PackageError(
                    "%s does not match its SHA-256. Try again. If that fails too, the disk or the package is bad." % entry["name"])
        if staging:
            staging.chmod(0o755)
            flush_folder(staging)
            os.rename(staging, extract)
            flush_folder(extract.parent)
    finally:
        if staging:
            shutil.rmtree(staging, ignore_errors=True)
    return manifest


def release_version():
    text = (Path(__file__).resolve().parent / "version").read_text(encoding="utf-8")
    return re.search(r"^VERSION=(\S+)$", text, re.MULTILINE)[1]


def check_manifest_url(url):
    try:
        parts = urlsplit(url) if isinstance(url, str) else None
        if not (parts and url.startswith("https://") and parts.scheme == "https" and parts.hostname
                and parts.path.endswith("/manifest.json")
                and "?" not in url and "#" not in url and url.isprintable()
                and not any(char.isspace() for char in url)):
            raise ValueError
        # Check the whole authority. urlsplit accepts stray text after a closing bracket.
        host = re.fullmatch(r"([A-Za-z0-9.-]+|\[[A-Fa-f0-9:.]+\])(?::[0-9]+)?", parts.netloc)
        if not host:
            raise ValueError
        if host[1].startswith("["):
            ipaddress.IPv6Address(host[1][1:-1])
        _ = parts.port
    except ValueError:
        raise PackageError("Pass an HTTPS --manifest-url with a valid host and a path ending in /manifest.json "
                           "without a query or fragment.") from None


def check_download(args):
    path = Path(args.manifest)
    data = read_bounded(path, MAX_MANIFEST)
    signature = read_bounded(path.with_name(path.name + ".sig"), MAX_SIGNATURE)
    plist = Path(args.info_plist)
    try:
        info = plistlib.loads(plist.read_bytes())
    except (plistlib.InvalidFileException, ExpatError, ValueError, TypeError, OverflowError) as error:
        raise PackageError("Cannot read the app plist.") from error
    if not isinstance(info, dict):
        raise PackageError("Expected a dictionary in the app plist.")
    if args.manifest_url is not None or args.public_key:
        if not args.manifest_url or not args.public_key:
            raise PackageError("Pass --manifest-url and --public-key together.")
        info["EmulatteImageManifestURL"] = args.manifest_url
        info["EmulatteImagePublicKeys"] = public_keys(args.public_key)
    url = info.get("EmulatteImageManifestURL")
    keys = info.get("EmulatteImagePublicKeys")
    check_manifest_url(url)
    version = info.get("CFBundleShortVersionString")
    if not isinstance(version, str) or not version or version != args.app_version:
        raise PackageError("CFBundleShortVersionString must be text matching --app-version.")
    if not isinstance(keys, list):
        raise PackageError("Pass at least one --public-key for image downloads.")
    cleaned, digests = check_signature(data, signature, keys, args.openssl)
    settings = ["Manifest URL " + url] + ["Download key SHA-256 " + digest for digest in digests]
    if not args.public_key and keys != cleaned:
        raise PackageError("The app contains a noncanonical public key. Repackage it.")
    if args.require_record or args.expected_manifest_url is not None or args.public_key_digest:
        if not args.expected_manifest_url or not args.public_key_digest:
            raise PackageError("Pass --expected-manifest-url and each --public-key-digest from the release record.\n"
                               + "\n".join(settings))
        if url != args.expected_manifest_url or sorted(digests) != sorted(args.public_key_digest):
            raise PackageError("The download settings differ from the release record.\n" + "\n".join(settings))
    manifest = validate(parse(data))
    check_app(manifest, args.app_version, args.avb_digest, args.minimum_sequence, args.minimum_rollback_index)
    if args.public_key:
        info["EmulatteImagePublicKeys"] = cleaned
        plist.write_bytes(plistlib.dumps(info))
    return manifest, settings


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--openssl", default="openssl", help="openssl program (default: from PATH)")
    commands = parser.add_subparsers(dest="command", required=True)
    make_key = commands.add_parser("keygen", help="make a signing key pair")
    make_key.add_argument("--private", required=True)
    make_key.add_argument("--public", required=True)
    make_key.add_argument("--passphrase-file", help="encrypt the new private key using this passphrase file")
    pack = commands.add_parser("build", help="pack and sign a folder of images")
    pack.add_argument("images")
    pack.add_argument("output")
    pack.add_argument("--key", required=True)
    pack.add_argument("--facts", required=True, help="the .facts.json file that belongs to these images")
    pack.add_argument(
        "--replaces-from", type=int, required=True,
        help="lowest installed sequence that this release can replace in place. Its own sequence means none")
    pack.add_argument("--avb-key", help="fail unless this Android public key, from the app, signed the images")
    pack.add_argument("--passphrase-file", help="passphrase of an encrypted key")
    pack.add_argument("--version", required=True, help="name of this image build")
    pack.add_argument("--sequence", type=int, required=True, help="higher for every newer image")
    pack.add_argument("--min-app-version", default=None, help="default: VERSION in the version file")
    pack.add_argument("--chunk-mib", type=int, default=DEFAULT_CHUNK >> 20)
    pack.add_argument("--jobs", type=int, help="compressors to run at once (default: every CPU)")
    check = commands.add_parser("verify", help="check a package, and optionally unpack it")
    check.add_argument("package")
    check.add_argument("--public-key", required=True, action="append", help="trusted PEM file, repeat for rotation")
    check.add_argument("--extract", help="write the images into this new folder")
    check.add_argument("--app-version", help="fail if this app version is too old")
    check.add_argument("--avb-key", help="fail if another Android key than this public one signed the images")
    check.add_argument("--minimum-sequence", type=int, default=1, help="lowest sequence the app takes")
    check.add_argument("--minimum-rollback-index", type=int, default=0, help="lowest rollback index the app's engine starts")
    check.add_argument("--installed-sequence", type=int, help="fail if the package is older than this sequence")
    fits = commands.add_parser("fits", help="check that an app would take the release in a manifest you made")
    fits.add_argument("manifest", help="manifest.json with manifest.json.sig beside it")
    fits.add_argument("--info-plist", required=True, help="read the download settings from this app plist")
    fits.add_argument("--manifest-url", help="write this HTTPS URL and the public keys to the staged plist")
    fits.add_argument("--public-key", action="append", help="trusted PEM file, repeat for rotation")
    fits.add_argument("--require-record", action="store_true", help="require recorded download settings")
    fits.add_argument("--expected-manifest-url", help="recorded HTTPS address")
    fits.add_argument("--public-key-digest", action="append", help="recorded SHA-256 of each DER public key")
    fits.add_argument("--app-version", required=True)
    fits.add_argument("--avb-digest", required=True, help="SHA-256 of the Android public key in the app")
    fits.add_argument("--minimum-sequence", type=int, required=True)
    fits.add_argument("--minimum-rollback-index", type=int, required=True)
    args = parser.parse_args(arguments)
    try:
        if args.command == "keygen":
            keygen(args.private, args.public, args.openssl, args.passphrase_file)
            print("Wrote %s and %s. Back up the private key and keep it off the web host." % (args.private, args.public))
        elif args.command == "build":
            manifest = build(
                args.images, args.output, args.key, args.version, args.sequence,
                args.min_app_version or release_version(), args.facts, args.replaces_from, args.chunk_mib << 20,
                args.jobs, args.passphrase_file, args.openssl, args.avb_key)
            packed = {c["compressedSha256"]: c["compressedSize"]
                      for f in manifest["files"] for c in f["chunks"] if not c.get("zero")}
            print("Wrote %s: identity %s, %d bytes of images in %d chunk files, %d bytes compressed" % (
                args.output, manifest["identity"], sum(f["size"] for f in manifest["files"]),
                len(packed), sum(packed.values())))
            lowest = manifest["minimumReplaceableSequence"]
            print("Android key %s. %s" % (
                manifest["android"]["avbKeySha256"],
                "Replaces sequence %d and later in place" % lowest if lowest < manifest["sequence"]
                else "Replaces nothing in place"))
        elif args.command == "fits":
            manifest, settings = check_download(args)
            print("the app takes image sequence %d with rollback index %d" % (
                manifest["sequence"], manifest["android"]["rollbackIndex"]))
            print("\n".join(settings))
        else:
            manifest = verify(
                args.package, args.public_key, args.extract, args.app_version, args.openssl, args.installed_sequence,
                args.avb_key, args.minimum_sequence, args.minimum_rollback_index)
            print("Signature, chunks and all nine images match. Version %s, sequence %d, identity %s" % (
                manifest["version"], manifest["sequence"], manifest["identity"]))
    except (PackageError, OSError) as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
