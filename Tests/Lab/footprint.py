"""Measure a disposable Android guest without starting the Mac app."""

import argparse
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from protocol import Guest, Rejected, command, connect, require
from footprint_adb import (APP, HOME, ISOLATE, address, client_command, foreground, home,
                           private_adb, server_command)
from footprint_metrics import GPU, Process, counters, finish, physical, table

IDLE, OPEN, CLOSED = 300, 120, 120
PS = ["ps", "-axww", "-o", "pid=", "-o", "comm="]
MAC = {"model": ["sysctl", "-n", "hw.model"], "memory_bytes": ["sysctl", "-n", "hw.memsize"],
       "macos": ["sw_vers", "-productVersion"], "macos_build": ["sw_vers", "-buildVersion"]}
START = ("shell", "am", "start", "-W", "--user", "0", "-n", APP + "/.LabActivity")
STOP = ("shell", "am", "force-stop", "--user", "0", APP)


# 4 CPUs and 4096 MiB are the app's old defaults, kept so that lab runs stay comparable. The app
# now follows the Mac. Don't change these to match it.
def boot(args, root, returning):
    return [args.engine, "cuttlefish", args.images, "--instance", root / "instance",
            "--runtime", root / "r", "--support-dir", root / "support", "--data-size-gib", "64",
            "--cpus", "4", "--mem", "4096", "--display", "720x1280", "--refresh-rate", "60",
            "--no-microphone", "--exit-on-reboot", "--gpu", "gfxstream", "--gfxstream-dir", args.renderer,
            *(["--return-free-memory"] if returning else [])]


def footprint(pid, path):
    return ["footprint", "-p", str(pid), "-f", "bytes", "-j", path]


def preview(args):
    def show(cmd):
        print(shlex.join(map(str, cmd)))

    print("# Refuse another engine. Read Mac metadata and check the developer engine.")
    for cmd in [PS, *MAC.values(), [args.engine, "--version"], [args.engine, "--features"]]:
        show(cmd)
    for returning in (False, True):
        if returning:
            print("# Only if --features lists return-free-memory. Use another fresh guest.")
        root = Path("<private-temp>")
        serial = address(root / "device")

        def device(*cmd):
            show(client_command(root, "-s", serial, *cmd))

        def launcher():
            device("shell", "cmd", "package", "resolve-activity", "--brief", "--user", "0", *HOME)
            device("shell", "am", "start", "-W", "--user", "0", *HOME)

        def phase(name, seconds):
            print(f"# {name} for {seconds} s. Check the foreground and power before and after.")
            device("shell", "dumpsys", "activity", "activities")
            device("shell", "dumpsys", "power")
            print("# Each second read proc_pidinfo, control.sock stats and the latest [gpu] line.")
            show(footprint("<engine-pid>", root / "physical.json"))

        print("# Make a private folder. Check for other engines again.")
        show(PS)
        show(["env", f"AVO_GPU_CACHE_DIR={root}/cache", "ANDROID_EMU_HEADLESS=1", *boot(args, root, returning)])
        print("# Wait on vsock.sock CONNECT 5701 for image.info and list. Read control.sock features.")
        print("# Relay one private Unix socket to this VM's vsock port 5555 or 6520.")
        show(["adb", "version"])
        show(["env", *(f"{k}={v}" for k, v in ISOLATE.items()), f"HOME={root}", f"TMPDIR={root}",
              f"ANDROID_USER_HOME={root}/.android", *server_command(root)])
        show(client_command(root, "connect", serial))
        device("get-state")
        for prop in ("ro.debuggable", "ro.build.fingerprint"):
            device("shell", "getprop", prop)
        device("shell", "am", "get-current-user")
        device("shell", "getprop", "sys.boot_completed")
        launcher()
        phase("return_idle" if returning else "idle", IDLE)
        if not returning:
            device("install", "-t", args.bundle / "EmulatteLab.apk")
            device(*START)
            phase("app", OPEN)
            device(*STOP)
            launcher()
            phase("closed", CLOSED)
        print("# Stop own adb server and relay. Send shutdown on 5701. Require engine exit 0.")
        print("# On failure terminate only owned children, kill only if stuck. Remove own temporary tree.")
        show(PS)
    print("# Write", args.output / "footprint.json", "in a new private folder and print the table.")


