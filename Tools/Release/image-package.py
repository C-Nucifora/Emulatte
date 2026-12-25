#!/usr/bin/env python3
"""Build and check the signed download that carries the nine Android images.

The format is described in image-package.md. Needs Python 3.9 or later and an
openssl command for signatures. The one in macOS is enough.

    image-package.py keygen --private image-key.pem --public image-key.pub.pem
    image-package.py build IMAGE_DIR PACKAGE_DIR --key image-key.pem --avb-key IMAGE_DIR.avbpubkey \
        --version 2026.12.1 --sequence 1
    image-package.py verify PACKAGE_DIR --public-key image-key.pub.pem [--extract IMAGE_DIR]
"""

import argparse
import codecs
import collections
import hashlib
import importlib.util
import json
import lzma
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

FORMAT = 1
KIND = "emulatte-android-image"
# RuntimeConfiguration.imageNames in the app. A test keeps the two lists equal.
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
MAX_SEQUENCE = 2**53
DECODER_MEMORY = 128 << 20
# DER header of a P-256 public key, the one kind CryptoKit's P256 type reads.
P256_PUBLIC_KEY = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
HEX = re.compile(r"[0-9a-f]{64}")
VERSION = re.compile(r"[0-9]+(\.[0-9]+){0,3}")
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


def check_signer(images, wanted):
    """Fail unless the images say that this key signed them. release.py checks the signatures."""
    try:
        found = avb.signer_digest(images / "vbmeta.img")
    except avb.KeyProblem as error:
        raise PackageError(str(error)) from error
    if found != wanted:
        raise PackageError(
            "vbmeta.img is signed with the Android key %s, but --avb-key is %s. "
            "Pass the .avbpubkey file from the same release.py run." % (found, wanted))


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

def run_openssl(openssl, arguments, what):
    try:
        result = subprocess.run(
            [openssl, *arguments], stdin=subprocess.DEVNULL, capture_output=True, check=False)
    except OSError as error:
        raise PackageError("Cannot run %s: %s" % (openssl, error)) from error
    if result.returncode != 0:
        detail = result.stderr.decode(errors="replace").strip().splitlines()
        raise PackageError("%s%s" % (what, " (%s)" % detail[-1] if detail else ""))
    return result.stdout


def passphrase(path):
    # An explicit empty passphrase stops openssl asking for one on the terminal.
    return ["-passin", "file:%s" % path if path else "pass:"]


