"""Give a folder of made-up images what image-package.py reads from real ones.

Writes the four vbmeta images, a facts file and the Android public key. Nothing
is signed. The Swift tests run this file too.

Usage: image_fixture.py IMAGE_DIR FACTS_FILE [ROLLBACK_INDEX]
"""

import hashlib
import json
import struct
import sys
from pathlib import Path

VBMETA = ("vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")


def android_key(seed=b"release", bits=2048):
    """The arithmetic of an RSA key, which is all such a file carries. Nobody has a private half."""
    size = bits // 8
    number = b"".join(hashlib.sha256(seed + bytes([n])).digest() for n in range(size // 32))
    modulus = int.from_bytes(number, "big") | 1 << bits - 1 | 1
    return b"".join([
        struct.pack(">II", bits, -pow(modulus, -1, 1 << 32) % (1 << 32)), modulus.to_bytes(size, "big"),
        pow(2, 2 * bits, modulus).to_bytes(size, "big")])


def vbmeta(key, index):
    """A vbmeta header that names a key, after 64 bytes in place of a hash and signature."""
    header = bytearray(256)
    header[:4] = b"AVB0"
    struct.pack_into(">QQI", header, 12, 64, 576, 1)
    struct.pack_into(">QQ", header, 64, 8, len(key))
    struct.pack_into(">Q", header, 112, index)
    return bytes(header) + bytes(64) + bytes(8) + key + bytes(100)


def identity(images):
    listing = "".join(
        "%s\0%s\n" % (p.name, hashlib.sha256(p.read_bytes()).hexdigest()) for p in sorted(images.glob("*.img")))
    return hashlib.sha256(listing.encode()).hexdigest()


def write_facts(images, path, key, index):
    path.write_text(json.dumps({
        "kind": "emulatte-image-facts", "format": 1, "identity": identity(images),
        "android": {
            "avbKeySha256": hashlib.sha256(key).hexdigest(),
            "fingerprint": "emulatte/aosp_player_cf_arm64/player_arm64:17/TEST/%d:user/release-keys" % index,
            "rollbackIndex": index,
            "securityPatch": {"system": "2026-12-05", "vendor": "2026-12-05", "boot": "2026-11-05"},
        },
    }))


def prepare(images, facts, index=1000):
    for name in VBMETA:
        (images / name).write_bytes(vbmeta(android_key(), index))
    write_facts(images, facts, android_key(), index)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), Path(sys.argv[2]), *map(int, sys.argv[3:]))
