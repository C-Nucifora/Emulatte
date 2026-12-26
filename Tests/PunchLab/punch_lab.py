#!/usr/bin/env python3
"""Tests hole punching in Android's data disk with a real guest on a Mac.

  punch_lab.py soak|kill|clone|full --engine FILE --images DIR --adb FILE
  punch_lab.py probe
  punch_lab.py cleanup [--disks]
  punch_lab.py memory PID [--remove]

See README.md for what it writes, what it ends and what it does not cover.
Exit status: 0 passed, 1 failed or over a limit, 2 refused to start.
"""

import argparse
import contextlib
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import random
import re
import secrets
import signal
import socket
import stat
import subprocess
import sys
import threading
import time

DATA = ("userdata.img", "metadata.img", "misc.img", "frp.img")
KEEP = 32  # MiB in each file that has to survive
LATE = 1024  # MiB that `full` writes while there is no room
LEAVE = 200 << 20  # what `full` leaves free on its volume
START = 'echo $$ > "$0" && exec "$@"'  # writes the number of a process down before it is one of ours
STRANGER = 97  # exit status of a guest command that did not find the token
GB = 10 ** 9
WRITER = Path(__file__).resolve().parent / "writer.py"
PROBE_MB = 250  # the volume of `probe`, which it fills twice


class Failed(Exception):
    """A check failed."""


class CommandTimeout(Failed):
    """A client did not finish before its deadline."""


class Over(Failed):
    """A limit was reached."""


class Refused(Exception):
    """Nothing was started."""


# ---- this Mac, in one place for the tests to replace

def block_devices():
    """{device: (bytes written since it came, sizes of what is on it)}"""
    out = subprocess.run(["ioreg", "-a", "-l", "-r", "-c", "IOBlockStorageDriver", "-d", "2"], capture_output=True, timeout=20).stdout
    try:
        found = {row["IORegistryEntryID"]: (int(row["Statistics"]["Bytes (Write)"]),
                                            [child.get("Size") for child in row.get("IORegistryEntryChildren", [])])
                 for row in (plistlib.loads(out) if out else [])}
    except (KeyError, TypeError, ValueError, plistlib.InvalidFileException):
        found = {}
    if not found:
        raise Over("ioreg does not say how much was written")
    return found


def free_bytes(path):
    space = os.statvfs(path)
    return space.f_bavail * space.f_frsize


def device(place):
    """The file system of a path or an open folder."""
    return (os.fstat(place) if isinstance(place, int) else os.lstat(place)).st_dev


def end(pid):
    with contextlib.suppress(ProcessLookupError):
        os.kill(pid, signal.SIGKILL)


def clone_file(source, target):
    """clonefile(2), as the engine uses it. `cp -c` makes a plain copy when it
    cannot clone, and this makes nothing."""
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.clonefile(os.fsencode(source), os.fsencode(target), 0):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(source))


def allocate(file, size):
    """Takes the room for `size` bytes without writing them."""
    # struct fstore with F_ALLOCATEALL and F_PEOFPOSMODE, for F_PREALLOCATE.
    class Store(ctypes.Structure):
        _fields_ = [("flags", ctypes.c_uint32), ("mode", ctypes.c_int32), ("offset", ctypes.c_int64),
                    ("length", ctypes.c_int64), ("allocated", ctypes.c_int64)]
    fcntl.fcntl(file, 42, bytes(Store(4, 3, 0, size, 0)))
    os.ftruncate(file, size)


def unlink_shared_memory(names):
    unlink = ctypes.CDLL(None).shm_unlink
    for name in names:
        unlink(name.encode())


def shared_memory(pid):
    """The names an engine with this number can have used that exist now.
    macOS has no list, so this tries them."""
    libc = ctypes.CDLL(None)
    for what in ("audio", *(f"{display}.{number}" for display in range(16) for number in range(1, 1 << 14))):
        name = f"/avo.{pid}.{what}"
        file = libc.shm_open(name.encode(), os.O_RDONLY)
        if file >= 0:
            os.close(file)
            yield name


def processes():
    """{number: command line}, without those that have ended and only wait for their parent"""
    out = subprocess.run(["ps", "-ww", "-axo", "pid=,stat=,command="], capture_output=True, text=True, timeout=60)
    rows = [line.split(None, 2) for line in out.stdout.splitlines()]
    found = {int(row[0]): row[2] if len(row) > 2 else "" for row in rows if len(row) > 1 and not row[1].startswith("Z")}
    if out.returncode or os.getpid() not in found:
        raise Failed("ps does not list the processes")
    return found


def executable(pid):
    """The file that a process runs, from the kernel, or None if it does not say."""
    if sys.platform == "darwin":
        path = ctypes.create_string_buffer(4096)
        return os.fsdecode(path.value) if ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(pid, path, 4096) > 0 else None
    try:
        return os.readlink(f"/proc/{pid}/exe")
    except OSError:
        return None


def runs(pid, program):
    """Whether a process runs `program`. None if nobody can say. What stands in
    its command line proves nothing: `less` can have our paths there too."""
    path = executable(pid)
    if path is None or path == program:
        return path and True
    try:
        return os.path.samefile(path, program)
    except OSError:
        return None


def images():
    """(image, its device, where its volumes are mounted) for each attached disk image"""
    out = subprocess.run(["hdiutil", "info", "-plist"], capture_output=True, timeout=60)
    if out.returncode:
        raise Failed("hdiutil info failed")
    for image in plistlib.loads(out.stdout).get("images", []):
        entities = image.get("system-entities", [])
        disks = [entity["dev-entry"] for entity in entities if re.fullmatch(r"/dev/disk\d+", entity.get("dev-entry", ""))]
        yield (os.path.realpath(image["image-path"]), min(disks, key=lambda disk: int(disk[9:]), default=None),
               [os.path.realpath(entity["mount-point"]) for entity in entities if entity.get("mount-point")])


def mounted_image(point):
    """The disk image that is mounted at `point`."""
    return next((image for image, _, points in images() if os.path.realpath(point) in points), None)


