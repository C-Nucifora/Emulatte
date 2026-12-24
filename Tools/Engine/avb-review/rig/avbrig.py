"""Shared parts of the review rig: images, keys, the engine and the oracles.

Everything is made in the work folder that setup.sh filled. Nothing is kept
in the repository. Keys are made on the spot and are test keys only.
"""

import contextlib
import gc
import hashlib
import importlib.util
import io
import os
import resource
import select
import signal
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True

BLOCK = 4096
SECTOR = 512
INDEX = 7
# The address space of every process of the rig, this one included. The
# engine's own limit for an image is 2 GiB, so its legitimate worst case fits.
LIMIT = 3 << 30


def limited(memory=LIMIT):
    """For `preexec_fn`: the child gets at most `memory` bytes of address space."""
    return lambda: resource.setrlimit(resource.RLIMIT_AS, (memory, memory))


def work_folder():
    work = os.environ.get("AVB_REVIEW_WORK") or (sys.argv[1] if len(sys.argv) > 1 else None)
    if not work or not (Path(work) / "tools" / "avbtool.py").is_file():
        sys.exit("Name the work folder that setup.sh filled, as the first argument or in AVB_REVIEW_WORK.")
    return Path(work).resolve()


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run(*command, **more):
    return subprocess.run([str(part) for part in command], check=True, capture_output=True, **more)


# Keys


class Signer:
    """An RSA key of this run. Signs in Python, so thousands of structs cost seconds."""

    def __init__(self, folder, name, bits=2048):
        self.pem = folder / f"{name}.pem"
        if not self.pem.exists():
            run("openssl", "genrsa", "-out", self.pem, str(bits))
        text = run("openssl", "rsa", "-in", self.pem, "-noout", "-text").stdout.decode()
        numbers, name_now = {}, None
        for line in text.splitlines():
            if line and not line.startswith(" "):
                name_now = line.split(":")[0]
                numbers[name_now] = ""
            elif name_now:
                numbers[name_now] += line.strip().replace(":", "")
        self.n = int(numbers["modulus"], 16)
        self.d = int(numbers["privateExponent"], 16)
        self.bits = bits
        self.blob = self.encode()

    def encode(self):
        """The format of `avbtool extract_public_key`."""
        size = self.bits // 8
        n0inv = (1 << 32) - pow(self.n, -1, 1 << 32)
        rr = pow(2, self.bits * 2, self.n)
        return struct.pack(">II", self.bits, n0inv) + self.n.to_bytes(size, "big") + rr.to_bytes(size, "big")

    def sign(self, name, message):
        prefix = {"sha256": "3031300d060960864801650304020105000420",
                  "sha512": "3051300d060960864801650304020305000440"}[name]
        info = bytes.fromhex(prefix) + hashlib.new(name, message).digest()
        size = self.bits // 8
        padded = b"\0\1" + b"\xff" * (size - len(info) - 3) + b"\0" + info
        return pow(int.from_bytes(padded, "big"), self.d, self.n).to_bytes(size, "big")


# vbmeta structs

HEADER = 256
# Name, offset and width of every number in the header.
FIELDS = [("major", 4, 4), ("minor", 8, 4), ("authentication", 12, 8), ("auxiliary", 20, 8),
          ("algorithm", 28, 4), ("hash_offset", 32, 8), ("hash_size", 40, 8),
          ("signature_offset", 48, 8), ("signature_size", 56, 8), ("key_offset", 64, 8),
          ("key_size", 72, 8), ("key_metadata_offset", 80, 8), ("key_metadata_size", 88, 8),
          ("descriptors_offset", 96, 8), ("descriptors_size", 104, 8), ("rollback_index", 112, 8),
          ("flags", 120, 4), ("rollback_location", 124, 4)]
# Tag: the numbers of the fixed part of each descriptor.
DESCRIPTOR_FIELDS = {
    1: [("version", 16, 4), ("image_size", 20, 8), ("tree_offset", 28, 8), ("tree_size", 36, 8),
        ("data_block", 44, 4), ("hash_block", 48, 4), ("fec_roots", 52, 4), ("fec_offset", 56, 8),
        ("fec_size", 64, 8), ("name_len", 104, 4), ("salt_len", 108, 4), ("root_len", 112, 4),
        ("flags", 116, 4)],
    2: [("image_size", 16, 8), ("name_len", 56, 4), ("salt_len", 60, 4), ("digest_len", 64, 4),
        ("flags", 68, 4)],
    4: [("location", 16, 4), ("name_len", 20, 4), ("key_len", 24, 4), ("flags", 28, 4)],
    0: [("key_len", 16, 8), ("value_len", 24, 8)],
    3: [("flags", 16, 4), ("cmdline_len", 20, 4)],
}
INTERESTING = {4: [0, 1, 2, 3, 7, 8, 63, 64, 255, 256, 4095, 4096, 4097, 0x7fff_ffff, 0x8000_0000,
                   0xffff_ffff, 0xffff_fff8],
               8: [0, 1, 7, 8, 63, 64, 65, 255, 256, 4096, 65535, 65536, 65537, 0x7fff_ffff,
                   0x8000_0000, 0xffff_ffff, 0x1_0000_0000, 0x7fff_ffff_ffff_ffff,
                   0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffc0, 0xffff_ffff_ffff_fff0,
                   0xffff_ffff_ffff_ffff]}


