#!/usr/bin/env python3
"""Check the Android Verified Boot public key that a release carries.

Prints the SHA-256 of the file. The engine logs the same digest, and Android
reports it as ro.boot.vbmeta.public_key_digest.

Usage: avb-key.py FILE       a key as release.py or avbtool extract_public_key writes it
       avb-key.py --app APP  the key inside a signed app
"""

import hashlib
import os
import plistlib
import stat
import sys
from pathlib import Path

# BundledRuntime.avbKey in the app reads this path. A test keeps the two equal.
BUNDLED = "Resources/Emulatte.avbpubkey"
# Key::parse in the engine takes these sizes and no other file length.
SIZES = (2048, 4096, 8192)
VBMETA_HEADER = 256


class KeyProblem(Exception):
    pass


def digest(data, name):
    """The SHA-256 of a well-formed key.

    The file holds the size in bits, a number for Montgomery multiplication, the
    modulus n and another such number. The engine checks only the size. The two
    numbers follow from n, so checking them also finds a damaged file.
    """
    if data.startswith(b"-----BEGIN"):
        raise KeyProblem(
            "%s is a PEM file. Pass the .avbpubkey file that release.py writes. "
            "If this is a private key, it should not be on this Mac." % name)
    bits = int.from_bytes(data[:4], "big")
    if bits not in SIZES or len(data) != 8 + bits // 4:
        raise KeyProblem(
            "%s is not a public key that avbtool extract_public_key wrote for RSA with %s bits." % (
                name, ", ".join(map(str, SIZES[:-1])) + " or %d" % SIZES[-1]))
    size = bits // 8
    modulus = int.from_bytes(data[8:8 + size], "big")
    if (modulus.bit_length() != bits or modulus % 2 == 0
            or int.from_bytes(data[4:8], "big") != -pow(modulus, -1, 1 << 32) % (1 << 32)
            or int.from_bytes(data[8 + size:], "big") != pow(2, 2 * bits, modulus)):
        raise KeyProblem("%s is damaged. Its numbers don't belong together. Copy it again." % name)
    return hashlib.sha256(data).hexdigest()


def read(path, name):
    try:
        with open(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
            if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                raise KeyProblem("%s is not a regular file." % name)
            # One byte more than the largest key shows that a file is too long.
            return source.read(8 + SIZES[-1] // 4 + 1)
    except OSError as error:
        raise KeyProblem("Cannot read %s: %s" % (name, error.strerror)) from error


def file_digest(path):
    return digest(read(path, str(path)), str(path))


def app_digest(app):
    """The digest of the key in an app, if the app's signature covers the file.

    codesign --verify proves that CodeResources is the signed list and that the
    files match it. It doesn't say that one file is on the list.
    """
    name = "Contents/" + BUNDLED
    if not os.path.lexists(app / name):
        raise KeyProblem(
            "The app has no Android public key at %s. It would take any key from its saved settings, "
            "so this can't be a release. Run package.sh with --avb-key." % name)
    data = read(app / name, name)
    result = digest(data, name)
    try:
        sealed = plistlib.loads((app / "Contents/_CodeSignature/CodeResources").read_bytes())["files2"].get(BUNDLED)
    except (OSError, plistlib.InvalidFileException, ValueError, KeyError, AttributeError, TypeError) as error:
        raise KeyProblem("Cannot read the list of files that the app's signature covers.") from error
    if not isinstance(sealed, dict) or sealed.get("optional") or sealed.get("hash2") != hashlib.sha256(data).digest():
        raise KeyProblem("The app's signature does not cover %s. Run package.sh again." % name)
    return result


def signer(vbmeta):
    """The digest of the key a vbmeta image says it is signed with, and its rollback index."""
    def number(at):
        return int.from_bytes(header[at:at + 8], "big")

    try:
        with open(vbmeta, "rb") as image:
            header = image.read(VBMETA_HEADER)
            if len(header) != VBMETA_HEADER or header[:4] != b"AVB0" or header[28:32] == bytes(4):
                raise KeyProblem("%s is not signed for verified boot." % vbmeta.name)
            image.seek(VBMETA_HEADER + min(number(12) + number(64), 1 << 40))
            key = image.read(min(number(72), 8 + SIZES[-1] // 4 + 1))
    except OSError as error:
        raise KeyProblem("Cannot read %s: %s" % (vbmeta.name, error.strerror)) from error
    return digest(key, "The key in " + vbmeta.name), number(112)


def main(arguments):
    if len(arguments) == 1 and not arguments[0].startswith("-"):
        result = file_digest(Path(arguments[0]))
    elif len(arguments) == 2 and arguments[0] == "--app":
        result = app_digest(Path(arguments[1]))
    else:
        sys.exit(__doc__[__doc__.index("Usage"):].rstrip())
    print(result)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except KeyProblem as problem:
        sys.exit(str(problem))
