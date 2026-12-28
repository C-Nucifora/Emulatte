"""Account for the two Linux kernels and U-Boot in the pinned Android virtualisation APEX."""

import hashlib
import json
import stat
from zipfile import ZipFile

import compare
import engine
import remix

APEX = compare.VIRTUALIZATION + ".apex"
MODULE_VERSION = 372899999
KERNEL = "etc/fs/microdroid_kernel"
SYSTEM = "etc/fs/microdroid.img"
CRASH = "system/etc/microdroid_crashdump_kernel"
LOADER = "etc/u-boot.bin"

# Android CI multiple.intoto.jsonl subjects for the builds in Docs/Licences.md.
# The Microdroid Image hash excludes the verified boot data Android appends.
BINARIES = {
    KERNEL: ("6.12.77-android16-6-g6302a0abb9ea-ab15373265",
             "538cc3aa7b77117d15bf127846b7ee7da8893cf4db94ac84f66d9c7664105dc8"),
    CRASH: ("6.12.63-android16-6-g9d9c7472ef9e-ab14882719",
            "045ecd68cd1e3272464621d3d95d72ffb76323a0ebf2a51fdf39909ea43dc5ec"),
    LOADER: ("2025.01-g9d63f7b17f69-ab16106771",
             "0c667c876f822bc6effbec47d6b10489b8654f45364402450077134614095080"),
}


def member(zipfile, name):
    if zipfile.namelist().count(name) != 1:
        raise ValueError(f"expected one {name} in {zipfile.filename}")
    entry = zipfile.getinfo(name)
    if stat.S_ISLNK(entry.external_attr >> 16) or not entry.file_size:
        raise ValueError(f"empty file or symlink: {name}")
    return zipfile.read(entry)


def microdroid_image(data, release_key):
    """Check the signed size and digest before excluding the footer from the comparison."""
    meta = engine.behind_footer(data)
    if len(meta) < 256:
        raise ValueError("missing Microdroid verified boot data")
    footer = data[-64:]
    size, offset, length = (engine.be(footer, start, 8) for start in (12, 20, 28))
    if not 0 < size <= offset or offset + length > len(data) - 64:
        raise ValueError("invalid Microdroid footer bounds")
    # The pinned target files carry a separate key. The release signing tool
    # signs the kernel with the APEX key.
    if release_key is None:
        start = 256 + engine.be(meta, 12, 8) + engine.be(meta, 64, 8)
        try:
            release_key = engine.part(meta, start, engine.be(meta, 72, 8))
        except IndexError as error:
            raise ValueError("invalid Microdroid key location") from error
    signed = engine.vbmeta("microdroid_kernel", meta, release_key)
    boots = [item for item in signed["descriptors"] if item["kind"] == "hash" and item["name"] == "boot"]
    if len(signed["bytes"]) != length or len(boots) != 1 or boots[0]["size"] != size or boots[0]["hash"] != "sha256":
        raise ValueError("expected one matching Microdroid boot descriptor")
    image = data[:size]
    if hashlib.sha256(boots[0]["salt"] + image).digest() != boots[0]["digest"]:
        raise ValueError("Microdroid kernel differs from its signed digest")
    return image


def inventory(root, expected):
    """Reject a link in place of any expected path, including a parent directory."""
    found = set()
    for path, link in compare.entries(root):
        name = path.relative_to(root).as_posix()
        if name in expected or "kernel" in path.name or path.name.startswith("u-boot"):
            if link or name not in expected:
                raise ValueError(f"unexpected virtualisation file or symlink: {name}")
            found.add(name)
    if found != expected:
        raise ValueError(f"missing virtualisation files: {sorted(expected - found)}")


def binary(name, path, release_key):
    version, expected = BINARIES[name]
    data = path.read_bytes()
    payload = microdroid_image(data, release_key) if name == KERNEL else data
    digest = hashlib.sha256(payload).hexdigest()
    if digest != expected or version.encode() not in payload:
        raise ValueError(f"{name} differs from Android CI build {version}")
    return dict(version=version, bytes=len(payload), sha256=digest,
                fileBytes=len(data), fileSha256=hashlib.sha256(data).hexdigest())


def inspect(apex, root, *, stock):
    with ZipFile(apex) as contents:
        names = contents.namelist()
        if len(set(names)) != len(names):
            raise ValueError(f"duplicate APEX entry in {apex}")
        key = member(contents, "apex_pubkey")
    info = json.loads(compare.out("deapexer", "info", apex))
    if (not isinstance(info, dict) or info.get("name") != compare.VIRTUALIZATION
            or str(info.get("version")) != str(MODULE_VERSION)):
        raise ValueError(f"unexpected virtualisation module in {apex}")
    compare.out("deapexer", "--debugfs_path", "ota/bin/debugfs_static", "--fsckerofs_path",
                "ota/bin/fsck.erofs", "extract", apex, root)
    inventory(root, {KERNEL, LOADER, SYSTEM})
    inner = root.with_name(root.name + "-system")
    compare.out("fsck.erofs", f"--extract={inner}", root / SYSTEM)
    inventory(inner, {CRASH})
    return dict(apexSha256=remix.sha256(apex), binaries={
        KERNEL: binary(KERNEL, root / KERNEL, None if stock else key),
        LOADER: binary(LOADER, root / LOADER, None),
        f"{SYSTEM}!/{CRASH}": binary(CRASH, inner / CRASH, None),
    })


def check(archive, work):
    """Compare both copies independently to the same three upstream files."""
    stock = work / "original.apex"
    with ZipFile(archive) as target:
        stock.write_bytes(member(target, "SYSTEM/apex/" + APEX))
    system = work / "system"
    compare.out("fsck.erofs", f"--extract={system}", work / "lp/system_a.img")
    installed = system / "system/apex" / APEX
    matches = [(path, link) for path, link in compare.entries(system) if path.name == APEX]
    if matches != [(installed, False)]:
        raise ValueError(f"expected one installed system/apex/{APEX}")
    return dict(name=compare.VIRTUALIZATION, version=MODULE_VERSION,
                original=inspect(stock, work / "virt-original", stock=True),
                installed=inspect(installed, work / "virt-installed", stock=False))
