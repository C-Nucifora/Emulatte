"""Follow Android 17's ReplaceOtaKeys for the player's two update trust stores."""

import stat
from pathlib import PurePosixPath

import keys

LIST = "META/otakeys.txt"
SYSTEM = "SYSTEM/etc/security/otacerts.zip"
RAMDISK = "system/etc/security/otacerts.zip"
RECOVERY = "VENDOR_BOOT/RAMDISK/" + RAMDISK
DEFAULT = "build/make/target/product/security/testkey"
SUFFIX = ".x509.pem"


def regular(entry):
    return (entry.filename == entry.orig_filename and not entry.is_dir()
            and stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFREG))


def stores(archive):
    # The signer only rewrites stores already present in the target files.
    copies = [e for e in archive.infolist() if PurePosixPath(e.filename).name == "otacerts.zip"]
    for path in (SYSTEM, RECOVERY):
        entries = [e for e in copies if e.filename == path]
        if len(entries) != 1 or not regular(entries[0]) or not entries[0].file_size:
            raise ValueError(f"expected one nonempty regular {path}")
    if len(copies) != 2:
        raise ValueError("unexpected additional otacerts.zip")
    return copies


def plan(archive, info):
    """Read the input before the signer can rewrite default_system_dev_certificate."""
    stores(archive)
    entries = [e for e in archive.infolist() if e.filename == LIST]
    if len(entries) != 1 or not regular(entries[0]):
        raise ValueError(f"expected one regular {LIST}")
    certificates, _ = keys.table()

    def mapped(name, field):
        if name not in certificates:
            raise ValueError(f"{field} has no replacement certificate")
        return certificates[name] + SUFFIX

    names = archive.read(entries[0]).decode().split()
    if any(not name.endswith(SUFFIX) for name in names):
        raise ValueError(f"{LIST} entries must end in {SUFFIX}")
    base = [mapped(name.removesuffix(SUFFIX), LIST) for name in names]
    if not base:
        field = "default_system_dev_certificate"
        base = [mapped(info.get(field, DEFAULT), field)]

    result = {}
    for path, field in ((SYSTEM, "extra_ota_keys"), (RECOVERY, "extra_recovery_keys")):
        members = base + [mapped(name, field) for name in info.get(field, "").split()]
        if len(set(members)) != len(members):
            raise ValueError(f"duplicate certificate in {LIST} or {field}")
        result[path] = members
    return result
