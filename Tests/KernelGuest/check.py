"""Checks the instance, the camera control, returned memory and milestones
with a real guest kernel.

Starts the given engine a few times, with instances in temporary folders, and
ends only those processes.
"""

import argparse
import ctypes
import json
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import time

GUEST_PORT = 5701
TAKEN_MIB = 600
RUSAGE_INFO_V2 = 2


def footprint_mib(pid):
    info = (ctypes.c_uint64 * 40)()
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    if libproc.proc_pid_rusage(pid, RUSAGE_INFO_V2, info):
        raise OSError(ctypes.get_errno(), "proc_pid_rusage")
    # Two words of UUID, seven counters, then ri_phys_footprint.
    return info[9] / 2**20


def command(engine, images, instance, runtime, *flags):
    return [engine, "cuttlefish", images, "--instance", instance, "--runtime", runtime,
            "--no-microphone", "--exit-on-reboot", "--mem", "1536", *flags]


class Guest:
    def __init__(self, engine, images, *flags, instance=None):
        self.folder = tempfile.TemporaryDirectory(dir="/tmp", prefix="kg.")
        root = Path(self.folder.name)
        self.runtime = root / "r"
        self.log = (root / "host.log").open("w+")
        started = command(engine, images, instance or root / "i", self.runtime, *flags)
        self.process = subprocess.Popen(started, stdin=subprocess.DEVNULL, stdout=self.log, stderr=self.log)

    def __enter__(self):
        deadline = time.monotonic() + 60
        while True:
            try:
                self.ask("status")
                return self
            except (OSError, EOFError):
                if self.process.poll() is not None or time.monotonic() > deadline:
                    self.log.seek(0)
                    log = self.log.read()[-2000:]
                    self.__exit__()
                    raise SystemExit(f"The guest did not answer.\n{log}")
                time.sleep(0.1)

    def __exit__(self, *_):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.log.close()
        self.folder.cleanup()

    def connect(self, name):
        stream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stream.settimeout(60)
        stream.connect(str(self.runtime / name))
        return stream

    def ask(self, op, **fields):
        with self.connect("vsock.sock") as stream, stream.makefile("rb") as replies:
            stream.sendall(b"CONNECT %d\n" % GUEST_PORT)
            if not replies.readline().startswith(b"OK "):
                raise EOFError
            request = json.dumps({"v": 1, "op": op, **fields}).encode()
            stream.sendall(struct.pack(">I", len(request)) + request)
            size = replies.read(4)
            if len(size) < 4:
                raise EOFError
            reply = json.loads(replies.read(struct.unpack(">I", size)[0]))
        if not reply["ok"]:
            raise SystemExit(f"{op}: {reply['error']}")
        return reply

    def stats(self):
        with self.connect("control.sock") as stream, stream.makefile("r") as replies:
            stream.sendall(b"stats\n")
            return dict(pair.split("=") for pair in replies.readline().split()[1:])

    def shut_down(self):
        self.ask("shutdown")
        if self.process.wait(20):
            raise SystemExit(f"The engine exited with {self.process.returncode}")


def check(condition, message):
    if not condition:
        raise SystemExit(f"FAILED: {message}")
    print(f"ok: {message}")


def held_input(engine, images):
    """A key and a finger go up when the connection that set them closes."""
    with Guest(engine, images) as guest:
        with guest.connect("control.sock") as stream, stream.makefile("r") as answers:
            for line in ("key 30 1", "touch 0 7:100:200"):
                stream.sendall(f"{line}\n".encode())
                check(answers.readline() == "ok\n", line)
            time.sleep(0.5)
            down = guest.ask("status")["events"]
            check(any(e.endswith(" 1:30=1") for e in down) and not any(e.endswith(" 1:30=0") for e in down), "the key is down")
        time.sleep(0.5)
        up = guest.ask("status")["events"]
        check(any(e.endswith(" 1:30=0") for e in up), "and up without its connection")
        check(any(e.endswith(" 1:330=0") for e in up), "and so is the finger")


def state(engine, folder):
    line = subprocess.run([engine, "state", "--instance", folder], check=True, capture_output=True, text=True).stdout
    return dict(pair.split("=") for pair in line.split())


def contents(folder):
    """Names, sizes and dates of everything in the instance."""
    return {path: (path.lstat().st_size, path.lstat().st_mtime_ns) for path in folder.rglob("*")}


def refused(engine, images, folder, runtime, word):
    """A start that must end with status 81 and change nothing."""
    before = contents(folder)
    done = subprocess.run(command(engine, images, folder, runtime), capture_output=True, text=True, timeout=30)
    last = done.stderr.splitlines()[-1]
    check(done.returncode == 81 and last.startswith(f"error: instance: {word}: "), last)
    check(contents(folder) == before, f"{word}: nothing changed")


