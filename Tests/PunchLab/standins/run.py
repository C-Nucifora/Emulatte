"""Runs punch_lab.py on Linux. Replaces only the functions that ask macOS
something, and keeps its answers in the folder $MAC."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import punch_lab as lab

MAC, HURT = Path(os.environ["MAC"]), os.environ.get("HURT")
sleep, popen, real_device = time.sleep, subprocess.Popen, lab.device


def written():
    if HURT == "counter":
        raise lab.Over("ioreg does not say how much was written")
    with open(MAC / "written", "a+") as file:
        file.seek(0)
        return int(file.read() or 0)


def mounts():
    return dict(line.split("\t") for line in (MAC / "mounts").read_text().splitlines()) if (MAC / "mounts").exists() else {}


def device(path):
    return 77 if any(os.path.realpath(path).startswith(point) for point in mounts()) else real_device(path)


def allocate(file, size):
    where = os.readlink(f"/proc/self/fd/{file}")
    with open(MAC / "fillers", "a") as log:
        log.write(f"{where} {size}\n")


def free(path):
    if (MAC / "free").exists() and device(path) != 77:
        return int((MAC / "free").read_text())
    return 5 * lab.GB if device(path) == 77 else 500 * lab.GB


def hdiutil(command):
    """What `hdiutil` would do, with a folder in place of the volume."""
    verb, now = command[1], mounts()
    if verb == "create":
        (MAC / "size").write_text(command[command.index("-size") + 1])
        Path(command[-1]).write_text("image")
    elif verb == "attach":
        now[os.path.realpath(command[-2])] = os.path.realpath(command[-1])
    elif verb == "detach":
        if HURT == "detach":
            return 1
        point = os.path.realpath(command[-1])
        now.pop(point)
        shutil.rmtree(point)
        os.mkdir(point)
    (MAC / "mounts").write_text("".join(f"{point}\t{image}\n" for point, image in now.items()))
    return 0


def run(command, **more):
    if command[0] != "hdiutil":
        return real_run(command, **more)
    if command[1] == "info":
        images = [{"image-path": image, "system-entities": [{"mount-point": point}]} for point, image in mounts().items()]
        return subprocess.CompletedProcess(command, 0, plistlib.dumps({"images": images}))
    return subprocess.CompletedProcess(command, hdiutil(command))


def start(command, *rest, **more):
    if command[0] == "hdiutil":
        command = ["false"] if hdiutil([str(part) for part in command]) else ["true"]
    elif command[:2] == ["cp", "-c"]:
        # The guest's files are part of its data disk.
        source, target = map(Path, command[2:])
        shutil.copy(source, target)
        if source.name == "userdata.img":
            shutil.rmtree(target.parent / "guest", ignore_errors=True)
            shutil.copytree(source.parent / "guest", target.parent / "guest")
        command = ["true"]
    return popen(command, *rest, **more)


real_run = subprocess.run
subprocess.run, subprocess.Popen = run, start
lab.written_bytes, lab.device, lab.allocate, lab.free_bytes = written, device, allocate, free
time.sleep = lambda seconds: sleep(min(seconds, 0.1))
lab.Lab.pause = lambda self, seconds: (self.limits.check(), time.sleep(seconds))
lab.random.Random.uniform = lambda self, low, high: 2 + self.random()

# What goes wrong between two starts of Android, or in the middle of a cycle.
power_off, fill, churn = lab.Lab.power_off, lab.Volume.fill, lab.Lab.churn


def hurt_power_off(self):
    power_off(self)
    if HURT == "file":
        path = self.live() / "guest" / Path(self.guest).name / "keep0"
        path.write_bytes(b"x" + path.read_bytes()[1:])
    if HURT == "kept" and (self.disks / "kept").exists():
        with open(self.disks / "kept/userdata.img", "a") as disk:
            disk.write("x")


def hurt_fill(self):
    if HURT == "unmounted":
        hdiutil(["hdiutil", "detach", str(self.point)])
    if HURT == "unmounted-late":
        def late(name, *_):
            hdiutil(["hdiutil", "detach", str(self.point)])
            return "ffff"
        lab.secrets.token_hex = late
    return fill(self)


def hurt_churn(self):
    if HURT == "write":
        (MAC / "written").write_text(str(4 * lab.GB))
        # The next command must end by itself, long before this one does.
        self.sh("sleep 60")
    if HURT == "write-last":
        churn(self)
        self.limits.end.set()
        (MAC / "written").write_text(str(4 * lab.GB))
        return
    if HURT == "slow":
        self.limits.hours = 0
        self.sh("sleep 60")
    if HURT == "mac-full":
        (MAC / "free").write_text("1000")
        self.sh("sleep 60")
    if HURT == "die":
        os.kill(os.getpid(), 9)
    if HURT == "another-guest":
        self.token = "0" * 16
    churn(self)


lab.Lab.power_off, lab.Volume.fill, lab.Lab.churn = hurt_power_off, hurt_fill, hurt_churn
if HURT == "port":
    def taken(*_):
        raise OSError("Address already in use")
    lab.socket.socket.bind = taken
sys.exit(lab.main())