def keygen(private, public, openssl="openssl"):
    private, public = Path(private), Path(public)
    for path in (private, public):
        if os.path.lexists(path):
            raise PackageError("%s already exists. A signing key is never overwritten." % path)
    pem = run_openssl(openssl, ["ecparam", "-name", "prime256v1", "-genkey", "-noout"], "Could not make a key.")
    with os.fdopen(os.open(private, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as output:
        output.write(pem)
    public_pem = run_openssl(openssl, ["ec", "-in", str(private), "-pubout"], "Could not read the key.")
    with open(public, "xb") as output:
        output.write(public_pem)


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


def check_signature(data, signature, public_key, openssl="openssl"):
    der = run_openssl(
        openssl, ["ec", "-pubin", "-in", str(public_key), "-pubout", "-outform", "DER"],
        "Cannot read the public key %s." % public_key)
    if not der.startswith(P256_PUBLIC_KEY):
        raise PackageError("The public key must be an ECDSA P-256 key, the kind keygen makes.")
    with tempfile.TemporaryDirectory() as folder:
        # Verify the bytes we are about to parse, not the file a second time.
        message, detached = Path(folder, "manifest"), Path(folder, "signature")
        message.write_bytes(data)
        detached.write_bytes(signature)
        run_openssl(
            openssl, ["dgst", "-sha256", "-verify", str(public_key), "-signature", str(detached), str(message)],
            "The manifest signature does not match this public key. Download manifest.json and manifest.json.sig again, "
            "and check that the key belongs to this package.")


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


def build(images, output, key, version, sequence, minimum_app_version,
          chunk_size=DEFAULT_CHUNK, jobs=None, passphrase_file=None, openssl="openssl", avb_key=None):
    images, output = Path(images), Path(output)
    jobs = jobs or os.cpu_count() or 1
    # Look before compressing for minutes. validate() holds the same rules.
    version_tuple(minimum_app_version)
    if not valid_version(version):
        raise PackageError("The image version must be 1 to 64 printable characters.")
    if not 1 <= sequence <= MAX_SEQUENCE:
        raise PackageError("The sequence number starts at 1 and goes up with each image, to at most %d." % MAX_SEQUENCE)
    if not 0 < chunk_size <= MAX_CHUNK:
        raise PackageError("The chunk size must be from 1 to %d bytes." % MAX_CHUNK)
    if jobs < 1:
        raise PackageError("Use at least one job.")
    if os.path.lexists(output):
        raise PackageError("%s already exists. Move it away or choose another folder." % output)
    missing = [name for name in IMAGE_NAMES if not (images / name).is_file()]
    if missing:
        raise PackageError("%s is missing %s." % (images, ", ".join(missing)))
    android_key = avb_digest(avb_key) if avb_key else None
    if android_key:
        check_signer(images, android_key)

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
            "architecture": "arm64",
            "identity": identity(files),
            "minimumAppVersion": minimum_app_version,
            "compression": "xz",
            "chunkSize": chunk_size,
            "files": files,
        }
        if android_key:
            manifest["avbKeySha256"] = android_key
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
    integer(manifest.get("sequence"), 1, MAX_SEQUENCE, "sequence")
    version_tuple(manifest.get("minimumAppVersion"))
    chunk_size = integer(manifest.get("chunkSize"), 1, MAX_CHUNK, "chunkSize")
    files = manifest.get("files")
    require(isinstance(files, list) and all(isinstance(f, dict) for f in files), "files is not a list")
    # Names come only from our own list, so a manifest can't choose a path.
    require(sorted(str(f.get("name")) for f in files) == list(IMAGE_NAMES), "files must be the nine images")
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
    require(manifest.get("identity") == identity(files), "identity does not match the files")
    if "avbKeySha256" in manifest:
        hex_digest(manifest["avbKeySha256"], "avbKeySha256")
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
    check_signature(data, signature, public_key, openssl)
    return validate(parse(data))


def verify(package, public_key, extract=None, app_version=None, openssl="openssl", installed_sequence=None,
           avb_key=None):
    package = Path(package)
    manifest = load(package, public_key, openssl)
    # An old package keeps its valid signature, so only the sequence shows that it is old.
    if installed_sequence is not None and manifest["sequence"] < installed_sequence:
        raise PackageError("This package has sequence %d, older than the installed %d. Download the newest package." % (
            manifest["sequence"], installed_sequence))
    if app_version and version_tuple(app_version) < version_tuple(manifest["minimumAppVersion"]):
        raise PackageError("These images need app version %s or later. Update Emulatte first." % manifest["minimumAppVersion"])
    if avb_key:
        # Before any chunk, so that nobody fetches gigabytes the engine would refuse.
        wanted, found = avb_digest(avb_key), manifest.get("avbKeySha256")
        if found is None:
            raise PackageError("This package does not name the Android key that signed its images. Build it again with --avb-key.")
        if found != wanted:
            raise PackageError(
                "The images are signed with the Android key %s, but this app has %s. The engine would refuse them. "
                "Get the package and the app from the same release." % (found, wanted))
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


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--openssl", default="openssl", help="openssl program (default: from PATH)")
    commands = parser.add_subparsers(dest="command", required=True)
    make_key = commands.add_parser("keygen", help="make a signing key pair")
    make_key.add_argument("--private", required=True)
    make_key.add_argument("--public", required=True)
    pack = commands.add_parser("build", help="pack and sign a folder of images")
    pack.add_argument("images")
    pack.add_argument("output")
    pack.add_argument("--key", required=True)
    pack.add_argument(
        "--avb-key", help="the .avbpubkey file that release.py wrote with these images. Needed for a release")
    pack.add_argument("--passphrase-file", help="passphrase of an encrypted key")
    pack.add_argument("--version", required=True, help="name of this image build")
    pack.add_argument("--sequence", type=int, required=True, help="higher for every newer image")
    pack.add_argument("--min-app-version", default=None, help="default: VERSION in the version file")
    pack.add_argument("--chunk-mib", type=int, default=DEFAULT_CHUNK >> 20)
    pack.add_argument("--jobs", type=int, help="compressors to run at once (default: every CPU)")
    check = commands.add_parser("verify", help="check a package, and optionally unpack it")
    check.add_argument("package")
    check.add_argument("--public-key", required=True)
    check.add_argument("--extract", help="write the images into this new folder")
    check.add_argument("--app-version", help="fail if this app version is too old")
    check.add_argument("--avb-key", help="fail if another Android key than this public one signed the images")
    check.add_argument("--installed-sequence", type=int, help="fail if the package is older than this sequence")
    args = parser.parse_args(arguments)
    try:
        if args.command == "keygen":
            keygen(args.private, args.public, args.openssl)
            print("Wrote %s and %s. Back up the private key and keep it off the web host." % (args.private, args.public))
        elif args.command == "build":
            manifest = build(
                args.images, args.output, args.key, args.version, args.sequence,
                args.min_app_version or release_version(), args.chunk_mib << 20, args.jobs,
                args.passphrase_file, args.openssl, args.avb_key)
            packed = {c["compressedSha256"]: c["compressedSize"]
                      for f in manifest["files"] for c in f["chunks"] if not c.get("zero")}
            print("Wrote %s: identity %s, %d bytes of images in %d chunk files, %d bytes compressed" % (
                args.output, manifest["identity"], sum(f["size"] for f in manifest["files"]),
                len(packed), sum(packed.values())))
            if args.avb_key:
                print("Signed for the Android key %s" % manifest["avbKeySha256"])
            else:
                print("This package names no Android key. Pass --avb-key for a release.")
        else:
            manifest = verify(
                args.package, args.public_key, args.extract, args.app_version, args.openssl, args.installed_sequence,
                args.avb_key)
            print("Signature, chunks and all nine images match. Version %s, sequence %d, identity %s" % (
                manifest["version"], manifest["sequence"], manifest["identity"]))
    except (PackageError, OSError) as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
