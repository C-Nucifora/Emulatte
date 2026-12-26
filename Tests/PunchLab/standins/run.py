"""Runs punch_lab.py on Linux. Replaces only the functions that ask macOS
something, and keeps its answers in the folder $MAC. $HURT names what goes
wrong."""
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
OURS, OTHER = "/dev/disk7", "/dev/disk9"
sleep, popen, real_device, real_executable = time.sleep, subprocess.Popen, lab.device, lab.executable
cleaned = False  # everything of the run has gone, and only the verdict is left


# ---- disks and what was written to them

def attached():
    """{where: (image, disk)}"""
    path = MAC / "mounts"
    rows = [line.split("\t") for line in path.read_text().splitlines()] if path.exists() else []
    return {point: (image, disk) for point, image, disk in rows}


def attach(now):
    (MAC / "mounts").write_text("".join("\t".join((point, *rest)) + "\n" for point, rest in now.items()))


def block_devices():
    if HURT == "counter":
        raise lab.Over("ioreg does not say how much was written")
    path = MAC / "written"
    found = {1: (int(path.read_text()) if path.exists() else 0, [500 * lab.GB]), 2: (500 * lab.GB, [1000 * lab.GB])}
    if HURT == "write-later" and cleaned:
        (MAC / "written").write_text(str(4 * lab.GB))  # from the next look on
    if (MAC / "unplugged").exists():
        del found[2]
    if (MAC / "backwards").exists():
        found[2] = (1, [1000 * lab.GB])
    if (MAC / "plugged").exists():
        found[3] = (4 * lab.GB, [64 * lab.GB])
    # Its counter would also give away a volume that goes. The scenarios about
    # that are there for the check of the volume, so they keep the counter.
    stays = HURT in ("unmounted", "unmounted-late") and (MAC / "came").exists()
    if stays or any(disk == OURS for _, disk in attached().values()):
        # Our image: what goes there also went to the disk below it.
        found[7] = (100 * lab.GB, [int((MAC / "size").read_text()[:-1]) * 512])
    return found


def device(place):
    path = os.readlink(f"/proc/self/fd/{place}") if isinstance(place, int) else os.path.realpath(place)
    return 77 if any(path == point or path.startswith(point + "/") for point in attached()) else real_device(place)


def allocate(file, size):
    where = os.readlink(f"/proc/self/fd/{file}")
    with open(MAC / "fillers", "a") as log:
        log.write(f"{where} {size}\n")
    if HURT != "no-effect":
        (MAC / "taken").write_text(str(size))


def free(path):
    if device(path) == 77 and sys.argv[1] == "probe":
        return lab.PROBE_MB * 10 ** 6 - sum(file.stat().st_size for file in Path(path).iterdir())
    if device(path) == 77:
        taken = (MAC / "taken").exists() and any(Path(path).glob("filler-*"))
        return 5 * lab.GB - (int((MAC / "taken").read_text()) if taken else 0)
    left = int((MAC / "free").read_text()) if (MAC / "free").exists() else 500 * lab.GB
    return left - (10 * lab.GB if (MAC / "copied").exists() else 0)


def clone(source, target):
    if HURT == "no-clone":
        raise OSError(45, "Operation not supported")
    if HURT == "copy":
        (MAC / "copied").touch()
    shutil.copy(source, target)
    if source.name == "userdata.img":  # the guest's files are part of it
        shutil.rmtree(target.parent / "guest", ignore_errors=True)
        shutil.copytree(source.parent / "guest", target.parent / "guest")


def hdiutil(command):
    """What `hdiutil` would do, with a folder in place of the volume."""
    with open(MAC / "hdiutil", "a") as log:
        log.write(" ".join(command[1:]) + "\n")
    verb, now = command[1], attached()
    if verb == "create":
        (MAC / "size").write_text(command[command.index("-size") + 1])
        Path(command[-1]).write_text("image")
    elif verb == "attach":
        now[os.path.realpath(command[-2])] = (os.path.realpath(command[-1]), OURS)
        (MAC / "came").touch()
    elif verb == "detach":
        if HURT == "detach":
            return 1
        for point, (_, disk) in list(now.items()):
            if command[-1] in (disk, point):
                del now[point]
                if HURT == "swap":
                    now[point] = ("/somebody/elses.dmg", OTHER)
                else:
                    shutil.rmtree(point)
                    os.mkdir(point)
        if HURT == "swap":
            attach(now)
            return 1
    attach(now)
    return 0