def instance(engine, images):
    """A first start makes it, a second one finds it, and a lost manifest
    costs nothing."""
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="kgi.") as temporary:
        root = Path(temporary)
        folder, manifest, runtime = root / "i", root / "i/instance.manifest", root / "r"
        check(state(engine, folder)["state"] == "none", "no instance yet")
        with Guest(engine, images, "--label", "guest-1", "--data-size-gib", "2", instance=folder) as guest:
            found = state(engine, folder)
            check(found["state"] == "confirmed" and found["label"] == "guest-1" and found["data-size"] == str(2 << 30), f"while it runs: {found}")
            refused(engine, images, folder, runtime, "busy")
            guest.shut_down()
        # The images are the instance's own now.
        with Guest(engine, root / "gone", instance=folder) as guest:
            guest.shut_down()
        check(state(engine, folder) == found, "a second start changes nothing about it")
        text = manifest.read_bytes()
        manifest.unlink()
        check(state(engine, folder) == {"state": "damaged", "reason": "no-manifest"}, "a lost manifest is noticed")
        refused(engine, images, folder, runtime, "damaged")
        manifest.write_bytes(text)
        with Guest(engine, root / "gone", instance=folder) as guest:
            guest.shut_down()
        old = root / "old"
        old.mkdir(mode=0o700)
        (old / "vm.lock").touch()
        (old / "disks.manifest").write_text("Emulatte disks v1\n")
        check(state(engine, old) == {"state": "old-layout"}, "an instance from before is known")
        refused(engine, images, old, runtime, "old-layout")


def updates(engine, images):
    """This engine starts any image, so it can't tell a good update."""
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="kgu.") as temporary:
        folder = Path(temporary) / "i"
        for what in ([images], ["--revert"]):
            done = subprocess.run([engine, "update", *what, "--instance", folder], capture_output=True, text=True, timeout=30)
            last = done.stderr.splitlines()[-1]
            check(done.returncode == 80 and last.startswith("error: update: developer: "), last)
        check(not folder.exists(), "and it makes no folder for one")


def milestones(engine, images):
    """init's lines arrive as events, once, and again on a later stream."""
    with Guest(engine, images) as guest:
        def heard(stream, ask=None):
            stream.sendall(b"subscribe none\n")
            with stream.makefile("r") as events:
                check(events.readline() == "ok\n", "an event stream")
                level = ask and guest.ask(ask)["consoleLevel"]
                names = []
                while len(names) < 4:
                    line = events.readline()
                    if not line.endswith("\n"):
                        raise SystemExit(f"Milestone stream ended after {names}")
                    word, _, rest = line.rstrip().partition(" ")
                    if word == "milestone":
                        names.append(rest)
                return names, level

        with guest.connect("control.sock") as stream:
            names, level = heard(stream, "milestones")
        check(names == ["start", "data", "unlock", "boot"], f"{names}, with the console at level {level}")
        guest.ask("milestones")
        with guest.connect("control.sock") as stream:
            check(heard(stream)[0] == names, "a later stream hears the same, and none twice")
        guest.shut_down()


def cameras(engine, images):
    """Back is 1 and front is 0, also for a camera that --cameras leaves out."""
    with Guest(engine, images, "--cameras", "back") as guest:
        reply = guest.ask("cameras")
        check(reply["module"] == "loaded", "the kernel loaded virtio-media")
        found = [(camera.get("found"), camera.get("facing")) for camera in reply["cameras"]]
        check(found == [(True, 1), (True, 0)], f"both cameras say which way they look: {reply['cameras']}")
        guest.shut_down()


def used_and_freed(guest):
    """The engine's footprint with the memory in use, and up to 40 s after."""
    guest.ask("memory", do="take", mib=TAKEN_MIB)
    used = footprint_mib(guest.process.pid)
    check(guest.ask("memory", do="free")["wrongPages"] == 0, f"{TAKEN_MIB} MiB kept their contents")
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline and used - footprint_mib(guest.process.pid) < TAKEN_MIB * 0.8:
        time.sleep(1)
    return used, footprint_mib(guest.process.pid)


def returned_memory(engine, images, seconds):
    with Guest(engine, images) as guest:
        used, freed = used_and_freed(guest)
        check(used - freed < TAKEN_MIB * 0.2, f"without the flag the engine keeps it: {used:.0f} MiB, then {freed:.0f}")
        guest.shut_down()
    with Guest(engine, images, "--return-free-memory") as guest:
        check(guest.ask("memory")["module"] == "loaded", "the kernel loaded virtio_balloon")
        used, freed = used_and_freed(guest)
        check(used - freed >= TAKEN_MIB * 0.8, f"with it most goes back: {used:.0f} MiB, then {freed:.0f}")
        # Reports come while memory is in use all around them.
        guest.ask("memory", do="churn", mib=200)
        time.sleep(seconds)
        reply = guest.ask("memory", do="still")
        stats = guest.stats()
        check(reply["rounds"] and not reply["churnWrong"] and not reply["churnDirty"],
              f"{reply['rounds']} rounds without a wrong or dirty page, "
              f"{stats['memory.returned_mib']} MiB returned in {stats['memory.reports']} reports")
        guest.shut_down()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path, help="a built avo-vmm-dev")
    parser.add_argument("images", type=Path, help="folder with this guest's images")
    parser.add_argument("--churn", type=float, default=20, help="seconds of taking and freeing memory")
    args = parser.parse_args()
    try:
        instance(args.engine, args.images)
        updates(args.engine, args.images)
        milestones(args.engine, args.images)
        held_input(args.engine, args.images)
        cameras(args.engine, args.images)
        returned_memory(args.engine, args.images, args.churn)
    except (OSError, EOFError) as error:
        raise SystemExit(f"FAILED: the guest stopped answering: {error!r}")


if __name__ == "__main__":
    main()
