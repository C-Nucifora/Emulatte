"""Read the kernel and ramdisks of a verified Android release."""

import gzip
from pathlib import Path, PurePosixPath
from struct import unpack_from
import subprocess
import zlib

import compare

NEWC = (b"070701", b"070702")


def ramdisk(data: bytes):
    """Yield regular files from Android newc archives, including Microdroid initrds."""
    if data.endswith(b"#BOOTCONFIG\n"):
        # Linux counts the NUL padding in the size and additive checksum.
        if len(data) < 20:
            raise ValueError("truncated bootconfig footer")
        size, checksum = unpack_from("<II", data, -20)
        start = len(data) - 20 - size
        if not size or start <= 0:
            raise ValueError("invalid bootconfig size")
        config = data[start:-20].rstrip(b"\0")
        if b"\0" in config or sum(config) & 0xffffffff != checksum:
            raise ValueError("invalid bootconfig padding or checksum")
        data = data[:start]

    if data.startswith((b"\x02\x21\x4c\x18", b"\x04\x22\x4d\x18")):
        data = subprocess.run(["lz4", "-dc"], input=data, check=True, capture_output=True).stdout
    elif data.startswith(b"\x1f\x8b"):
        try:
            data = gzip.decompress(data)
        except (gzip.BadGzipFile, EOFError, zlib.error) as error:
            raise ValueError("invalid gzip ramdisk") from error
    if not data.startswith(NEWC):
        raise ValueError("expected a newc ramdisk")
    # A complete mkbootfs archive ends in a 110-byte header and the trailer name.
    trailer = data.rfind(b"TRAILER!!!\0")
    if trailer < 110 or not data.startswith(NEWC, trailer - 110) or any(data[trailer + 11:]):
        raise ValueError("missing ramdisk trailer")

    seen = set()
    for name, contents in compare.cpio(data, strict=True):
        if name == "TRAILER!!!":
            continue
        path = PurePosixPath(name)
        if not path.parts or path.is_absolute() or ".." in path.parts or path in seen:
            raise ValueError(f"invalid or duplicate ramdisk path: {name}")
        seen.add(path)
        yield str(path), contents


def aligned(size, page):
    return (size + page - 1) // page * page


def boot_sizes(image):
    """Read the v4 section sizes before trusting unpack_bootimg's output."""
    with image.open("rb") as source:
        head = source.read(1584)
    if len(head) != 1584 or head[:8] != b"ANDROID!":
        raise ValueError(f"invalid boot header in {image.name}")
    kernel, disk, header, version = unpack_from("<II4xI16xI", head, 8)
    signature, = unpack_from("<I", head, 1580)
    if version != 4 or header != len(head):
        raise ValueError(f"expected a v4 boot header in {image.name}")
    if (image.stem == "boot" and not kernel) or (image.stem == "init_boot" and (kernel or not disk)):
        raise ValueError(f"unexpected kernel or ramdisk size in {image.name}")
    if sum(aligned(n, 4096) for n in (header, kernel, disk, signature)) > image.stat().st_size:
        raise ValueError(f"truncated {image.name}")
    return {"kernel": kernel, "ramdisk": disk}


def vendor_sizes(image):
    """The table numbers the extracted fragments, even when stored out of order."""
    with image.open("rb") as source:
        head = source.read(2128)
        if len(head) != 2128 or head[:8] != b"VNDRBOOT":
            raise ValueError("invalid vendor boot header")
        version, page, disk = unpack_from("<II8xI", head, 8)
        header, dtb, table, count, entry, config = unpack_from("<II8xIIII", head, 2096)
        if version != 4 or header != len(head) or page not in (2048, 4096, 8192, 16384):
            raise ValueError("expected a v4 vendor boot header")
        if not count or entry != 108 or table != count * entry:
            raise ValueError("invalid vendor ramdisk table")
        at = sum(aligned(n, page) for n in (header, disk, dtb))
        if at + aligned(table, page) + aligned(config, page) > image.stat().st_size:
            raise ValueError("truncated vendor_boot.img")
        source.seek(at)
        spans = []
        for _ in range(count):
            size, offset = unpack_from("<II", source.read(entry))
            spans.append((offset, size))

    end = 0
    for offset, size in sorted(spans):
        if not size or offset != end:
            raise ValueError("empty, overlapping or missing vendor ramdisk fragment")
        end += size
    if end != disk:
        raise ValueError("vendor ramdisk fragments do not cover the declared size")
    return {f"vendor_ramdisk{i:02}": size for i, (_, size) in enumerate(spans)}


def files(folder: Path, work: Path):
    """Yield display paths and bytes for each copy, including every vendor fragment."""
    parts = {name: boot_sizes(folder / f"{name}.img") for name in ("boot", "init_boot")}
    parts["vendor_boot"] = vendor_sizes(folder / "vendor_boot.img")
    compare.unpack_boot(folder, work)
    compare.out("unpack_bootimg", "--boot_img", folder / "init_boot.img", "--out", work / "init_boot")
    for image, sizes in parts.items():
        root = work / image
        if image == "vendor_boot":
            # Ignore unpack_bootimg's vendor-ramdisk-by-name symlinks.
            if {p.name for p in root.iterdir() if p.name.startswith("vendor_ramdisk")} != sizes.keys():
                raise ValueError("unexpected or missing vendor ramdisk fragments")
        for name, size in sizes.items():
            path = root / name
            if path.is_symlink() or not path.is_file() or path.stat().st_size != size:
                raise ValueError(f"expected a regular {path} of {size} bytes")
            if not size:
                continue
            display = f"{image}.img!/{name}"
            if name == "kernel":
                yield display, path.read_bytes()
            else:
                for member, contents in ramdisk(path.read_bytes()):
                    yield f"{display}!/{member}", contents
