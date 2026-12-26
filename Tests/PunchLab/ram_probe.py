#!/usr/bin/env python3
"""Fills a small APFS volume in memory twice and gives the room back.

  ram_probe.py            the probe
  ram_probe.py cleanup    detaches RAM disks that a probe left

The volume is a RAM disk, so nothing that is written to it has a place on the SSD.
This makes no file anywhere else. What can still reach the SSD is swap, if macOS
runs short of memory. README.md has the numbers for that and what they are based on.

Four kinds of processes: this one decides, a keeper owns the disk and detaches it
when this one is gone, writers do one write for each permission, and a watcher
ends the writers and this one if this one stops asking whether all is well.
Exit status: 0 passed, 1 failed or stopped, 2 refused to start.
"""

import errno
import json
import os
import plistlib
import re
import secrets
import select
import signal
import subprocess
import sys
import time

MB, MIB, GIB = 10 ** 6, 1 << 20, 1 << 30
SIZE = 250 * MB          # the RAM disk
PIECE, BLOCK = 4 * MIB, 4096
CEILING = 2 * SIZE + 20 * MB  # what all permissions together may ever allow
FREE = 1 * GIB           # "Pages free" alone, before it starts
FREE_LATER = 512 * MIB   # and all the time after that
SWAP = 32 * MB           # growth of used swap that stops it
SSD = 200 * MB           # the second check: what the whole Mac may write meanwhile
OUTPUT = 64 * 1024       # what it may print
REQUEST, COMMAND, DETACH, ROOM, TOTAL, SILENCE = 20, 20, 30, 60, 300, 45  # seconds
NAME, VOLUMES = "RAMPROBE", "/Volumes"
NO_ROOM = (errno.ENOSPC, errno.EDQUOT)
clock = time.monotonic


class Stop(Exception):
    """A check failed, a limit was reached or something took too long."""


class Refused(Exception):
    pass


# ---- the writer: one write for each line on standard input

def writer(file):
    """`put SIZE OFFSET` gets `OK BYTES`, or `NO BYTES ERROR WHERE`. BYTES is what
    pwrite took, also if the rest or the sync failed."""
    for line in sys.stdin:
        _, size, offset = line.split()
        size, offset, done, where = int(size), int(offset), 0, "write"
        data = os.urandom(BLOCK) * (size // BLOCK)
        try:
            while done < size:
                done += os.pwrite(file, data[done:], offset + done)
            where = "sync"
            os.fsync(file)
            print("OK", done, flush=True)
        except OSError as error:
            print("NO", done, error.errno, where, flush=True)


# ---- the keeper: owns the disk, and outlives whoever asked for it

def detach(disk):
    """True once nothing is attached there. Normal first, then by force."""
    for force in ([], ["-force"]):
        try:
            subprocess.run(["hdiutil", "detach", "-quiet", *force, disk], timeout=DETACH, capture_output=True)
        except subprocess.TimeoutExpired:
            pass
        if disk not in ram_disks():
            return True
    return False


def ram_disks():
    """{device: names of its volumes} for each RAM disk"""
    done = subprocess.run(["hdiutil", "info", "-plist"], capture_output=True, timeout=COMMAND)
    if done.returncode:
        raise Stop("hdiutil info failed")
    found = {}
    for image in plistlib.loads(done.stdout).get("images", []):
        if str(image.get("image-path", "")).startswith("ram://"):
            entities = image.get("system-entities", [])
            disks = [entity["dev-entry"] for entity in entities if re.fullmatch(r"/dev/disk\d+", entity.get("dev-entry", ""))]
            if disks:
                points = [os.path.basename(entity["mount-point"]) for entity in entities if entity.get("mount-point")]
                found[min(disks, key=lambda disk: int(disk[9:]))] = points
    return found


def keeper():
    """Attaches the disk, says where, and detaches it when standard input ends."""
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, signal.SIG_IGN)
    done = subprocess.run(["hdiutil", "attach", "-nomount", f"ram://{SIZE // 512}"], capture_output=True, text=True, timeout=COMMAND)
    disk = done.stdout.strip()
    if done.returncode or not re.fullmatch(r"/dev/disk\d+", disk):
        print("NO", flush=True)
        return 1
    try:
        print("OK", disk, flush=True)
        sys.stdin.read()
    finally:
        gone = detach(disk)
    print("GONE" if gone else "STAYS", flush=True)
    return 0 if gone else 1


