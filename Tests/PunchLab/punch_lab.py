#!/usr/bin/env python3
"""Tests hole punching in Android's data disk with a real guest on a Mac.

  punch_lab.py soak|kill|clone|full --engine FILE --images DIR --adb FILE
  punch_lab.py cleanup [--disks]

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
import shutil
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
STRANGER = 97  # exit status of a guest command that did not find the token
GB = 10 ** 9


class Failed(Exception):
    """A check failed."""


class Over(Failed):
    """A limit was reached."""


class Refused(Exception):
    """Nothing was started."""


# ---- this Mac, in one place for the tests to replace

def written_bytes():
    """What this Mac has written to all its disks since it started."""
    found = re.findall(r'"Bytes \(Write\)"=(\d+)', subprocess.run(
        ["ioreg", "-r", "-w0", "-c", "IOBlockStorageDriver"], capture_output=True, text=True, timeout=20).stdout)
    if not found:
        raise Over("ioreg does not say how much was written")
    return sum(map(int, found))


def free_bytes(path):
    space = os.statvfs(path)
    return space.f_bavail * space.f_frsize


def device(path):
    return os.lstat(path).st_dev


def allocate(file, size):
    """Takes the room for `size` bytes without writing them."""
    # struct fstore with F_ALLOCATEALL and F_PEOFPOSMODE, for F_PREALLOCATE.
    class Store(ctypes.Structure):
        _fields_ = [("flags", ctypes.c_uint32), ("mode", ctypes.c_int32), ("offset", ctypes.c_int64),
                    ("length", ctypes.c_int64), ("allocated", ctypes.c_int64)]
    fcntl.fcntl(file, 42, bytes(Store(4, 3, 0, size, 0)))
    os.ftruncate(file, size)


def unlink_shared_memory(pid):
    """What an engine that was killed leaves: frames of 16 displays and sound."""
    unlink = ctypes.CDLL(None).shm_unlink
    names = [f"/avo.{pid}.audio"] + [f"/avo.{pid}.{display}.{i}" for display in range(16) for i in range(256)]
    return sum(unlink(name.encode()) == 0 for name in names)


def command_of(pid):
    return subprocess.run(["ps", "-ww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout


def mounted_image(point):
    """The disk image that is mounted at `point`."""
    out = subprocess.run(["hdiutil", "info", "-plist"], capture_output=True, timeout=60)
    if out.returncode:
        raise Failed("hdiutil info failed")
    for image in plistlib.loads(out.stdout).get("images", []):
        for entity in image.get("system-entities", []):
            if entity.get("mount-point") and os.path.realpath(entity["mount-point"]) == os.path.realpath(point):
                return os.path.realpath(image["image-path"])
    return None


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
                if kind == "disks" and mounted_image(path / "volume"):
                    raise Failed(f"a volume is still mounted in {path}")
                shutil.rmtree(path)
        else:
            raise Failed(f"the record has an unknown kind: {kind}")
        self.gone(row["id"])

    @staticmethod
    def end_process(row):
        try:
            pid = int(Path(row["pidfile"]).read_text())
        except (FileNotFoundError, ValueError):
            return  # it never ran
        if pid <= 1:
            return
        command = command_of(pid)
        if command and row["mark"] not in command:
            return  # ours ended, and the number is somebody else's now
        if command:
            os.kill(pid, signal.SIGKILL)
            for _ in range(100):
                if row["mark"] not in command_of(pid):
                    break
                time.sleep(0.1)
            else:
                raise Failed(f"process {pid} does not end")
        if row.get("memory"):
            unlink_shared_memory(pid)

    def clean(self, disks=False, say=print):
        """Everything in the record, the newest first. Disks only if asked."""
        failed = False
        for row in sorted(self.left.values(), key=lambda row: -row["id"]):
            what = " ".join(str(row.get(key, "")) for key in ("kind", "path", "point", "mark", "name")).strip()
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
    if mounted_image(row["point"]) != row["image"]:
        return
    for force in ([], ["-force"]):
        subprocess.run(["hdiutil", "detach", "-quiet", *force, row["point"]], timeout=120)
        if mounted_image(row["point"]) is None:
            return
    raise Failed(f"{row['point']} is still mounted")


class Limits:
    """Ends the work the moment a limit is reached, also within a cycle."""

    def __init__(self, args, folder, stop):
        self.cap, self.hours, self.floor, self.folder, self.stop = args.cap_gb, args.hours, args.floor_gb, folder, stop
        self.began, self.before, self.why = time.monotonic(), written_bytes(), None
        # Data that macOS has not written yet does not count yet, so stop early.
        self.margin = min(1.0, self.cap / 10)
        self.end = threading.Event()
        self.thread = threading.Thread(target=self.watch, daemon=True)
        self.thread.start()

    def used(self):
        return (written_bytes() - self.before) / GB

    def reached(self, margin):
        used = self.used()
        if used > self.cap - margin:
            return f"{used:.1f} GB written, the cap is {self.cap:g} GB"
        if time.monotonic() - self.began > self.hours * 3600:
            return f"it took longer than {self.hours:g} hours"
        if free_bytes(self.folder) < self.floor * GB:
            return f"less than {self.floor:g} GB free on this Mac"
        return None

    def watch(self):
        while not self.end.wait(1):
            try:
                self.why = self.reached(self.margin)
            except Exception as error:  # a limit that nobody can check is reached
                self.why = f"cannot check the limits: {error!r}"
            if self.why:
                self.stop()
                return

    def check(self):
        if self.why:
            raise Over(self.why)

    def close(self):
        """The last word: what was written after the last look counts too."""
        self.end.set()
        self.thread.join(30)
        self.why = self.why or self.reached(0)
        self.check()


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
            raise Refused(f"full needs {size_gb + lab.args.floor_gb:g} GB free, and {room / GB:.0f} GB are")
        self.lab, self.image, self.point = lab, folder / "volume.sparseimage", folder / "volume"
        self.point.mkdir(mode=0o700)
        self.around = device(folder)
        # The image cannot grow past its size, whatever is written into it.
        lab.run(["hdiutil", "create", "-quiet", "-size", f"{size_gb * GB // 512}b", "-type", "SPARSE", "-fs", "APFS",
                 "-volname", "PUNCHLAB", self.image], 120)
        lab.home.will_make("mount", image=os.path.realpath(self.image), point=str(self.point))
        lab.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", self.point, self.image], 120)
        if mounted_image(self.point) != os.path.realpath(self.image) or device(self.point) == self.around:
            raise Failed("the volume is not mounted where it should be")
        self.device = device(self.point)
        self.folder = os.open(self.point, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.marker = "marker-" + lab.token
        os.close(os.open(self.marker, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.folder))
        self.check()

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
        size = free_bytes(self.point) - LEAVE
        if not 0 < size <= self.lab.args.image_gb * GB:
            raise Failed(f"the volume says that {size + LEAVE} bytes are free, which cannot be")
        name = "filler-" + secrets.token_hex(8)
        row = self.lab.home.will_make("filler", image=os.path.realpath(self.image), point=str(self.point), name=name)
        # Through the open folder: this cannot land on another volume, even if ours goes now.
        file = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.folder)
        try:
            allocate(file, size)
        finally:
            os.close(file)
        return row, name

    def empty(self, filler):
        row, name = filler
        os.unlink(name, dir_fd=self.folder)
        self.lab.home.gone(row)

    def close(self):
        os.close(self.folder)


class Lab:
    def __init__(self, home, args):
        self.home, self.args = home, args
        self.token = secrets.token_hex(8)
        self.engine = self.adb_server = self.volume = self.bridge = self.limits = None
        self.engines, self.sums, self.lock = 0, {}, threading.Lock()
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
        # An adb server of our own, which looks for no other device. Nothing
        # that the owner's adb knows can be reached through it.
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.server = f"tcp:localhost:{probe.getsockname()[1]}"
        self.adb_environment = {**os.environ, "HOME": str(self.disks / "adb-home"),
                                "ADB_LOCAL_TRANSPORT_MAX_PORT": "5553", "ADB_MDNS_AUTO_CONNECT": "none"}
        for name in ("ANDROID_SERIAL", "ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_PORT", "ANDROID_USER_HOME"):
            self.adb_environment.pop(name, None)
        self.adb_server = self.spawn(
            [self.args.adb, "-L", self.server, "--one-device", "punchlab-none", "server", "nodaemon"],
            "adb.log", mark=self.server, env=self.adb_environment)
        address = ("127.0.0.1", int(self.server.rsplit(":", 1)[1]))
        for _ in range(100):
            if self.adb_server.poll() is not None:
                raise Failed("adb's server did not start. This needs platform-tools with --one-device. See adb.log")
            with contextlib.suppress(OSError):
                socket.create_connection(address, 1).close()
                return
            time.sleep(0.1)
        raise Failed("adb's server does not answer")

    def spawn(self, command, log, mark, memory=False, **more):
        """Starts a process whose number is in a file before it does anything."""
        self.engines += 1
        pidfile = self.disks / f"process-{self.engines}.pid"
        self.home.will_make("process", pidfile=str(pidfile), mark=mark, memory=memory)
        with open(self.home.path / log, "a") as output:
            return subprocess.Popen(["/bin/sh", "-c", 'echo $$ > "$0" && exec "$@"', pidfile, *map(str, command)],
                                    stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT, **more)

    def stop_writing(self):
        """A limit was reached. This disk is disposable, so no goodbye."""
        with self.lock:
            if self.engine and self.engine.poll() is None:
                self.engine.kill()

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
                        raise Failed(f"{command[0]} took longer than {timeout} seconds: {command[-1]}")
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
    def adb_command(self, *args):
        # Without its server an adb client would start one that nobody ends.
        if self.adb_server.poll() is not None:
            raise Failed("adb's server ended")
        return [self.args.adb, "-L", self.server, "-s", self.bridge.serial, *args]

    def guarded(self, script):
        """Runs only in the guest that this run started, checked in the same shell."""
        return f'[ "$(getprop ro.boot.punchlab)" = {self.token} ] || exit {STRANGER}; {script}'

    def sh(self, script, timeout=120, check=True):
        code, out = self.run(self.adb_command("shell", self.guarded(script)), timeout, check=False, env=self.adb_environment)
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
        shutil.rmtree(run)
        run.mkdir(mode=0o700)
        command = [self.args.engine, "cuttlefish", self.args.images, "--instance", self.instance, "--runtime", run,
                   "--support-dir", self.disks / "support", "--properties", self.disks / "token.prop",
                   "--data-size-gib", "32", "--cpus", "4", "--mem", "4096", "--no-microphone", "--exit-on-reboot",
                   "--return-free-space"]
        with self.lock:
            self.limits.check()
            self.engine = self.spawn(command, "engine.log", mark=str(run), memory=True)
        began, rooted = time.monotonic(), False
        while time.monotonic() - began < 420:
            self.limits.check()
            if self.engine.poll() is not None:
                raise Failed(f"the engine ended with {self.engine.returncode} while Android booted")
            self.run(self.adb_command("connect", self.bridge.serial), 30, check=False, env=self.adb_environment)
            # Only questions until the guest has shown the token. Before that nothing else is sent.
            code, out = self.run(self.adb_command("shell", "getprop ro.boot.punchlab; getprop sys.boot_completed; id -u"),
                                 30, check=False, env=self.adb_environment)
            lines = out.split("\n") if code == 0 else []
            if len(lines) >= 3 and lines[1].strip() == "1":
                if lines[0].strip() != self.token:
                    raise Failed("the guest does not show this run's token, so it gets no commands")
                if lines[2].strip() == "0":
                    return round(time.monotonic() - began)
                if not rooted:
                    self.run(self.adb_command("root"), 30, check=False, env=self.adb_environment)
                    rooted = True
            self.pause(1)
        raise Failed("Android did not boot in 7 minutes")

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

    def kill(self):
        with self.lock:
            if self.engine.poll() is None:
                self.engine.kill()
            self.engine.wait()
        unlink_shared_memory(self.engine.pid)

    def control(self, line):
        connection = socket.socket(socket.AF_UNIX)
        connection.settimeout(5)
        connection.connect(str(self.sockets / "run/control.sock"))
        connection.sendall(line.encode() + b"\n")
        return connection

    def stats(self):
        with self.control("stats") as connection, connection.makefile() as reply:
            words = dict(word.split("=", 1) for word in reply.readline().split() if word.startswith("disk."))
        names = ("discards", "punched_bytes", "punch_errors", "punch_unsupported", "punch_us", "punch_max_us")
        missing = [name for name in names if "disk." + name not in words]
        if missing:
            raise Failed(f"this engine does not count {missing}. Build it from a series with `measured`")
        found = {name: int(words["disk." + name]) for name in names}
        if found["punch_errors"] or found["punch_unsupported"]:
            raise Failed(f"punches failed: {found}")
        if not found["punched_bytes"]:
            raise Failed("nothing was punched, so this proves nothing")
        return found

    def put(self, name, mib):
        """Random bytes. The sum is of what was sent, not of what is read back."""
        out = self.sh(f"set -o pipefail; dd if=/dev/urandom bs=1048576 count={mib} 2>/dev/null | "
                      f"tee {self.guest}/{name} | sha256sum", timeout=1800)
        self.sums[name] = out.split()[0]

    def churn(self):
        """Writes, deletes most of it, and puts kept files where others were."""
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

    def verify(self):
        listed = self.sh(f"cd {self.guest} && sha256sum {' '.join(sorted(self.sums))}", timeout=1800, check=False)
        found = {words[1]: words[0] for words in map(str.split, listed.splitlines()) if len(words) == 2}
        wrong = [name for name, total in sorted(self.sums.items()) if found.get(name) != total]
        if wrong:
            raise Failed(f"FILES CHANGED: {wrong}")
        self.fsck()

    def fsck(self):
        """fsck.f2fs refuses a mounted disk. Freeze /data, and let it read the
        same blocks through a read-only loop device. It changes nothing."""
        self.sh("stop; sync")
        try:
            out = self.sh(
                "set -e; dev=$(readlink -f $(awk '$2==\"/data\" && $3==\"f2fs\" {print $1; exit}' /proc/mounts)); "
                "loop=$(losetup -f); toybox fsfreeze -f /data; trap 'losetup -d $loop; toybox fsfreeze -u /data' EXIT; "
                "echo 3 > /proc/sys/vm/drop_caches; losetup -r $loop $dev; "
                "set +e; fsck.f2fs --dry-run -f $loop 2>&1; echo status=$?", timeout=1800)
        finally:
            with contextlib.suppress(Failed):
                self.sh("start", check=False)
        with open(self.home.path / "fsck.log", "a") as log:
            log.write(f"---- {self.token}\n{out}")
        if "status=0" not in out.split() or "[Fail]" in out or "[Ok..]" not in out:
            raise Failed("fsck.f2fs: " + "; ".join(
                line.strip() for line in out.splitlines() if re.search("Fail|status|ASSERT", line)))

    def first(self):
        """Without a clean result before any punch, no later one means anything."""
        took = self.boot()
        self.sh(f"mkdir {self.guest}")
        for i in range(self.args.keep_mib // KEEP):
            self.put(f"keep{i}", KEEP)
        self.sh("sync")
        self.verify()
        self.note("baseline is clean", boot_seconds=took, seed=self.args.seed)

    def cycle(self, number, what="cycle", **more):
        self.note(what, n=number, of=self.args.cycles, gb=round(self.limits.used(), 1), **more)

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
            self.run(["cp", "-c", live / name, kept / name], 120)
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
            self.run(["cp", "-c", kept / name, live / name], 120)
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
                        writer.join(1800)
                        if wrote != [True]:
                            raise Failed(f"the write that waited did not finish: {wrote}")
                self.verify()
                stats = {} if end == "force quit" else self.stats()
                self.power_off()
                self.boot()
                self.verify()
                self.sums.pop("late", None)
                self.sh(f"rm -f {self.guest}/late")
                self.cycle(number, "full", end=end, **stats)
        self.power_off()

    def planned_gb(self):
        """What the plan writes in the guest. `kill` writes as fast as it can."""
        each = {"soak": self.args.churn_mib, "clone": self.args.churn_mib, "full": 2 * (self.args.churn_mib + LATE), "kill": 0}
        return (self.args.keep_mib + self.args.cycles * each[self.args.plan]) * (1 << 20) / GB

    def go(self):
        code = 1
        try:
            self.note("started", planned_gb=round(self.planned_gb(), 1), cap_gb=self.args.cap_gb, hours=self.args.hours)
            self.start()
            {"soak": self.soak, "kill": self.kills, "clone": self.clone, "full": self.full}[self.args.plan]()
            self.limits.close()
            code = 0
        except KeyboardInterrupt:
            self.note("FAILED: interrupted")
        except Refused as why:
            self.note(f"REFUSED: {why}")
            code = 2
        except Exception as why:
            # Whatever broke because the engine had to end, the limit is the reason.
            reason = why if isinstance(why, (Failed, OSError)) else repr(why)
            self.note(f"FAILED: {self.limits and self.limits.why or reason}")
        finally:
            for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(number, signal.SIG_IGN)
            clean = self.finish()
        if code == 0 and not clean:
            self.note("FAILED: something is still there. Run cleanup")
            code = 1
        elif code == 0:
            self.note("PASSED")
        else:
            self.note("the disks are kept for a look", disks=str(self.disks))
        return code, clean

    def finish(self):
        if self.limits:
            self.limits.end.set()
            with contextlib.suppress(Exception):
                self.note("written to this Mac's disks", gb=round(self.limits.used(), 1),
                          minutes=round((time.monotonic() - self.limits.began) / 60))
        for process in (self.engine, self.adb_server):
            if process:
                if process.poll() is None:
                    process.kill()
                process.wait()
        if self.bridge:
            self.bridge.close()
        if self.volume:
            with contextlib.suppress(OSError, AttributeError):
                self.volume.close()
        return self.home.clean(say=lambda line: line.startswith("STILL") and self.note(line))


def arguments():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    plans = parser.add_subparsers(dest="plan", required=True)
    for plan in ("soak", "kill", "clone", "full", "cleanup"):
        sub = plans.add_parser(plan)
        sub.add_argument("--home", default="~/punch-lab", help="the private folder for everything (default: %(default)s)")
        if plan == "cleanup":
            sub.add_argument("--disks", action="store_true", help="also remove the disks of runs that failed")
            continue
        for name in ("engine", "images", "adb"):
            sub.add_argument("--" + name, required=True)
        for name, kind, default in (("cycles", int, 1), ("churn-mib", int, 512), ("keep-mib", int, 1024),
                                    ("cap-gb", float, 10), ("hours", float, 1), ("floor-gb", float, 20),
                                    ("image-gb", int, 24), ("vsock-port", int, 5555),
                                    ("seed", int, secrets.randbelow(1 << 31))):
            sub.add_argument("--" + name, type=kind, default=default)
    args = parser.parse_args()
    if args.plan != "cleanup":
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


def main():
    args = arguments()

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
        written_bytes()
    except (Refused, Failed, OSError) as why:
        print(f"REFUSED: {why}", file=sys.stderr)
        return 2
    code, clean = lab.go()
    if code == 0 and clean:
        # Nothing to look at. The results and logs stay.
        for row in list(home.left.values()):
            if row.get("path") == str(lab.disks):
                home.remove(row)
    return code


if __name__ == "__main__":
    sys.exit(main())