def remove_tree(path):
    """Removes a folder and never leaves its file system. Looks at all of it
    before anything goes, and again at each folder as it goes."""
    # Open the parent as well. It can be a link, as /tmp is on a Mac, and a
    # link has the device of the place where it is, not of where it leads.
    parent = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY)
    top = None
    try:
        top = os.open(os.path.basename(path), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        here = device(top)
        if here != device(parent):
            raise Failed(f"a volume is mounted at {path}")
        for delete in (False, True):
            empty_folder(top, here, path, delete)
        os.rmdir(os.path.basename(path), dir_fd=parent)
    finally:
        for folder in (top, parent):
            if folder is not None:
                os.close(folder)


def empty_folder(folder, here, path, delete):
    for name in os.listdir(folder):
        if stat.S_ISDIR(os.lstat(name, dir_fd=folder).st_mode):
            inner = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=folder)
            try:
                if device(inner) != here:
                    raise Failed(f"a volume is mounted at {path}/{name}")
                empty_folder(inner, here, f"{path}/{name}", delete)
            finally:
                os.close(inner)
            if delete:
                os.rmdir(name, dir_fd=folder)
        elif delete:
            os.unlink(name, dir_fd=folder)


# ---- what the script made, written down before it makes it

class Home:
    """The private folder, its lock and its record."""

    def __init__(self, path):
        path = Path(path).expanduser()
        with contextlib.suppress(FileExistsError):
            path.mkdir(mode=0o700)
        found = os.lstat(path)
        if not stat.S_ISDIR(found.st_mode) or found.st_uid != os.geteuid() or found.st_mode & 0o077:
            raise Refused(f"{path} must be a real folder that belongs to you with mode 0700")
        self.path = path.resolve()
        self.lock = open(self.path / "lock", "a")
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise Refused("another punch_lab.py is using this folder")
        self.file = open(self.path / "record.jsonl", "a+")
        self.file.seek(0)
        self.left, self.last = {}, 0
        for line in self.file:
            with contextlib.suppress(ValueError):  # a crash can cut the last line short
                row = json.loads(line)
                if "gone" in row:
                    self.left.pop(row["gone"], None)
                else:
                    self.left[row["id"]] = row
                self.last = max(self.last, row.get("id", 0))

    def put(self, row):
        self.file.write("\n" + json.dumps(row) + "\n")
        self.file.flush()
        os.fsync(self.file.fileno())

    def will_make(self, kind, **what):
        self.last += 1
        row = {"id": self.last, "kind": kind, **what}
        self.put(row)
        self.left[self.last] = row
        return self.last

    def gone(self, number):
        self.put({"gone": number})
        self.left.pop(number, None)

    def remove(self, row):
        """Removes one thing if it is there and certainly ours. Raises if it stays."""
        kind = row["kind"]
        # A volume that goes while an engine writes to it, or a folder with the
        # number of a process that still runs, would make things worse.
        needs = {"process": (), "filler": ("process",), "mount": ("process",)}.get(kind, ("process", "mount"))
        if any(other["kind"] in needs for other in self.left.values()):
            raise Failed(f"it waits for a {' or a '.join(needs)} that is still there")
        if kind == "process":
            self.end_process(row)
        elif kind == "mount":
            detach(row)
        elif kind == "filler":
            if mounted_image(row["point"]) == row["image"]:
                with contextlib.suppress(FileNotFoundError):
                    os.unlink(os.path.join(row["point"], row["name"]))
        elif kind in ("sockets", "disks"):
            path = Path(row["path"])
            around = Path("/tmp") if kind == "sockets" else self.path
            # The name has a random part that only the record knows.
            if path.parent != around or not re.fullmatch(r"punchlab-[0-9a-f]{16}|disks-[0-9a-f]{16}", path.name):
                raise Failed(f"{path} is not a name this script gives")
            with contextlib.suppress(FileNotFoundError):
                found = os.lstat(path)
                if not stat.S_ISDIR(found.st_mode) or found.st_uid != os.geteuid():
                    raise Failed(f"{path} is something else now")
                remove_tree(str(path))
        else:
            raise Failed(f"the record has an unknown kind: {kind}")
        self.gone(row["id"])

    @staticmethod
    def end_process(row):
        """Raises if the process stays. Its record and its files stay then too."""
        for _ in range(100):
            ours, unsure = [], []
            for pid, command in processes().items():
                # Between its number and its program it is a shell with just this line.
                if command.startswith(f"/bin/sh -c {START} {row['pidfile']} "):
                    ours.append(pid)
                # The argument has a name that only this run has. That finds one
                # whose number was never written down as well.
                elif f" {row['arguments']} " in command + " ":
                    {True: ours, None: unsure}.get(runs(pid, row["program"]), []).append(pid)
            if not ours and not unsure:
                break
            for pid in ours:
                end(pid)
            time.sleep(0.1)
        else:
            raise Failed(f"process {ours} does not end" if ours else f"nobody can say what process {unsure} runs")
        pidfile, names = Path(row["pidfile"]), Path(row["pidfile"] + ".names")
        if row.get("memory"):
            with contextlib.suppress(FileNotFoundError, ValueError):
                pid = int(pidfile.read_text())
                if pid in processes() and runs(pid, row["program"]) is not False:
                    raise Failed(f"another engine has the number {pid} now, and its memory has the same names")
                unlink_shared_memory({f"/avo.{pid}.audio", *(names.read_text().split() if names.exists() else ())})
        for path in (pidfile, names):
            with contextlib.suppress(FileNotFoundError):
                path.unlink()

    def clean(self, disks=False, say=print):
        """Everything in the record, the newest first. Disks only if asked."""
        failed = False
        # Processes first, because all the rest waits for them.
        for row in sorted(self.left.values(), key=lambda row: (row["kind"] != "process", -row["id"])):
            what = " ".join(str(row[key]) for key in ("kind", "path", "point", "program", "arguments", "name") if key in row)
            if row["kind"] == "disks" and not disks:
                say(f"kept: {what}")
                continue
            try:
                self.remove(row)
                say(f"removed: {what}")
            except (Failed, OSError, subprocess.SubprocessError) as why:
                failed = True
                say(f"STILL THERE: {what}: {why}")
        return not failed

    def leftovers(self):
        """Disks of a run that failed are evidence, not a dirty state."""
        return [row for row in self.left.values() if row["kind"] != "disks"]


def detach(row):
    """Names the device of our image, not the place where it was mounted:
    something else can be there by now. Asks again before every try."""
    for force in ([], ["-force"], None):
        found = [disk for image, disk, _ in images() if image == row["image"]]
        if not found:
            return
        if force is None or found[0] is None:
            raise Failed(f"{row['image']} is still attached")
        subprocess.run(["hdiutil", "detach", "-quiet", *force, found[0]], timeout=120)