# ---- the watcher

def watcher():
    """Ends the probe if it hangs. Each line on standard input is a sign of life
    or names a process group to end with it."""
    groups, parent, last = set(), os.getppid(), clock()
    while True:
        if select.select([sys.stdin], [], [], 1)[0]:
            line = sys.stdin.readline()
            if not line:
                break  # it ended by itself, or was killed
            word, *rest = line.split()
            {"add": groups.add, "remove": groups.discard}.get(word, lambda _: None)(int(rest[0]) if rest else 0)
            last = clock()
        elif clock() - last > SILENCE:
            print("the watcher ends a probe that hangs", file=sys.stderr, flush=True)
            end(parent, signal.SIGKILL, os.kill)
            break
    for group in groups:
        end(group, signal.SIGKILL, os.killpg)
    return 0


def end(number, how, kill):
    try:
        kill(number, how)
    except (ProcessLookupError, PermissionError):
        pass


# ---- what the Mac has and does

def output(*command):
    done = subprocess.run(command, capture_output=True, text=True, timeout=COMMAND)
    if done.returncode or not done.stdout:
        raise Stop(f"{command[0]} ended with {done.returncode}")
    return done.stdout


def free_memory():
    """Only `Pages free`. Inactive and speculative pages don't count: macOS may
    have to write some of them before it can give them away."""
    text = output("vm_stat")
    page, free = re.search(r"page size of (\d+) bytes", text), re.search(r"^Pages free:\s+(\d+)\.", text, re.M)
    if not page or not free:
        raise Stop("vm_stat does not say how much memory is free")
    return int(page[1]) * int(free[1])


def swap_used():
    found = re.search(r"used = ([\d.]+)([KMG])", output("sysctl", "-n", "vm.swapusage"))
    if not found:
        raise Stop("sysctl does not say how much swap is used")
    return round(float(found[1]) * {"K": 1 << 10, "M": MIB, "G": GIB}[found[2]])


def pressure():
    text = output("sysctl", "-n", "kern.memorystatus_vm_pressure_level").strip()
    if not text.isdigit():
        raise Stop("sysctl does not say how short memory is")
    return int(text)


def disk_writes():
    """{disk: bytes written since it came}, without the RAM disks' own"""
    done = subprocess.run(["ioreg", "-a", "-l", "-r", "-c", "IOBlockStorageDriver", "-d", "2"], capture_output=True, timeout=COMMAND)
    try:
        if done.returncode:
            raise ValueError
        found = {row["IORegistryEntryID"]: int(row["Statistics"]["Bytes (Write)"]) for row in plistlib.loads(done.stdout)}
    except (KeyError, TypeError, ValueError, plistlib.InvalidFileException):
        found = {}
    if not found:
        raise Stop("ioreg does not say how much was written")
    return found


# ---- the probe