def get(data, at, width):
    return int.from_bytes(data[at:at + width], "big")


def put(data, at, width, value):
    data[at:at + width] = (value % (1 << (8 * width))).to_bytes(width, "big")


def vbmeta_size(data):
    return HEADER + get(data, 12, 8) + get(data, 20, 8)


def resign(data, signer, name=None):
    """Sign a changed struct again, where its own numbers still say where."""
    data = bytearray(data)
    authentication, algorithm = get(data, 12, 8), get(data, 28, 4)
    if name is None:
        name = "sha512" if 4 <= algorithm <= 6 else "sha256"
    if HEADER + authentication > len(data):
        return bytes(data)
    message = bytes(data[:HEADER]) + bytes(data[HEADER + authentication:vbmeta_size(data)])
    digest = hashlib.new(name, message).digest()
    for offset, size, value in ((get(data, 32, 8), get(data, 40, 8), digest),
                                (get(data, 48, 8), get(data, 56, 8), signer.sign(name, message))):
        if offset + size <= authentication and size == len(value):
            data[HEADER + offset:HEADER + offset + size] = value
    return bytes(data)


def descriptors(data):
    """The descriptors of a struct: a list of (offset in the struct, bytes)."""
    start = HEADER + get(data, 12, 8) + get(data, 96, 8)
    end, found = start + get(data, 104, 8), []
    while start + 16 <= end:
        size = 16 + get(data, start + 8, 8)
        found.append((start, bytes(data[start:start + size])))
        start += size
    return found


def footer(vbmeta_at, vbmeta_len, original):
    return b"AVBf" + struct.pack(">IIQQQ", 1, 0, original, vbmeta_at, vbmeta_len) + bytes(28)


def footed(image):
    """Where the footer of an image says its struct is: (offset, size)."""
    if image[-64:-60] != b"AVBf":
        return None
    return get(image, len(image) - 64 + 20, 8), get(image, len(image) - 64 + 28, 8)


# super


def sealed(data, at):
    data = bytearray(data)
    data[at:at + 32] = bytes(32)
    data[at:at + 32] = hashlib.sha256(data).digest()
    return bytes(data)