class Meter:
    """What this Mac writes, each disk on its own. A sum over all of them
    would fall when one goes away, and hide what the others wrote."""

    def __init__(self):
        self.lock, self.total, self.ours, self.leaving, self.broken = threading.Lock(), 0, set(), False, None
        self.last = {disk: written for disk, (written, _) in block_devices().items()}

    def read(self):
        """Bytes since the start. Once it cannot tell, it never can again."""
        with self.lock:
            if self.broken:
                raise Over(self.broken)
            try:
                self.look()
            except Exception as why:
                self.broken = str(why)
                raise
            return self.total

    def look(self):
        now = {disk: written for disk, (written, _) in block_devices().items()}
        for disk, before in self.last.items():
            if disk not in now:
                if self.leaving and disk in self.ours:
                    continue
                raise Over("a disk went away, so nobody knows what was written to it")
            if now[disk] < before:
                raise Over("the counter of a disk went backwards")
        for disk, written in now.items():
            # What goes to our image also goes to the disk that the image is on.
            if disk not in self.ours:
                self.total += written - self.last.get(disk, 0)
        self.last = now

    def adopt(self, before, size):
        """Finds the disk that came with our image."""
        with self.lock:
            new = [disk for disk, (_, sizes) in block_devices().items() if disk not in before
                   and any(found and abs(found - size) < size / 100 for found in sizes)]
            if len(new) != 1:
                raise Failed(f"cannot tell which disk is the test volume: {len(new)} fit")
            self.ours.add(new[0])


class Limits:
    """Ends the work the moment a limit is reached, also within a cycle."""

    def __init__(self, args, folder, stop):
        self.cap, self.hours, self.floor, self.folder, self.stop = args.cap_gb, args.hours, args.floor_gb, folder, stop
        self.began, self.meter, self.why = time.monotonic(), Meter(), None
        # Data that macOS has not written yet does not count yet, so stop early.
        self.margin, self.budget = min(1.0, self.cap / 10), None
        self.end = threading.Event()
        self.thread = threading.Thread(target=self.watch, daemon=True)
        self.thread.start()

    def used(self):
        return self.meter.read() / GB

    def reached(self, used, margin=0):
        if used > self.cap - margin:
            return f"{used:.1f} GB written, the cap is {self.cap:g} GB"
        budget = self.budget  # once, because the step can end meanwhile
        if budget and used > budget[1]:
            name, most, start = budget
            return f"{name}: {(used - start) * 1000:.0f} MB written, its budget is {(most - start) * 1000:.0f} MB"
        if time.monotonic() - self.began > self.hours * 3600:
            return f"it took longer than {self.hours:g} hours"
        if free_bytes(self.folder) < self.floor * GB:
            return f"less than {self.floor:g} GB free on this Mac"
        return None

    def watch(self):
        while not self.end.wait(1):
            try:
                self.why = self.reached(self.used(), self.margin)
            except Exception as error:  # a limit that nobody can check is reached
                self.why = f"cannot check the limits: {error}"
            if self.why:
                self.stop()
                return

    def check(self):
        if self.why:
            raise Over(self.why)

    def look(self):
        """The same as the watchdog does each second, now. Whoever writes
        in steps asks before each one."""
        self.check()
        self.why = self.reached(self.used(), self.margin)
        self.check()

    @contextlib.contextmanager
    def step(self, name, megabytes):
        """What this Mac may write until the end of the block. The cap still
        counts too. Gives a function that says how many bytes it was so far."""
        os.sync()
        start = self.used()
        self.budget = (name, start + megabytes / 1000, start)
        try:
            yield lambda: round((self.used() - start) * GB)
            os.sync()
            self.look()
        finally:
            self.budget = None

    def last_word(self):
        """What was reached and how much was written, from one last look, now
        that everything of ours has ended. Nothing is measured after it."""
        self.end.set()
        self.thread.join(60)
        os.sync()
        try:
            used = self.used()
            return self.why or self.reached(used), used
        except Exception as error:
            return self.why or f"cannot check the limits: {error}", None


class Bridge:
    """A TCP port for adb to the engine's Unix socket. Ours alone."""

    def __init__(self, path, port):
        self.path, self.port = path, port
        self.server = socket.socket()  # no SO_REUSEADDR: never share a port
        self.server.bind(("127.0.0.1", 0))
        self.server.listen()
        self.serial = "127.0.0.1:%d" % self.server.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                client, _ = self.server.accept()
            except OSError:
                return
            threading.Thread(target=self.connect, args=(client,), daemon=True).start()

    def connect(self, client):
        guest = socket.socket(socket.AF_UNIX)
        try:
            guest.connect(str(self.path))
            guest.sendall(b"CONNECT %d\n" % self.port)
            answer = b""
            while not answer.endswith(b"\n"):
                byte = guest.recv(1)
                if not byte:
                    raise OSError("refused")
                answer += byte
            if not answer.startswith(b"OK"):
                raise OSError("refused")
        except OSError:
            client.close()
            guest.close()
            return
        threading.Thread(target=self.pump, args=(client, guest), daemon=True).start()
        self.pump(guest, client)

    @staticmethod
    def pump(source, target):
        with contextlib.suppress(OSError):
            while True:
                data = source.recv(65536)
                if not data:
                    break
                target.sendall(data)
        for end in (source, target):
            with contextlib.suppress(OSError):
                end.shutdown(socket.SHUT_RDWR)

    def close(self):
        self.server.close()