class Child:
    """Another mode of this program, which answers in lines. Never waits for
    one longer than it is told."""

    def __init__(self, probe, *mode, keep=None):
        self.probe, self.rest = probe, b""
        self.child = subprocess.Popen([sys.executable, "-B", *PROGRAM, *map(str, mode)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      start_new_session=True, pass_fds=[keep] if keep is not None else ())

    def say(self, line):
        try:
            os.write(self.child.stdin.fileno(), line.encode() + b"\n")
        except BrokenPipeError:
            raise Stop("a process ended by itself")

    def hear(self, seconds):
        until = clock() + seconds
        while b"\n" not in self.rest:
            if clock() >= until:
                raise Stop(f"no answer within {seconds} seconds")
            self.probe.well()
            if select.select([self.child.stdout], [], [], 0.25)[0]:
                more = os.read(self.child.stdout.fileno(), 4096)
                if not more:
                    raise Stop("a process ended without an answer")
                self.rest += more
        line, self.rest = self.rest.split(b"\n", 1)
        return line.decode().split()


class Writer(Child):
    def __init__(self, probe, file):
        super().__init__(probe, "writer", file, keep=file)
        probe.writers.append(self)
        probe.watch.say(f"add {self.child.pid}")

    def put(self, size, offset):
        """One write, allowed first and counted in full whatever comes of it.
        Returns None, or where it found no room."""
        self.probe.allow(size)
        self.say(f"put {size} {offset}")
        answer = self.hear(REQUEST)
        if answer[0] == "OK" and answer[1:] == [str(size)]:
            return None
        if answer[0] == "NO" and int(answer[2]) in NO_ROOM:
            return answer[3]
        raise Stop(f"a write of {size} bytes got {' '.join(answer)}")

    def end(self):
        """False if the process is still there. It can hang in the kernel."""
        end(self.child.pid, signal.SIGKILL, os.killpg)
        try:
            self.child.wait(5)
        except subprocess.TimeoutExpired:
            return False
        self.probe.writers.remove(self)
        # It has ended, also if the watcher has too and hears nothing.
        self.probe.quietly(lambda: self.probe.watch.say(f"remove {self.child.pid}"))
        return True


class Probe:
    def __init__(self):
        self.began, self.allowed, self.printed, self.writers = clock(), 0, 0, []
        self.keeper = self.watch = None
        self.looked = 0

    def note(self, what, **more):
        line = json.dumps({"seconds": round(clock() - self.began, 1), "what": what, **more})
        self.printed += len(line) + 1
        if self.printed > OUTPUT:
            raise Stop("it printed more than it may")
        print(line, flush=True)

    def allow(self, size):
        self.well(now=True)
        if self.allowed + size > CEILING:
            raise Stop(f"the next write would go over {CEILING // MB} MB in all")
        self.allowed += size

    def well(self, now=False):
        """Each limit, before each write and while it waits."""
        if clock() - self.began > TOTAL:
            raise Stop(f"it took longer than {TOTAL} seconds")
        if not now and clock() - self.looked < 0.25:
            return
        self.looked = clock()
        for name, process in (("keeper", self.keeper), ("watcher", self.watch)):
            if process and process.child.poll() is not None:
                raise Stop(f"the {name} is gone")
        if self.watch:
            self.watch.say("well")
        grown = swap_used() - self.swap
        if grown > SWAP:
            raise Stop(f"swap grew by {grown // MB} MB, and {SWAP // MB} are the limit")
        free = free_memory()
        if free < FREE_LATER:
            raise Stop(f"only {free // MIB} MiB of memory are free")
        written = self.ssd()
        if written > SSD:
            raise Stop(f"this Mac wrote {written // MB} MB meanwhile, and {SSD // MB} are the limit")

    def ssd(self):
        """Only the disks that were there before. The RAM disk came later."""
        now = disk_writes()
        if any(disk not in now or now[disk] < before for disk, before in self.disks.items()):
            raise Stop("a disk went away or its counter fell")
        return sum(now[disk] - before for disk, before in self.disks.items())

    def ready(self):
        free, level = free_memory(), pressure()
        if free < FREE:
            raise Refused(f"{free // MIB} MiB of memory are free, and it needs {FREE // MIB}. Inactive memory does not count")
        if level != 1:
            raise Refused(f"macOS says that memory is short (level {level})")
        left = [disk for disk, volumes in ram_disks().items() if any(name.startswith(NAME) for name in volumes)]
        if left:
            raise Refused(f"an earlier probe left {', '.join(left)}. Run cleanup")
        self.swap, self.disks = swap_used(), disk_writes()

    def volume(self):
        self.watch = Child(self, "watcher")
        self.keeper = Child(self, "keeper")
        answer = self.keeper.hear(COMMAND)
        if answer[0] != "OK":
            raise Stop("the RAM disk could not be made")
        self.disk, name = answer[1], f"{NAME}{secrets.token_hex(4)}"
        self.well(now=True)
        output("diskutil", "eraseVolume", "APFS", name, self.disk)
        self.point = f"{VOLUMES}/{name}"
        found = plistlib.loads(output("diskutil", "info", "-plist", self.point).encode())
        if found.get("MountPoint") != self.point or found.get("FilesystemType") != "apfs" or name not in ram_disks().get(self.disk, []):
            raise Stop("the volume is not the one on our RAM disk")
        self.folder = os.open(self.point, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        if os.fstat(self.folder).st_dev == os.stat("/").st_dev or not 0 < self.free() <= SIZE:
            raise Stop("the volume is not the one on our RAM disk")
        self.note("a volume in memory", disk=self.disk, free=self.free())

    def free(self):
        space = os.fstatvfs(self.folder)
        return space.f_bavail * space.f_frsize

    def make(self, name):
        return os.open(name, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.folder)

    def fill(self, file):
        """Until one block finds no room. Pieces get smaller at the end."""
        filler, size, offset = Writer(self, file), PIECE, 0
        while True:
            where = filler.put(size, offset)
            if where is None:
                offset += size
            elif size > BLOCK:
                size = max(BLOCK, size // 16)
            else:
                return filler, offset, where

    def round(self, number, killed):
        late, name = self.make(f"late{number}"), f"filler{number}"
        file = self.make(name)
        filler, asked, where = self.fill(file)
        self.note("the volume is full", round=number, asked=asked, refused_at=where, says_free=self.free())
        waiter = Writer(self, late)
        for attempt in range(20):
            if waiter.put(BLOCK, 0) is None:
                raise Stop(f"a block went onto the full volume at try {attempt + 1}")
            time.sleep(0.1)
        for each in (filler, waiter) if killed else (filler,):
            if not each.end():
                raise Stop("a writer does not end")
        os.close(file)
        try:
            os.unlink(name, dir_fd=self.folder)
        except OSError as why:
            raise Stop(f"the full volume does not let go of a file: {why}")
        freed, tries = clock(), 0
        waiter = Writer(self, late) if killed else waiter
        while True:
            tries += 1
            done, took = waiter.put(BLOCK, 0) is None, clock() - freed
            if took > ROOM:
                raise Stop(f"no room within {ROOM} seconds after the delete")
            if done:
                break
            time.sleep(0.1)
        self.note("there is room again", round=number, killed=killed, seconds=round(took, 2), tries=tries, says_free=self.free())
        if not waiter.end():
            raise Stop("a writer does not end")
        os.close(late)

    def finish(self):
        """What is left, or nothing. Each wait has its own end."""
        left = [f"writer {each.child.pid}" for each in list(self.writers) if not self.quietly(each.end)]
        if getattr(self, "folder", None) is not None:
            os.close(self.folder)
            self.folder = None
        if self.keeper:
            self.keeper.child.stdin.close()
            until = clock() + 2 * DETACH + 2 * COMMAND
            while self.keeper.child.poll() is None and clock() < until:
                if self.watch:
                    self.quietly(lambda: self.watch.say("well"))
                time.sleep(0.2)
            end(self.keeper.child.pid, signal.SIGKILL, os.killpg)
            disk = getattr(self, "disk", None)
            # The keeper can have been killed. Then this is what is left to try.
            if disk and self.quietly(lambda: disk not in ram_disks() or detach(disk)) is not True:
                left.append(f"{disk}, which keeps its memory until a restart")
        if self.watch:
            self.watch.child.stdin.close()
            try:
                self.watch.child.wait(5)
            except subprocess.TimeoutExpired:
                left.append("the watcher")
        return left

    @staticmethod
    def quietly(what):
        try:
            return what()
        except (Stop, OSError, subprocess.SubprocessError, plistlib.InvalidFileException):
            return None

    def go(self):
        why = None
        try:
            self.volume()
            self.round(1, killed=False)
            self.round(2, killed=True)
        except KeyboardInterrupt:
            why = "interrupted"
        except (Stop, OSError, subprocess.SubprocessError) as error:
            why = str(error)
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, signal.SIG_IGN)
        numbers = {"allowed": self.allowed}
        for name, ask in (("swap_grew", lambda: swap_used() - self.swap), ("mac_wrote", self.ssd)):
            numbers[name] = self.quietly(ask)
        left = self.finish()
        if left:
            why = f"{why or 'it passed'}, but STILL THERE: {'; '.join(left)}"
        print(json.dumps({"what": f"FAILED: {why}" if why else "PASSED", **numbers}), flush=True)
        return 1 if why else 0


def cleanup():
    code = 0
    for disk, volumes in ram_disks().items():
        if any(name.startswith(NAME) for name in volumes):
            gone = detach(disk)
            print("detached" if gone else "STILL THERE", disk)
            code |= not gone
    return code


PROGRAM = [os.path.abspath(__file__)]


def main(args):
    if args[:1] == ["writer"]:
        return writer(int(args[1]))
    if args in (["keeper"], ["watcher"]):
        return {"keeper": keeper, "watcher": watcher}[args[0]]()
    if args not in ([], ["cleanup"]):
        print(__doc__, file=sys.stderr)
        return 2

    def interrupted(*_):
        raise KeyboardInterrupt
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, interrupted)
    probe = Probe()
    try:
        if args:
            return cleanup()
        probe.ready()
    except (Refused, Stop, OSError, subprocess.SubprocessError, plistlib.InvalidFileException) as why:
        print(f"REFUSED: {why}", file=sys.stderr)
        return 2
    return probe.go()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