class Super:
    """A raw super image as lpmake lays it out: two copies of everything."""

    def __init__(self, partitions, slots=2, max_size=65536, first=1 << 20):
        # (name, attributes, [(sectors, type, data, source)]) in table order.
        self.entries, self.contents, self.first = [], b"", first
        self.slots, self.max_size, self.minor, self.header_size = slots, max_size, 2, 256
        self.geometry_patch, self.groups, self.devices = None, 1, 1
        for name, data in partitions:
            self.add(name, data)

    def add(self, name, data, attributes=1):
        at = (self.first + len(self.contents)) // SECTOR
        self.entries.append((name, attributes, [(len(data) // SECTOR, 0, at, 0)] if data else []))
        self.contents += data + bytes(-len(data) % BLOCK)
        return at

    def geometry(self):
        data = struct.pack("<II32sIII", 0x616C4467, 52, bytes(32), self.max_size, self.slots, BLOCK)
        return sealed(data, 8)

    def table(self, entries=None, minor=None, header_size=None, change=None):
        """One copy of the header and tables. `change` edits the parts first."""
        entries = self.entries if entries is None else entries
        minor = self.minor if minor is None else minor
        header_size = self.header_size if header_size is None else header_size
        partitions, extents = b"", b""
        count = 0
        for name, attributes, pieces in entries:
            partitions += struct.pack("<36sIIII", name.encode(), attributes, count, len(pieces), 0)
            for sectors, kind, data, source in pieces:
                extents += struct.pack("<QIQI", sectors, kind, data, source)
            count += len(pieces)
        groups = struct.pack("<36sIQ", b"default", 0, 0) * self.groups
        size = self.first + len(self.contents)
        devices = struct.pack("<QIIQ36sI", self.first // SECTOR, 1 << 20, 0, size, b"super", 0) * self.devices
        parts = dict(partitions=partitions, extents=extents, groups=groups, devices=devices,
                     sizes=[52, 24, 48, 64], counts=[len(entries), count, self.groups, self.devices],
                     minor=minor, header_size=header_size, flags=0)
        if change:
            change(parts)
        tables, described = b"", b""
        for index, key in enumerate(("partitions", "extents", "groups", "devices")):
            described += struct.pack("<III", len(tables), parts["counts"][index], parts["sizes"][index])
            tables += parts[key]
        header = struct.pack("<IHHI32sI32s", 0x414C5030, 10, parts["minor"], parts["header_size"], bytes(32),
                             len(tables), hashlib.sha256(tables).digest()) + described
        header += struct.pack("<I", parts["flags"]) + bytes(124)
        return sealed(header[:parts["header_size"]], 12) + tables

    def build(self, primary=None, backup=None, geometry=None, backup_geometry=None):
        image = bytearray(self.first) + self.contents
        geometry = self.geometry() if geometry is None else geometry
        backup_geometry = geometry if backup_geometry is None else backup_geometry
        image[4096:4096 + len(geometry)] = geometry
        image[8192:8192 + len(backup_geometry)] = backup_geometry
        primary = self.table() if primary is None else primary
        backup = primary if backup is None else backup
        for slot in range(self.slots):
            for base, table in ((12288, primary), (12288 + self.max_size * self.slots, backup)):
                at = base + self.max_size * slot
                image[at:at + len(table)] = table
        return bytes(image)


# The image set


class Baseline:
    """A small signed image set from avbtool, like a release's."""

    NAMES = ("vbmeta", "boot", "init_boot", "vendor_boot", "vbmeta_system", "system", "system_other", "super")

    def __init__(self, work, name="baseline", index=INDEX, fill=1):
        self.work, self.folder = work, work / "rig" / name
        self.keys = work / "rig" / "keys"
        self.keys.mkdir(parents=True, exist_ok=True)
        self.avbtool = work / "tools" / "avbtool.py"
        self.ours = Signer(self.keys, "ours")
        self.theirs = Signer(self.keys, "theirs")
        self.key = self.keys / "ours.avbpubkey"
        self.key.write_bytes(self.ours.blob)
        self.index = index
        if not (self.folder / "super.img").exists():
            shutil.rmtree(self.folder, ignore_errors=True)
            self.folder.mkdir(parents=True)
            self.make(fill)
        self.files = {name: (self.folder / f"{name}.img").read_bytes() for name in self.NAMES}

    def tool(self, *arguments):
        run(sys.executable, "-B", self.avbtool, *arguments)

    def make(self, fill):
        def content(seed, size):
            return bytes((n * 7 + n // BLOCK + seed * 31 + fill) & 0xff for n in range(size))

        path = lambda name: self.folder / f"{name}.img"
        signed = ("--key", self.ours.pem, "--algorithm", "SHA256_RSA2048", "--rollback_index", str(self.index))
        for seed, (name, size) in enumerate((("boot", 9000), ("init_boot", 4096))):
            path(name).write_bytes(content(seed, size))
            self.tool("add_hash_footer", "--image", path(name), "--partition_name", name,
                      "--partition_size", str(32 * BLOCK), *signed)
        path("vendor_boot").write_bytes(content(2, 3 * BLOCK))
        self.tool("add_hash_footer", "--image", path("vendor_boot"), "--partition_name", "vendor_boot",
                  "--partition_size", str(32 * BLOCK))
        for seed, name, blocks, more in ((3, "system", 40, ()), (4, "system_other", 140, signed)):
            path(name).write_bytes(content(seed, blocks * BLOCK))
            self.tool("add_hashtree_footer", "--image", path(name), "--partition_name", name,
                      "--partition_size", str((blocks + 40) * BLOCK), "--do_not_generate_fec", "--hash_algorithm", "sha256", *more)
        self.tool("make_vbmeta_image", "--output", path("vbmeta_system"), "--padding_size", str(BLOCK),
                  "--include_descriptors_from_image", path("system"), *signed)
        chain = lambda name, location: ("--chain_partition", f"{name}:{location}:{self.key}")
        self.tool("make_vbmeta_image", "--output", path("vbmeta"), "--padding_size", str(BLOCK),
                  *chain("boot", 2), *chain("init_boot", 3), *chain("vbmeta_system", 1),
                  "--include_descriptors_from_image", path("vendor_boot"),
                  "--prop", "com.android.build.boot.os_version:17", *signed)
        image = Super([("system_a", path("system").read_bytes()),
                       ("system_b", path("system_other").read_bytes())]).build()
        path("super").write_bytes(image)

    def copy(self, to, names=None):
        to.mkdir(parents=True, exist_ok=True)
        for name in names or self.NAMES:
            (to / f"{name}.img").write_bytes(self.files[name])
        return to

    def top(self):
        return self.files["vbmeta"][:vbmeta_size(self.files["vbmeta"])]


# The engine


class Engine:
    """avb-check in serve mode. A question that takes too long ends the process."""

    def __init__(self, work, key, release=True):
        target = os.environ.get("CARGO_TARGET_DIR") or str(work / "port" / "target")
        self.binary = Path(target) / ("release" if release else "debug") / "avb-check"
        if not self.binary.exists():
            sys.exit(f"{self.binary} is missing. Build the port first (README.md).")
        self.key, self.child = key, None

    def start(self):
        self.child = subprocess.Popen([str(self.binary), "serve", str(self.key)], stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, preexec_fn=limited())

    def ask(self, folder, instance=None, timeout=20):
        if self.child is None or self.child.poll() is not None:
            self.start()
        line = str(folder) + (f"\t{instance}" if instance else "") + "\n"
        self.child.stdin.write(line.encode())
        self.child.stdin.flush()
        ready, _, _ = select.select([self.child.stdout], [], [], timeout)
        if not ready:
            self.child.kill()
            self.child.wait()
            return "hang"
        answer = self.child.stdout.readline().decode().strip()
        if not answer:
            status = self.child.wait()
            return f"died {status}"  # -6 is an abort: an allocation the limit refused
        return answer

    def once(self, folder, instance=None, mode="verify", timeout=20, memory=LIMIT):
        """One question in a process of its own: (answer, peak MiB)."""
        command = [str(self.binary), mode, str(self.key), str(folder)] + ([str(instance)] if instance else [])
        child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, preexec_fn=limited(memory))
        deadline, status, usage = time.time() + timeout, None, None
        while status is None:
            pid, code, usage = os.wait4(child.pid, os.WNOHANG)
            if pid:
                status = code
            elif time.time() > deadline:
                child.kill()
                _, _, usage = os.wait4(child.pid, 0)
                return "hang", usage.ru_maxrss // 1024
            else:
                time.sleep(0.01)
        child.returncode = os.waitstatus_to_exitcode(status)
        out, err = child.stdout.read().decode().strip(), child.stderr.read().decode().strip()
        return out or f"died {child.returncode}: {err[-200:]}", usage.ru_maxrss // 1024

    def close(self):
        if self.child and self.child.poll() is None:
            self.child.kill()
            self.child.wait()


# The oracles


class Oracles:
    def __init__(self, work, baseline):
        self.avbtool = load(work / "tools" / "avbtool.py", "avbtool")
        engine_py = work / "tools" / "engine.py"
        self.engine_py = load(engine_py, "release_engine") if engine_py.exists() else None
        self.baseline = baseline

    def avbtool_says(self, folder, seconds=3):
        """None if `avbtool verify_image` accepts the set, else its complaint.

        avbtool hashes whatever size a descriptor names, in Python. A signed
        size of 2 GiB takes it minutes, so an alarm ends the question. The
        unchanged set takes it 0.3 s.
        """
        def late(*_):
            raise TimeoutError(f"no answer in {seconds} s")

        before = signal.signal(signal.SIGALRM, late)
        signal.setitimer(signal.ITIMER_REAL, seconds)
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                tool = self.avbtool.Avb()
                tool.verify_image(str(folder / "vbmeta.img"), str(self.baseline.ours.pem), None, True, False)
                other = folder / "system_other.img"
                if other.exists():
                    tool.verify_image(str(other), str(self.baseline.ours.pem), None, False, False)
            return None
        except BaseException as error:  # avbtool raises many kinds, and exits on some
            if isinstance(error, KeyboardInterrupt):
                raise
            return f"{type(error).__name__}: {str(error)[:120]}"
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, before)
            gc.collect()

    def engine_py_says(self, folder, index=INDEX):
        """None if engine.py accepts, else (partition, word)."""
        if self.engine_py is None:
            return "absent"
        try:
            self.engine_py.verify(self.baseline.ours.blob, folder, folder / "super.img", index)
            return None
        except self.engine_py.Refused as refused:
            return (refused.partition, refused.word)
        except Exception as error:
            return ("crash", f"{type(error).__name__}: {error}")