class Volume:
    """A disk image of a fixed size, so that a full disk is never the Mac's."""

    def __init__(self, lab, size_gb):
        folder = lab.disks
        room = free_bytes(folder)
        if room < (size_gb + lab.args.floor_gb) * GB:
            raise Refused(f"{lab.args.plan} needs {size_gb + lab.args.floor_gb:g} GB free, and {room / GB:.0f} GB are")
        self.lab, self.image, self.point = lab, folder / "volume.sparseimage", folder / "volume"
        self.point.mkdir(mode=0o700)
        self.around = device(folder)
        # The image cannot grow past its size, whatever is written into it.
        lab.run(["hdiutil", "create", "-quiet", "-size", f"{round(size_gb * GB) // 512}b", "-type", "SPARSE", "-fs", "APFS",
                 "-volname", "PUNCHLAB", self.image], 120)
        lab.home.will_make("mount", image=os.path.realpath(self.image), point=str(self.point))
        before = set(block_devices())
        lab.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", self.point, self.image], 120)
        if mounted_image(self.point) != os.path.realpath(self.image) or device(self.point) == self.around:
            raise Failed("the volume is not mounted where it should be")
        lab.limits.meter.adopt(before, round(size_gb * GB) // 512 * 512)
        self.device = device(self.point)
        self.folder = os.open(self.point, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.marker = "marker-" + lab.token
        os.close(os.open(self.marker, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.folder))
        self.check()
        lab.note("the volume is ours", image=str(self.image), gb=round(free_bytes(self.point) / GB, 1))

    def check(self):
        """That the volume is still there. Without it the same path is on the Mac's own disk."""
        try:
            here = os.lstat(self.point / self.marker)
            there = os.stat(self.marker, dir_fd=self.folder, follow_symlinks=False)
            same = (here.st_dev, here.st_ino) == (there.st_dev, there.st_ino)
            if same and device(self.point) == self.device != self.around:
                return
        except OSError:
            pass
        raise Failed("THE TEST VOLUME IS GONE. Nothing more was written")

    def fill(self):
        self.check()
        room = free_bytes(self.point)
        size = room - LEAVE
        if not 0 < size <= self.lab.args.image_gb * GB:
            raise Failed(f"the volume says that {room} bytes are free, which cannot be")
        name = "filler-" + secrets.token_hex(8)
        row = self.lab.home.will_make("filler", image=os.path.realpath(self.image), point=str(self.point), name=name)
        # Through the open folder: this cannot land on another volume, even if ours goes now.
        file = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.folder)
        try:
            allocate(file, size)
        finally:
            os.close(file)
        left = free_bytes(self.point)
        if room - left < size * 0.9 or left > 2 * LEAVE:
            self.empty((row, name))
            raise Failed(f"taking {size} bytes had no effect: {room} were free, and {left} are")
        self.lab.note("took the room", left_mib=left >> 20)
        return row, name

    def empty(self, filler):
        row, name = filler
        os.unlink(name, dir_fd=self.folder)
        self.lab.home.gone(row)

    def close(self):
        os.close(self.folder)

    def make(self, name):
        self.check()
        return os.open(name, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.folder)


class Writer:
    """writer.py on an open file. It ends with us, whatever happens to us, and
    the watchdog ends it at a limit."""

    def __init__(self, lab, what, file):
        self.child = subprocess.Popen([sys.executable, "-B", str(WRITER), what, str(file)], pass_fds=[file],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        lab.writers.append(self.child)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.child.kill()
        self.child.wait()
        self.child.stdin.close()
        self.child.stdout.close()

    def answer(self):
        words = self.child.stdout.readline().split()
        if len(words) != 2 or words[0] == "failed":
            raise Failed(f"the writer ended: {' '.join(words) or 'without a word'}")
        return words[0], int(words[1])

    def ask(self):
        with contextlib.suppress(BrokenPipeError):  # `answer` says that it ended
            self.child.stdin.write("\n")
        return self.answer()


class Lab:
    def __init__(self, home, args):
        self.home, self.args = home, args
        self.token = secrets.token_hex(8)
        self.engine = self.adb_server = self.volume = self.bridge = self.limits = None
        self.started, self.sums, self.lock, self.writers = 0, {}, threading.Lock(), []
        self.guest = f"/data/local/tmp/punchlab-{self.token}"
        self.results = open(home.path / "results.jsonl", "a")
        self.random = random.Random(args.seed)
        self.disks = home.path / f"disks-{self.token}"
        self.sockets = Path(f"/tmp/punchlab-{self.token}")  # a short path, for sockets

    def note(self, what, **more):
        line = json.dumps({"at": time.strftime("%F %T"), "run": self.token, "plan": self.args.plan, "what": what, **more})
        print(line, file=self.results, flush=True)
        print(line, flush=True)

    # ---- processes
    def start(self):
        self.home.will_make("disks", path=str(self.disks))
        self.disks.mkdir(mode=0o700)
        self.home.will_make("sockets", path=str(self.sockets))
        self.sockets.mkdir(mode=0o700)
        (self.sockets / "run").mkdir(mode=0o700)
        for name in ("support", "adb-home"):
            (self.disks / name).mkdir(mode=0o700)
        # Android's init reads this before anything else runs in the guest.
        (self.disks / "token.prop").write_text(f"ro.boot.punchlab={self.token}\n")
        self.limits = Limits(self.args, self.home.path, self.stop_writing)
        self.bridge = Bridge(self.sockets / "run/vsock.sock", self.args.vsock_port)
        # An adb server of our own on a socket in our own folder, which looks for
        # no other device. Nothing that the owner's adb knows can be reached
        # through it, and nobody else can take its address.
        socket_path = self.sockets / "adb.sock"
        self.server = f"localfilesystem:{socket_path}"
        self.adb_environment = {name: value for name, value in os.environ.items()
                                if not name.startswith(("ADB_", "ANDROID_"))}
        self.adb_environment.update(
            HOME=str(self.disks / "adb-home"), TMPDIR=str(self.disks / "adb-home"),
            ANDROID_ADB_LOG_PATH=str(self.home.path / "adb.log"),
            ADB_MDNS="0", ADB_MDNS_AUTO_CONNECT="0", ADB_USB="0", ADB_EMU="0", ADB_LOCAL_TRANSPORT_MAX_PORT="5553")
        # A client that finds no server starts one with the same address, so
        # that argument finds that one too.
        self.adb_server, _ = self.spawn(
            [self.args.adb, "-L", self.server, "--one-device", "punchlab-none", "server", "nodaemon"],
            "adb.log", f"-L {self.server}", env=self.adb_environment)
        for _ in range(100):
            if self.adb_server.poll() is not None:
                raise Failed("adb's server did not start. This needs platform-tools with --one-device. See adb.log")
            with socket.socket(socket.AF_UNIX) as probe, contextlib.suppress(OSError):
                probe.connect(str(socket_path))
                break
            time.sleep(0.1)
        else:
            raise Failed("adb's server does not answer")
        # Older versions of adb do not know every one of these settings.
        code, listed = self.adb("devices")
        lines = [line.strip() for line in listed.splitlines() if line.strip()]
        if code or "List of devices attached" not in lines:
            raise Failed(f"adb does not say which devices it has: {code}: {listed}")
        if lines[lines.index("List of devices attached") + 1:]:
            raise Failed(f"adb found other devices, so it gets no commands: {listed}")
        self.note("adb lists no device")

    def spawn(self, command, log, arguments, memory=False, **more):
        """Starts a process whose number is in a file before it does anything."""
        self.started += 1
        pidfile = self.home.path / f"process-{self.token}-{self.started}.pid"
        row = self.home.will_make("process", pidfile=str(pidfile), program=str(command[0]), arguments=arguments, memory=memory)
        with open(self.home.path / log, "a") as output:
            return subprocess.Popen(["/bin/sh", "-c", START, str(pidfile), *map(str, command)],
                                    stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT, **more), row

    def stop_writing(self):
        """A limit was reached. This disk is disposable, so no goodbye."""
        with self.lock:
            if self.engine and self.engine.poll() is None:
                self.engine.kill()
        for writer in self.writers:
            writer.kill()

    def run(self, command, timeout, check=True, **more):
        """A command that ends when a limit is reached or its time is up."""
        self.limits.check()
        child = subprocess.Popen([str(part) for part in command], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True, errors="replace", **more)
        deadline = time.monotonic() + timeout
        try:
            while True:
                try:
                    out, _ = child.communicate(timeout=1)
                    break
                except subprocess.TimeoutExpired:
                    self.limits.check()
                    if time.monotonic() > deadline:
                        raise CommandTimeout(f"{command[0]} took longer than {timeout} seconds: {command[-1]}")
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        self.limits.check()
        if check and child.returncode:
            raise Failed(f"{Path(command[0]).name} ended with {child.returncode}: {out[-2000:]}")
        return child.returncode, out

    def pause(self, seconds):
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            self.limits.check()
            time.sleep(min(1, max(0, until - time.monotonic())))

    # ---- the guest
    def adb(self, *args, timeout=30, check=False):
        """Every call of adb goes through here."""
        if self.adb_server.poll() is not None:
            raise Failed("adb's server ended")
        return self.run([self.args.adb, "-L", self.server, *args], timeout, check=check, env=self.adb_environment)

    def guarded(self, script):
        """Runs only in the guest that this run started, checked in the same shell."""
        return f'[ "$(getprop ro.boot.punchlab)" = {self.token} ] || exit {STRANGER}; {script}'

    def sh(self, script, timeout=120, check=True):
        code, out = self.adb("-s", self.bridge.serial, "shell", self.guarded(script), timeout=timeout)
        if code == STRANGER:
            raise Failed("THIS IS NOT THE GUEST OF THIS RUN. The command did not run")
        if check and code:
            raise Failed(f"the guest answered {code}: {script[:200]}: {out[-2000:]}")
        return out

    @property
    def instance(self):
        return (self.volume.point if self.volume else self.disks) / "instance"

    def live(self):
        (folder,) = self.instance.glob("disks-*")
        return folder

    def boot(self):
        self.limits.check()
        if self.volume:
            self.volume.check()
        self.instance.mkdir(mode=0o700, exist_ok=True)
        run = self.sockets / "run"
        remove_tree(str(run))
        run.mkdir(mode=0o700)
        command = [self.args.engine, "cuttlefish", self.args.images, "--instance", self.instance, "--runtime", run,
                   "--support-dir", self.disks / "support", "--properties", self.disks / "token.prop",
                   "--data-size-gib", "32", "--cpus", "4", "--mem", "4096", "--no-microphone", "--exit-on-reboot",
                   "--return-free-space"]
        with self.lock:
            self.limits.check()
            self.engine, self.engine_row = self.spawn(command, "engine.log", f"--runtime {run}", memory=True)
        began, rooted, asked = time.monotonic(), False, False
        while time.monotonic() - began < 420:
            self.limits.check()
            if self.engine.poll() is not None:
                raise Failed(f"the engine ended with {self.engine.returncode} while Android booted")
            if not asked and (run / "control.sock").exists():
                # Early, so that also an engine that never gets further leaves nothing.
                with contextlib.suppress(OSError):
                    self.learn_names()
                    asked = True
            self.adb("-s", self.bridge.serial, "connect", self.bridge.serial)
            # Only questions until the guest has shown the token. Before that nothing else is sent.
            code, out = self.adb("-s", self.bridge.serial, "shell",
                                 "getprop ro.boot.punchlab; getprop sys.boot_completed; id -u")
            lines = out.split("\n") if code == 0 else []
            if len(lines) >= 3 and lines[1].strip() == "1":
                if lines[0].strip() != self.token:
                    raise Failed("the guest does not show this run's token, so it gets no commands")
                if lines[2].strip() == "0":
                    self.learn_names()
                    self.note("Android is up and showed the token", engine=self.engine.pid)
                    return round(time.monotonic() - began)
                if not rooted:
                    # adbd can restart before the root client sees the disconnect.
                    # Only the token and uid on the next connection establish success.
                    try:
                        self.adb("-s", self.bridge.serial, "root", timeout=5)
                    except CommandTimeout:
                        self.note("adb root timed out, checking uid after reconnect")
                    rooted = True
            self.pause(1)
        raise Failed("Android did not boot in 7 minutes")

    def learn_names(self):
        """Writes down the shared memory that the engine says it has. macOS
        has no way to list it. The engine makes some for a display only while
        somebody watches it, which this script never does."""
        heard = b""
        with self.control("subscribe none") as events:
            events.settimeout(0.5)
            with contextlib.suppress(socket.timeout):
                while len(heard) < 1 << 16:
                    data = events.recv(4096)
                    if not data:
                        break
                    heard += data
        names = re.findall(rf"shm:(/avo\.{self.engine.pid}\.[\w.]+)$", heard.decode(errors="replace"), re.M)
        with open(self.home.left[self.engine_row]["pidfile"] + ".names", "a") as file:
            file.write("".join(name + "\n" for name in names))
            file.flush()
            os.fsync(file.fileno())

    def power_off(self):
        self.sh("sync; reboot -p", check=False)
        for _ in range(120):
            if self.engine.poll() is not None:
                break
            self.pause(1)
        else:
            raise Failed("Android did not power off in 2 minutes")
        self.limits.check()
        if self.engine.returncode:
            raise Failed(f"the engine ended with {self.engine.returncode}")
        self.home.remove(self.home.left[self.engine_row])

    def kill(self):
        with self.lock:
            if self.engine.poll() is None:
                self.engine.kill()
            self.engine.wait()
        self.home.remove(self.home.left[self.engine_row])

    def control(self, line):
        connection = socket.socket(socket.AF_UNIX)
        connection.settimeout(5)
        connection.connect(str(self.sockets / "run/control.sock"))
        connection.sendall(line.encode() + b"\n")
        return connection

    def mark(self):
        """What was punched before the step that `stats` is about. The engine
        counts from its start, and Android also discards while it boots."""
        self.punched = self.disk_stats()["punched_bytes"]

    def stats(self):
        """Discard may run after trim returns. Keep checking the live engine
        until it has punched more than `mark` saw."""
        started = time.monotonic()
        deadline = started + 120
        while True:
            found = self.disk_stats()
            now = time.monotonic()
            waited = round(now - started, 3)
            self.note("punch check", wait_seconds=waited, **found)
            if found["punched_bytes"] > self.punched:
                return dict(found, wait_seconds=waited, punched_before=self.punched)
            if now >= deadline:
                raise Failed(f"nothing more was punched after {waited} seconds")
            self.pause(min(5, deadline - now))

    def disk_stats(self):
        with self.control("stats") as connection, connection.makefile() as reply:
            words = dict(word.split("=", 1) for word in reply.readline().split() if word.startswith("disk."))
        names = ("discards", "punched_bytes", "punch_errors", "punch_unsupported", "punch_us", "punch_max_us")
        missing = [name for name in names if "disk." + name not in words]
        if missing:
            raise Failed(f"this engine does not count {missing}. Build it from a series with `measured`")
        found = {name: int(words["disk." + name]) for name in names}
        if found["punch_errors"] or found["punch_unsupported"]:
            raise Failed(f"punches failed: {found}")
        return found

    def put(self, name, mib):
        """Random bytes. The sum is of what was sent, not of what is read back."""
        out = self.sh(f"set -o pipefail; dd if=/dev/urandom bs=1048576 count={mib} 2>/dev/null | "
                      f"tee {self.guest}/{name} | sha256sum", timeout=1800)
        self.sums[name] = out.split()[0]

    def churn(self):
        """Writes, deletes most of it, and puts kept files where others were."""
        self.mark()
        half, small = self.args.churn_mib // 2, f"{self.guest}/small"
        self.sh(f"rm -rf {small}; mkdir {small}; i=0; while [ $i -lt {half // 4} ]; do "
                f"head -c 4194304 /dev/urandom > {self.guest}/gone$i; head -c 65536 /dev/urandom > {small}/$i; "
                f"i=$((i+1)); done; sync; rm {self.guest}/gone*", timeout=1800)
        for _ in range(half // KEEP):
            name = self.random.choice(sorted(name for name in self.sums if name.startswith("keep")))
            self.sh(f"rm {self.guest}/{name}")
            self.put(name, KEEP)
        self.trim()

    def trim(self):
        self.sh("sync; sm fstrim", timeout=1800)

    def verify_files(self):
        listed = self.sh(f"cd {self.guest} && sha256sum {' '.join(sorted(self.sums))}", timeout=1800, check=False)
        found = {words[1]: words[0] for words in map(str.split, listed.splitlines()) if len(words) == 2}
        wrong = [name for name, total in sorted(self.sums.items()) if found.get(name) != total]
        if wrong:
            raise Failed(f"FILES CHANGED: {wrong}")

    def verify(self):
        """Check retained files across a clean boot. Android may skip a full scan."""
        self.verify_files()
        self.power_off()
        self.boot()
        kernel = self.instance / "kernel.log"
        lines = [line for line in kernel.read_text(errors="replace").splitlines()
                 if "fsck.f2fs:" in line]
        with open(self.home.path / "fsck.log", "a") as log:
            print(*lines, sep="\n", file=log)
        states = [line for line in lines if "checkpoint state =" in line]
        failures = [line for line in lines if re.search(r"\[Fail\]|\[ASSERT\]|\[FIX\]|Fixing |returned status", line)]
        if failures:
            raise Failed("fsck.f2fs: " + "; ".join(failures))
        if (len(states) != 1 or "unmount" not in states[0].split()
                or not any("Info: No error was reported" in line for line in lines)):
            raise Failed("fsck.f2fs: expected one clean unmount and no error at boot")
        self.verify_files()

    def first(self):
        """Without a clean result before any punch, no later one means anything."""
        took = self.boot()
        self.sh(f"mkdir {self.guest}")
        for i in range(self.args.keep_mib // KEEP):
            self.put(f"keep{i}", KEEP)
        self.sh("sync")
        self.verify()
        self.note("baseline is clean", checked="unmount and file hashes", boot_seconds=took, seed=self.args.seed, gb=round(self.limits.used(), 2))

    def cycle(self, number, what="cycle", **more):
        self.note(what, n=number, of=self.args.cycles, gb=round(self.limits.used(), 2), **more)

    # ---- the plans
    def soak(self):
        self.first()
        self.power_off()
        for number in range(1, self.args.cycles + 1):
            took = self.boot()
            self.verify()  # what the cycle before this one left
            self.churn()
            stats = self.stats()
            self.power_off()
            size = (self.live() / "userdata.img").stat().st_blocks * 512 >> 20
            self.cycle(number, boot_seconds=took, disk_mib=size, **stats)
        self.boot()
        self.verify()
        self.power_off()

    def kills(self):
        self.first()
        self.power_off()
        for number in range(1, self.args.cycles + 1):
            self.boot()
            timer = threading.Timer(self.random.uniform(5, 20), self.stop_writing)
            timer.start()
            try:
                files = self.load(number)
            finally:
                timer.join()
            self.limits.check()
            if self.engine.wait() != -signal.SIGKILL:
                raise Failed(f"the engine ended with {self.engine.returncode} before it was killed")
            self.kill()
            if not files:
                raise Failed("no file was synced before the kill")
            self.boot()
            self.verify()
            self.mark()
            self.sh(f"rm -f {self.guest}/run*")
            self.sums = {name: total for name, total in self.sums.items() if name.startswith("keep")}
            self.trim()
            stats = self.stats()
            self.power_off()
            self.cycle(number, "kill", files=files, **stats)

    def load(self, number):
        """Writes, syncs and deletes until the engine is killed. This side
        decides every step, so it knows what the guest had finished: a file
        counts once its sync has come back, and until its removal is sent."""
        done = 0
        try:
            while True:
                name = f"run{number}x{done}"
                self.put(name, 8)
                total = self.sums.pop(name)
                self.sh("sync")
                self.sums[name] = total
                done += 1
                if done > 6:
                    old = f"run{number}x{done - 7}"
                    del self.sums[old]
                    self.sh(f"rm {self.guest}/{old}")
                if done % 6 == 0:
                    self.trim()
        except Failed:
            self.limits.check()
            # adb can notice a moment before the process is gone.
            for _ in range(50):
                if self.engine.poll() is not None:
                    return done
                time.sleep(0.1)
            raise

    def clone_disk(self, source, target):
        room, taken = free_bytes(source.parent), source.stat().st_blocks * 512
        try:
            clone_file(source, target)
        except OSError as why:
            raise Failed(f"{source.name} cannot be cloned, and a copy proves nothing: {why}")
        if room - free_bytes(source.parent) > taken / 2 + (64 << 20):
            raise Failed(f"{target} took the room of a copy, so it is no clone")

    def digest(self, folder):
        sums = {}
        for name in DATA:
            total = hashlib.sha256()
            with open(folder / name, "rb") as file:
                while True:
                    self.limits.check()
                    block = file.read(8 << 20)
                    if not block:
                        break
                    total.update(block)
            sums[name] = total.hexdigest()
        return sums

    def clone(self):
        """What an update and going back do to the data disks, by hand."""
        self.first()
        self.power_off()
        kept, live = self.disks / "kept", self.live()
        kept.mkdir(mode=0o700)
        for name in DATA:
            self.clone_disk(live / name, kept / name)
        before, sums = self.digest(kept), dict(self.sums)
        for number in range(1, self.args.cycles + 1):
            self.boot()
            self.churn()
            stats = self.stats()
            self.power_off()
            self.cycle(number, **stats)
        if self.digest(kept) != before:
            raise Failed("THE KEPT COPY CHANGED")
        for name in DATA:
            (live / name).unlink()
            self.clone_disk(kept / name, live / name)
        self.sums = sums
        self.boot()
        self.verify()
        self.power_off()
        if self.digest(kept) != before:
            raise Failed("THE KEPT COPY CHANGED after going back")

    def hear(self, events, wanted):
        """Waits up to 5 minutes for an event."""
        until, heard = time.monotonic() + 300, b""
        while time.monotonic() < until:
            self.limits.check()
            with contextlib.suppress(socket.timeout):
                data = events.recv(4096)
                if not data:
                    break
                heard += data
                if wanted in heard.split(b"\n")[:-1]:
                    return
        raise Failed(f"the engine never said {wanted.decode()!r}")

    def full(self):
        self.volume = Volume(self, self.args.image_gb)
        self.first()
        for number in range(1, self.args.cycles + 1):
            for end in ("free space", "force quit"):
                self.churn()
                with self.control("subscribe none") as events:
                    filler, wrote = self.volume.fill(), []

                    def late():
                        try:
                            self.put("late", LATE)
                            self.sh("sync", timeout=600)
                            wrote.append(True)
                        except Failed as why:
                            wrote.append(why)
                    writer = threading.Thread(target=late, daemon=True)
                    writer.start()
                    self.hear(events, b"disk full on")
                    self.note("disk full on")
                    self.pause(15)
                    if end == "force quit":
                        self.kill()
                        writer.join(60)
                        self.volume.empty(filler)
                        self.sums.pop("late", None)  # nobody promised that one
                        self.boot()
                    else:
                        self.volume.empty(filler)
                        self.hear(events, b"disk full off")
                        self.note("disk full off")
                        writer.join(1800)
                        if wrote != [True]:
                            raise Failed(f"the write that waited did not finish: {wrote}")
                stats = {} if end == "force quit" else self.stats()
                self.verify()
                self.power_off()
                self.boot()
                self.verify()
                self.sums.pop("late", None)
                self.sh(f"rm -f {self.guest}/late")
                self.cycle(number, "full", end=end, **stats)
        self.power_off()

    def probe(self):
        """Whether a volume in a disk image can be filled and freed again for
        a known price. There is no Android in it."""
        self.volume = Volume(self, PROBE_MB / 1000)
        for number, end in enumerate(("while it waits", "after a kill"), 1):
            with self.limits.step(f"fill {number}", PROBE_MB * 1.2) as written:
                late, name = self.volume.make(f"late-{number}"), f"filler-{secrets.token_hex(8)}"
                filler, began = self.volume.make(name), time.monotonic()
                with Writer(self, "fill", filler) as writer:
                    asked = 0
                    while True:
                        self.limits.look()
                        what, count = writer.ask()
                        if what == "full":
                            break
                        asked += count
                        if asked > PROBE_MB * 10 ** 6:
                            raise Failed(f"{asked} bytes went into a volume of {PROBE_MB} MB")
                    took, left = round(time.monotonic() - began, 1), free_bytes(self.volume.point)
                    self.note("the volume is full", n=number, asked=asked, host=written(), seconds=took, left=left)
                with Writer(self, "wait", late) as waiter:
                    refused = [waiter.answer() for _ in range(20)]
                    if any(what != "refused" for what, _ in refused):
                        raise Failed(f"a block went onto the full volume after {len(refused)} tries: {refused[-1]}")
                    if end == "after a kill":
                        waiter.child.kill()
                        waiter.child.wait()
                    os.close(filler)
                    try:
                        os.unlink(name, dir_fd=self.volume.folder)
                    except OSError as why:
                        raise Failed(f"the full volume does not let go of a file: {why}")
                    freed = time.monotonic()
                    with Writer(self, "wait", late) if end == "after a kill" else contextlib.nullcontext(waiter) as waiter:
                        while (answer := waiter.answer())[0] == "refused":
                            self.limits.check()
                            if time.monotonic() - freed > 60:
                                raise Failed("no room came back within a minute after the delete")
                    self.note("there is room again", n=number, end=end, seconds=round(time.monotonic() - freed, 2),
                              left=free_bytes(self.volume.point))
                os.close(late)
            self.note("probed", n=number, gb=round(self.limits.used(), 3))

    def planned_gb(self):
        """What the plan writes in the guest. `kill` writes as fast as it can."""
        if self.args.plan == "probe":
            return 2 * PROBE_MB / 1000
        each = {"soak": self.args.churn_mib, "clone": self.args.churn_mib, "full": 2 * (self.args.churn_mib + LATE), "kill": 0}
        return (self.args.keep_mib + self.args.cycles * each[self.args.plan]) * (1 << 20) / GB

    def go(self):
        code, why = 1, None
        try:
            self.note("started", planned_gb=round(self.planned_gb(), 1), cap_gb=self.args.cap_gb, hours=self.args.hours)
            if self.args.plan == "probe":
                self.home.will_make("disks", path=str(self.disks))
                self.disks.mkdir(mode=0o700)
                self.limits = Limits(self.args, self.home.path, self.stop_writing)
                self.probe()
            else:
                self.start()
                {"soak": self.soak, "kill": self.kills, "clone": self.clone, "full": self.full}[self.args.plan]()
        except KeyboardInterrupt:
            why = "interrupted"
        except Refused as refusal:
            code, why = 2, refusal
        except Exception as error:
            why = error if isinstance(error, (Failed, OSError)) else repr(error)
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, signal.SIG_IGN)
        clean = self.finish(passed=why is None)
        if self.limits:
            # Whatever broke because the engine had to end, the limit is the
            # reason. And it counts what was written until here.
            reached, used = self.limits.last_word()
            if reached:
                code, why = 1, reached
            self.note("written to this Mac's disks", gb=None if used is None else round(used, 2),
                      minutes=round((time.monotonic() - self.limits.began) / 60))
        if why is None and not clean:
            why = "something is still there. Run cleanup"
        if why is None:
            self.note("PASSED")
            return 0
        if self.disks.exists():
            self.note("the disks are kept for a look", disks=str(self.disks))
        self.note(f"{'REFUSED' if code == 2 else 'FAILED'}: {why}")
        return code

    def finish(self, passed):
        """Ends and removes everything outside the folder, and after a pass
        the disks too. The logs and results stay."""
        if self.engine and self.engine.poll() is None:
            # A start can fail before anybody has asked.
            with contextlib.suppress(OSError, KeyError):
                self.learn_names()
        for process in (self.engine, self.adb_server):
            if process:
                if process.poll() is None:
                    process.kill()
                with contextlib.suppress(subprocess.TimeoutExpired):  # the record says if it stays
                    process.wait(30)
        if self.bridge:
            self.bridge.close()
        if self.volume:
            with contextlib.suppress(OSError, AttributeError):
                self.volume.close()
        if self.limits:
            self.limits.meter.leaving = True
        clean = self.home.clean(say=lambda line: line.startswith("STILL") and self.note(line))
        if passed and clean:
            for row in list(self.home.left.values()):
                if row.get("path") == str(self.disks):
                    try:
                        self.home.remove(row)
                    except (Failed, OSError) as why:
                        clean = False
                        self.note(f"STILL THERE: disks {self.disks}: {why}")
        return clean


def arguments():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    plans = parser.add_subparsers(dest="plan", required=True)
    for plan in ("soak", "kill", "clone", "full", "probe", "cleanup"):
        sub = plans.add_parser(plan)
        sub.add_argument("--home", default="~/punch-lab", help="the private folder for everything (default: %(default)s)")
        if plan == "cleanup":
            sub.add_argument("--disks", action="store_true", help="also remove the disks of runs that failed")
            continue
        if plan == "probe":
            sub.set_defaults(cap_gb=0.7, hours=0.25, floor_gb=20.0, seed=0)
            continue
        for name in ("engine", "images", "adb"):
            sub.add_argument("--" + name, required=True)
        for name, kind, default in (("cycles", int, 1), ("churn-mib", int, 512), ("keep-mib", int, 1024),
                                    ("cap-gb", float, 10), ("hours", float, 1), ("floor-gb", float, 20),
                                    ("image-gb", int, 24), ("vsock-port", int, 5555),
                                    ("seed", int, secrets.randbelow(1 << 31))):
            sub.add_argument("--" + name, type=kind, default=default)
    sub = plans.add_parser("memory")
    sub.add_argument("pid", type=int)
    sub.add_argument("--remove", action="store_true")
    args = parser.parse_args()
    if args.plan not in ("cleanup", "memory", "probe"):
        for name in ("cycles", "churn_mib", "keep_mib", "cap_gb", "hours", "floor_gb", "image_gb"):
            if not getattr(args, name) > 0:
                parser.error(f"--{name.replace('_', '-')} must be more than 0")
        if args.churn_mib < 2 * KEEP or args.keep_mib < KEEP:
            parser.error(f"--churn-mib is at least {2 * KEEP} and --keep-mib at least {KEEP}")
        for name in ("engine", "images", "adb"):
            path = Path(getattr(args, name)).expanduser().resolve()
            if not path.exists():
                parser.error(f"--{name}: {path} is not there")
            setattr(args, name, path)
    return args


def memory(pid, remove):
    if pid <= 1 or pid in processes():
        print(f"REFUSED: a process has the number {pid} now, and the memory can be its own", file=sys.stderr)
        return 2
    for name in shared_memory(pid):
        if remove:
            unlink_shared_memory([name])
        print("removed:" if remove else "found:", name)
    return 0


def main():
    args = arguments()
    if args.plan == "memory":
        return memory(args.pid, args.remove)

    def interrupted(*_):
        raise KeyboardInterrupt
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, interrupted)
    try:
        home = Home(args.home)
        if args.plan == "cleanup":
            return 0 if home.clean(disks=args.disks) else 1
        if home.leftovers():
            kinds = sorted({row["kind"] for row in home.leftovers()})
            raise Refused(f"an earlier run left {', '.join(kinds)} behind. Run cleanup first")
        lab = Lab(home, args)
        if lab.planned_gb() > args.cap_gb:
            raise Refused(f"this plan writes {lab.planned_gb():.1f} GB in the guest alone, and the cap is {args.cap_gb:g} GB")
        if free_bytes(home.path) < args.floor_gb * GB:
            raise Refused(f"less than {args.floor_gb:g} GB are free")
        block_devices()
    except (Refused, Failed, OSError, subprocess.SubprocessError) as why:
        print(f"REFUSED: {why}", file=sys.stderr)
        return 2
    return lab.go()


if __name__ == "__main__":
    sys.exit(main())
