"""Build uncompressed newc ramdisks for the disposable Linux guest."""

import argparse
from pathlib import Path


# Only include the modules that PID 1 loads, in stable archive order.
MODULES = (
    "virtio-gpu.ko",
    "virtio-media.ko",
    "virtio_balloon.ko",
    "virtio_blk.ko",
    "virtio_console.ko",
    "virtio_dma_buf.ko",
    "virtio_input.ko",
    "virtio_pci.ko",
    "virtio_pci_legacy_dev.ko",
    "virtio_pci_modern_dev.ko",
    "vmw_vsock_virtio_transport.ko",
)
# Only some checks need these.
OPTIONAL = {"virtio-media.ko", "virtio_balloon.ko", "virtio_blk.ko"}


def archive(path, entries):
    with path.open("wb") as out:
        trailer = ("TRAILER!!!", 0, b"", 0, 0)
        for ino, (name, mode, data, major, minor) in enumerate(entries + [trailer], 1):
            filename = name.encode("ascii") + b"\0"
            # Fixed ownership, timestamps and device IDs make identical inputs reproducible.
            fields = (ino, mode, 0, 0, 1, 0, len(data), 0, 1, major, minor, len(filename), 0)
            out.write(b"070701" + b"".join(b"%08x" % n for n in fields) + filename)
            out.write(bytes(-out.tell() % 4))
            out.write(data)
            out.write(bytes(-out.tell() % 4))
        out.write(bytes(-out.tell() % 512))


def payload(path):
    if not path.is_file() or not path.stat().st_size:
        raise SystemExit(f"Expected a nonempty file at {path}")
    return path.read_bytes()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--init", type=Path, required=True, help="compiled Linux arm64 init")
    parser.add_argument("--modules", type=Path, required=True, help="directory of matching .ko files")
    parser.add_argument("--out", type=Path, required=True, help="ramdisk output directory")
    args = parser.parse_args()

    init = [(name, 0o040755, b"", 0, 0) for name in ("dev", "sys", "proc")]
    init += [
        ("dev/kmsg", 0o020600, b"", 1, 11),
        ("dev/console", 0o020600, b"", 5, 1),
        ("init", 0o100755, payload(args.init), 0, 0),
    ]
    vendor = []
    for name in MODULES:
        path = args.modules / name
        if name in OPTIONAL and not path.exists():
            continue
        vendor.append((name, 0o100644, payload(path), 0, 0))

    args.out.mkdir(parents=True, exist_ok=True)
    archive(args.out / "init.cpio", init)
    archive(args.out / "vendor.cpio", vendor)


if __name__ == "__main__":
    main()
