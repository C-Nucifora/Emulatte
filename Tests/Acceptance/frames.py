"""Read an engine AVOF ring and write opaque RGB screenshots."""

import ctypes
from dataclasses import dataclass
import errno
import mmap
import os
import struct
import zlib

PAGE = 16384
BUFFERS = 3


class Unavailable(Exception):
    """A check cannot run on this host or guest."""


def shm_library():
    for library in (None, "librt.so.1"):
        try:
            libc = ctypes.CDLL(library, use_errno=True)
            libc.shm_open.argtypes = [ctypes.c_char_p, ctypes.c_int]
            libc.shm_unlink.argtypes = [ctypes.c_char_p]
            return libc
        except (OSError, AttributeError):
            continue
    raise Unavailable("This host lacks POSIX shared memory")


def open_shm(name, flags):
    if (not name.startswith("/") or not 2 <= len(name.encode()) <= 31
            or "/" in name[1:] or "\0" in name):
        raise ValueError("Invalid shared memory name")
    fd = shm_library().shm_open(name.encode(), flags, ctypes.c_int(0o600))
    if fd < 0:
        code = ctypes.get_errno()
        if code in (errno.ENOSYS, errno.ENOTSUP) or (
                flags & os.O_CREAT and code in (errno.ENOENT, errno.EACCES, errno.EROFS)):
            raise Unavailable(f"Shared memory unavailable: {os.strerror(code)}")
        raise OSError(code, os.strerror(code), name)
    return fd


@dataclass(frozen=True)
class Layout:
    generation: int
    width: int
    height: int
    stride: int
    format: int
    name: str

    @classmethod
    def parse(cls, fields):
        if len(fields) != 8 or not fields[7].startswith("shm:/"):
            raise ValueError("Malformed frames event")
        layout = cls(*map(int, fields[2:7]), fields[7][4:])
        if (not 0 <= layout.generation < 2**32 or layout.format not in (0, 1)
                or not 1 <= layout.width <= 16384 or not 1 <= layout.height <= 16384
                or layout.stride != layout.width * 4):
            raise ValueError("Invalid frame layout")
        return layout

    @property
    def slot_size(self):
        return (self.stride * self.height + PAGE - 1) // PAGE * PAGE

    @property
    def length(self):
        return PAGE + BUFFERS * self.slot_size


class Ring:
    def __init__(self, layout):
        self.layout = layout
        fd = open_shm(layout.name, os.O_RDONLY)
        try:
            if os.fstat(fd).st_size < layout.length:
                raise ValueError("Truncated frame ring")
            self.data = mmap.mmap(fd, layout.length, access=mmap.ACCESS_READ)
        finally:
            os.close(fd)
        expected = (b"AVOF", 1, layout.generation, layout.width, layout.height,
                    layout.stride, layout.format, BUFFERS, PAGE, layout.slot_size)
        if struct.unpack_from("<4s9I", self.data) != expected:
            self.close()
            raise ValueError("AVOF header disagrees with frames event")

    def close(self):
        self.data.close()

    @property
    def sequence(self):
        return struct.unpack_from("<Q", self.data, 48)[0]

    def snapshot(self, minimum=1, *, exact=False):
        seq = self.sequence
        if seq < minimum or not seq:
            return None
        if exact:
            # Keep the event timestamp paired with its own slot. The producer
            # can already be writing over a frame two publications behind.
            if seq - minimum > 1:
                return None
            seq = minimum
        layout = self.layout
        start = PAGE + seq % BUFFERS * layout.slot_size
        raw = self.data[start:start + layout.stride * layout.height]
        # After two more publications the producer may already reuse this slot.
        if not 0 <= self.sequence - seq <= 1:
            return None
        rgb = bytearray(layout.width * layout.height * 3)
        red = 2 if layout.format == 0 else 0
        rgb[0::3] = raw[red::4]
        rgb[1::3] = raw[1::4]
        rgb[2::3] = raw[2 - red::4]
        return rgb


def save_png(path, layout, rgb):
    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data)))

    width = layout.width * 3
    rows = b"".join(b"\0" + rgb[i:i+width] for i in range(0, len(rgb), width))
    header = struct.pack(">2I5B", layout.width, layout.height, 8, 2, 0, 0, 0)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
                     + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
