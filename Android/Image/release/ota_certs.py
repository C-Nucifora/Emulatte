"""Follow Android 17's ReplaceOtaKeys for the player's two update trust stores."""

from io import BytesIO
import stat
from pathlib import PurePosixPath
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import compare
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


def verify_signed(archive, expected, directory):
    """Check both rewritten ZIPs against the public files, never the signer's rewritten metadata."""
    verified = {}
    for entry in stores(archive):
        path = entry.filename
        public = {str(keys.SIGNING_ALIAS / name): (directory / name).read_bytes() for name in expected[path]}
        try:
            data = archive.read(entry)
            with ZipFile(BytesIO(data)) as nested:
                members = nested.infolist()
                if (len(members) != len(public) or set(nested.namelist()) != public.keys()
                        or not all(regular(member) for member in members)):
                    raise ValueError(f"unexpected certificate names in {path}")
                for member in members:
                    if not member.file_size or nested.read(member) != public[member.filename]:
                        raise ValueError(f"wrong public certificate in {path}")
        except (BadZipFile, EOFError, RuntimeError, ZlibError):
            raise ValueError(f"cannot read update certificates in {path}") from None
        verified[path] = data
    return verified


def verify_images(verified, fs, ramdisk):
    """Compare the actual image contents with the signed target files."""
    system = fs / "system" / RAMDISK
    copies = [(path, link) for path, link in compare.entries(fs) if path.name == "otacerts.zip"]
    if copies != [(system, False)] or system.read_bytes() != verified[SYSTEM]:
        raise ValueError("system image does not carry the signed otacerts.zip")
    recovery = [(name, data) for name, data in ramdisk if PurePosixPath(name).name == "otacerts.zip"]
    if recovery != [(RAMDISK, verified[RECOVERY])]:
        raise ValueError("vendor ramdisk does not carry the signed otacerts.zip")