def run(command, **more):
    if command[0] != "hdiutil":
        return real_run(command, **more)
    if command[1] == "info":
        found = [{"image-path": image, "system-entities": [{"dev-entry": disk}, {"dev-entry": disk + "s1", "mount-point": point}]}
                 for point, (image, disk) in attached().items()]
        return subprocess.CompletedProcess(command, 0, plistlib.dumps({"images": found}))
    return subprocess.CompletedProcess(command, hdiutil(command))


def start(command, *rest, **more):
    if command[0] == "hdiutil":
        command = ["false"] if hdiutil([str(part) for part in command]) else ["true"]
    return popen(command, *rest, **more)


def executable(pid):
    """The stand-ins are scripts. For the kernel they are all Python."""
    path = real_executable(pid)
    if path and "python" in path:
        words = Path(f"/proc/{pid}/cmdline").read_bytes().decode().split("\0")
        return next((word for word in words[1:] if not word.startswith("-")), path)
    return path


real_run = subprocess.run
subprocess.run, subprocess.Popen = run, start
lab.block_devices, lab.device, lab.allocate, lab.free_bytes, lab.clone_file = block_devices, device, allocate, free, clone
lab.executable = executable
lab.WRITER = Path(__file__).with_name("writer.py")
time.sleep = lambda seconds: sleep(min(seconds, 0.1))
lab.Lab.pause = lambda self, seconds: (self.limits.check(), time.sleep(seconds))
lab.random.Random.uniform = lambda self, low, high: 2 + self.random()

if HURT == "stuck":
    unlink = os.unlink

    def full(path, **more):
        if str(path).startswith("filler-") and more.get("dir_fd"):
            os.unlink = unlink  # once, or the stand-in for detaching fails too
            raise OSError(28, "No space left on device")
        unlink(path, **more)
    os.unlink = full

# ---- what goes wrong between two starts of Android, or within a cycle
power_off, fill, churn, clean = lab.Lab.power_off, lab.Volume.fill, lab.Lab.churn, lab.Home.clean
LONG = "sleep 60"  # has to be cut short


def hurt_power_off(self):
    live = self.live()
    power_off(self)
    if HURT == "file":
        path = live / "guest" / Path(self.guest).name / "keep0"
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
    if HURT in ("unplugged", "backwards", "plugged"):
        # 4 GB more elsewhere, which a sum of all disks would hide for the first two.
        (MAC / HURT).touch()
        if HURT != "plugged":
            (MAC / "written").write_text(str(4 * lab.GB))
        self.sh(LONG)
    if HURT == "write":
        (MAC / "written").write_text(str(4 * lab.GB))
        self.sh(LONG)
    if HURT == "slow":
        self.limits.hours = 0
        self.sh(LONG)
    if HURT == "mac-full":
        (MAC / "free").write_text("1000")
        self.sh(LONG)
    if HURT == "write-last":
        churn(self)
        self.limits.end.set()
        (MAC / "written").write_text(str(4 * lab.GB))
        return
    if HURT == "die":
        os.kill(os.getpid(), 9)
    if HURT == "another-guest":
        self.token = "0" * 16
    churn(self)


def hurt_clean(self, **more):
    global cleaned
    done = clean(self, **more)
    cleaned = True
    if HURT == "unplugged-last":
        (MAC / "unplugged").touch()
    if HURT == "write-cleanup":
        (MAC / "written").write_text(str(4 * lab.GB))
    return done


lab.Lab.power_off, lab.Volume.fill, lab.Lab.churn, lab.Home.clean = hurt_power_off, hurt_fill, hurt_churn, hurt_clean
if HURT == "port":
    def taken(*_):
        raise OSError("Address already in use")
    lab.socket.socket.bind = taken
sys.exit(lab.main())