class Lab:
    report_name = "footprint.json"

    def __init__(self, args):
        self.args = args
        self.started = time.monotonic()
        self.deadline = self.started + 24 * 60  # reserve the final minute for teardown
        self.interrupted = False
        self.report = dict(phases={}, boots=[], warnings=[])

    def timeout(self):
        if self.interrupted:
            raise KeyboardInterrupt
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError("Reached the 24 minute measurement deadline")
        return min(10, left)

    def run(self, cmd, env=None):
        result = subprocess.run(cmd, env=dict(os.environ if env is None else env, LC_ALL="C"),
                                stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                timeout=self.timeout())
        if result.returncode:
            raise RuntimeError(f"{shlex.join(map(str, cmd))} exited {result.returncode}: "
                               f"{result.stderr.strip() or result.stdout.strip()}")
        return result.stdout.strip()

    def alone(self):
        processes = self.run(PS)
        rows = re.findall(r"(?m)^ *([0-9]+)[ \t]+(.+)$", processes)
        require(rows, "Cannot check for other engines")
        for pid, path in rows:
            if Path(path.rstrip()).name in {"avo-vmm", "avo-vmm-dev", self.args.engine.name}:
                raise RuntimeError(f"Found engine PID {pid} ({path}). Stop it before measuring.")

    def until(self, check, child, label):
        while True:
            if child.poll() is not None:
                raise RuntimeError(f"PID {child.pid} exited {child.returncode} waiting for {label}")
            remaining = self.timeout()
            try:
                result = check()
                if result:
                    return result
            except (ConnectionError, FileNotFoundError, TimeoutError):
                pass
            time.sleep(min(remaining, 0.5))

    @contextmanager
    def engine(self, root, returning, info, *, extra_env=None, on_start=None):
        runtime = root / "r"
        runtime.mkdir(mode=0o700)
        require(len(os.fsencode(runtime / "vsock.sock_4294967295")) < 104,
                "Use a shorter TMPDIR for Darwin Unix sockets")
        env = dict(os.environ, AVO_GPU_CACHE_DIR=str(root / "cache"), ANDROID_EMU_HEADLESS="1")
        env.pop("AVO_VMM_OUTPUT_WAV", None)
        if extra_env:
            env.update(extra_env)
        self.alone()
        guest = Guest(runtime, self.timeout())
        log = root / "engine.log"
        with log.open("wb") as output:
            child = subprocess.Popen(boot(self.args, root, returning), env=env,
                                     stdin=subprocess.DEVNULL, stdout=output, stderr=output,
                                     start_new_session=True)
        info["pid"] = child.pid
        ready = False
        try:
            if on_start is not None:
                on_start(child)

            def service():
                guest.timeout = self.timeout()
                image = guest.call("image.info")["image"]
                require(image["type"] in ("userdebug", "eng") and image["fingerprint"],
                        "Expected a development image")
                return image if guest.call("list")["apps"] else None

            info["image"] = self.until(service, child, "guest service")
            info["service_ready_s"] = time.monotonic() - self.started - info["start_s"]
            ready = True
            with ExitStack() as stack:
                sock = connect(stack, runtime / "control.sock", self.timeout())
                stream = stack.enter_context(sock.makefile("rb"))
                features = command(sock, stream, "features").split()
                require("stats" in features and (not returning or "return-free-memory" in features),
                        "Engine control features disagree with --features")
                gpu = GPU(stack.enter_context(log.open("rb")))

                def stats():
                    sock.settimeout(self.timeout())
                    return counters(command(sock, stream, "stats"))

                yield child, stats, gpu
        finally:
            stopping = time.monotonic()
            try:
                if ready and child.poll() is None:
                    guest.timeout = 5
                    guest.call("shutdown")
                    info["shutdown_accepted"] = True
                    child.wait(timeout=25)
            finally:
                if child.poll() is None:
                    child.terminate()
                    try:
                        child.wait(timeout=12)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait()
                info["shutdown_s"] = time.monotonic() - stopping
                info["exit"] = child.returncode
                if child.returncode:
                    with log.open("rb") as stream:
                        stream.seek(max(0, log.stat().st_size - 1024))
                        print(stream.read().decode(errors="replace"), file=sys.stderr)
        require(info.get("shutdown_accepted") and child.returncode == 0,
                f"Engine did not shut down normally (exit {child.returncode})")

    def phase(self, name, seconds, process, stats, gpu, root):
        samples = []
        phase = self.report["phases"][name] = dict(seconds=seconds, samples=samples)
        print(f"Measuring {name} for {seconds} seconds", flush=True)
        previous = process.sample()
        start = time.monotonic()
        phase["start_s"] = start - self.started
        slot = 1
        path = root / "physical.json"
        while slot <= seconds:
            self.timeout()
            time.sleep(max(0, start + slot - time.monotonic()))
            self.timeout()
            row = process.sample()
            now = row["host_ns"]
            elapsed = now - previous["host_ns"]
            cpu = row["cpu_ns"] - previous["cpu_ns"]
            require(elapsed > 0 and cpu >= 0, "Process clock went backwards")
            row.update(slot=slot, cpu_percent=100 * cpu / elapsed, interval_ms=elapsed / 1e6,
                       stats=stats(), gpu=gpu.sample(now))
            path.unlink(missing_ok=True)
            row["footprint_bytes"] = physical(self.run(footprint(process.pid, path)), path)
            row["sample_ms"] = (time.monotonic_ns() - now) / 1e6
            samples.append(row)
            previous = row
            # Skip missed slots instead of bursting to fill them with duplicate observations.
            slot = max(slot + 1, int(time.monotonic() - start) + 1)
        phase["elapsed_s"] = time.monotonic() - start
        phase["missed"] = seconds - len(samples)
        if phase["missed"]:
            self.report["warnings"].append(f"{name} missed {phase['missed']} sample slots")
        if not all(row["gpu"] for row in samples):
            self.report["warnings"].append(f"{name} has missing renderer readings")

    def measure(self, returning):
        info = dict(return_free_memory=returning, start_s=time.monotonic() - self.started)
        self.report["boots"].append(info)
        with tempfile.TemporaryDirectory(prefix="fp.") as tmp:
            root = Path(tmp)
            with self.engine(root, returning, info) as (child, stats, gpu):
                with private_adb(self, root, root / "r", info["image"]) as (device, port):
                    info["adb_vsock_port"] = port
                    process = Process(child.pid)

                    def sample(name, seconds, package):
                        self.until(lambda: foreground(device, package), child, f"awake {package}")
                        self.phase(name, seconds, process, stats, gpu, root)
                        require(foreground(device, package), f"Lost foreground or screen slept during {name}")

                    sample("return_idle" if returning else "idle", IDLE, home(device))
                    if not returning:
                        reply = device("install", "-t", self.args.bundle / "EmulatteLab.apk")
                        require("Success" in reply, f"Lab install failed: {reply}")
                        device(*START)
                        sample("app", OPEN, APP)
                        device(*STOP)
                        sample("closed", CLOSED, home(device))
        require(not root.exists(), f"Temporary folder remains at {root}")
        self.alone()
        info["elapsed_s"] = time.monotonic() - self.started - info["start_s"]
        info["cleanup_verified"] = True

    def execute(self):
        self.alone()
        args = self.args
        require(args.images.is_dir() and args.renderer.is_dir()
                and (args.bundle / "EmulatteLab.apk").is_file(), "Check images, renderer and lab bundle")
        mac = {name: self.run(cmd) for name, cmd in MAC.items()}
        mac["memory_bytes"] = int(mac["memory_bytes"])
        version = self.run([args.engine, "--version"])
        require(re.fullmatch(r"avo-vmm \S+ developer", version), "Expected avo-vmm developer")
        features = self.run([args.engine, "--features"]).split()
        require({"stats", "guest-shutdown"} <= set(features), "Engine lacks stats or guest shutdown")
        self.report.update(mac=mac, engine=version, features=features, cpus=4, memory_mib=4096,
                           gpu="gfxstream", app=APP)
        args.output.mkdir(mode=0o700)
        dest = args.output / self.report_name
        try:
            self.measure_all()
            with dest.open("x") as stream:
                json.dump(self.report, stream, indent=2)
                stream.write("\n")
        except BaseException:
            # Leave unrelated files alone, including any created after mkdir.
            if not any(args.output.iterdir()):
                args.output.rmdir()
            raise
        self.display()
        print(dest)

    def display(self):
        table(self.report)

    def measure_all(self):
        self.measure(False)
        if "return-free-memory" in self.report["features"]:
            self.measure(True)
            require(self.report["boots"][0]["image"] == self.report["boots"][1]["image"],
                    "Image changed between boots")
        else:
            self.report["warnings"].append("Engine lacks return-free-memory. Second boot skipped.")
        self.timeout()
        finish(self.report)
        self.report["elapsed_s"] = time.monotonic() - self.started
        self.timeout()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("engine", "renderer", "images", "bundle", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if args.dry_run:
        preview(args)
        return 0
    if sys.platform != "darwin" or os.geteuid() == 0:
        parser.error("Use an unprivileged Mac account")
    lab = Lab(args)

    def interrupt(signum, frame):
        lab.interrupted = True

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, interrupt)
    try:
        lab.execute()
        return 0
    except KeyboardInterrupt:
        print("Interrupted", file=sys.stderr)
        return 130
    except (OSError, ValueError, RuntimeError, KeyError, Rejected, subprocess.SubprocessError) as error:
        print(f"Footprint run failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
