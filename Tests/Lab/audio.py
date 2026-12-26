"""Measure the developer engine's speaker submissions on a disposable Android guest."""

import argparse
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

from audio_metrics import analyse, SECOND
from footprint import Lab, APP, STOP, command, connect, private_adb, require, Rejected

# Seconds from the host launch request. Keep the tail at unity for 60 seconds.
STEPS = ((6, "half", "output-gain 0.5"), (8, "quarter", "output-gain 0.25"),
         (10, "mute", "output-mute on"), (12, "restore", "output-mute off"),
         (14, "full", "output-gain 1"))
START = ("shell", "am", "start", "-W", "--user", "0", "-n", APP + "/.AudioActivity")


def mac_output_muted():
    """Read the default Core Audio output's main mute control. Never change it."""
    import ctypes as c

    class Address(c.Structure):
        _fields_ = [("selector", c.c_uint32), ("scope", c.c_uint32), ("element", c.c_uint32)]

    core = c.CDLL("/System/Library/Frameworks/CoreAudio.framework/CoreAudio")
    get = core.AudioObjectGetPropertyData
    get.argtypes = [c.c_uint32, c.POINTER(Address), c.c_uint32, c.c_void_p,
                    c.POINTER(c.c_uint32), c.c_void_p]
    get.restype = c.c_int32

    def read(obj, selector, scope):
        address = Address(int.from_bytes(selector, "big"), int.from_bytes(scope, "big"), 0)
        value = c.c_uint32()
        size = c.c_uint32(c.sizeof(value))
        status = get(obj, c.byref(address), 0, None, c.byref(size), c.byref(value))
        if status or size.value != c.sizeof(value):
            raise OSError(f"Core Audio {selector!r} on object {obj}: status {status}, {size.value} bytes")
        return value.value

    # kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice,
    # kAudioDevicePropertyMute. A missing property is a read failure.
    device = read(1, b"dOut", b"glob")
    require(device != 0, "No default Mac output device")
    mute = read(device, b"mute", b"outp")
    require(mute in (0, 1), f"Unexpected Mac mute value {mute}")
    return mute == 1


def check_mute(stage):
    try:
        muted = mac_output_muted()
    except Exception as error:
        raise RuntimeError(f"{stage}: cannot read Mac output mute: {error}") from error
    require(muted, f"{stage}: Mac output is unmuted")


@contextmanager
def guarded_tone(device, child):
    # adb start -W and control replies can block even when the tone is playing.
    finished = threading.Event()
    failed = threading.Event()
    failure = None
    stopped = False

    def monitor():
        nonlocal failure
        while not finished.wait(0.5):
            try:
                check_mute("During playback")
            except (ValueError, RuntimeError) as error:
                failure = error
                failed.set()
                # Give the normal force-stop a chance. Never wait on a stuck
                # adb or control call with the owner's speakers unmuted.
                if (not finished.wait(0.5) or not stopped) and child.poll() is None:
                    print(f"{error}. Terminating the lab engine", file=sys.stderr, flush=True)
                    child.terminate()
                return

    check_mute("Before tone")
    watcher = threading.Thread(target=monitor, name="speaker-mute")
    watcher.start()
    try:
        yield failed
    finally:
        try:
            device(*STOP)
            stopped = True
        finally:
            finished.set()
            watcher.join()
            if failure is not None:
                raise failure


def media_volume(device):
    # Only the throwaway guest. The engine slider never changes Android volume.
    cmd = ("shell", "cmd", "media_session", "volume", "--stream", "3")
    pattern = r"volume is (\d+) in range \[\d+\.\.(\d+)\]"
    reply = device(*cmd, "--get")
    match = re.search(pattern, reply)
    require(match, f"Cannot read Android music volume: {reply}")
    maximum = match[2]
    device(*cmd, "--set", maximum)
    reply = device(*cmd, "--get")
    match = re.search(pattern, reply)
    require(match and match[1] == maximum, f"Guest music volume is not at maximum: {reply}")
    return int(maximum)


class AudioLab(Lab):
    report_name = "audio.json"

    def display(self):
        print(json.dumps(self.report["audio"], indent=2))

    def measure_all(self):
        require("output-gain" in self.report["features"], "Build the current developer engine")
        wav = self.args.output.resolve() / "speaker.wav"
        info = dict(start_s=time.monotonic() - self.started)
        self.report["boots"].append(info)
        events = {}
        with tempfile.TemporaryDirectory(prefix="audio.") as tmp:
            root = Path(tmp)
            env = dict(AVO_VMM_OUTPUT_WAV=str(wav), AVO_VMM_MUTE="1")
            check_mute("Before guest boot")
            with self.engine(root, False, info, extra_env=env) as (child, _, _):
                log = (root / "engine.log").read_text(errors="replace")
                require(any(line.startswith("[vmm] recording speaker audio (AVO_VMM_MUTE=1) to ")
                            for line in log.splitlines()),
                        "No confirmation of AVO_VMM_MUTE=1 from the developer engine. Refusing to play tones")
                require(wav.exists(), "No speaker WAV. Rebuild avo-vmm-dev with the developer tap")
                with private_adb(self, root, root / "r", info["image"]) as (device, port), ExitStack() as stack:
                    info["adb_vsock_port"] = port
                    sock = connect(stack, root / "r/control.sock", self.timeout())
                    stream = stack.enter_context(sock.makefile("rb"))
                    require("output-gain" in command(sock, stream, "features").split(), "No speaker controls")
                    reply = device("install", "-t", self.args.bundle / "EmulatteLab.apk")
                    require("Success" in reply, f"Lab install failed: {reply}")
                    info["music_volume"] = media_volume(device)
                    command(sock, stream, "output-gain 1")
                    command(sock, stream, "output-mute off")

                    def wait(seconds):
                        target = events["request"] + seconds * SECOND
                        while time.monotonic_ns() < target:
                            require(child.poll() is None, "Engine exited during tone")
                            remaining = (target - time.monotonic_ns()) / SECOND
                            if failed.wait(max(0, min(self.timeout(), remaining, 0.5))):
                                raise RuntimeError("Mac mute check failed")

                    with guarded_tone(device, child) as failed:
                        events["request"] = time.monotonic_ns()
                        reply = device(*START)
                        require("Status: ok" in reply, f"AudioActivity failed to start: {reply}")
                        for seconds, key, line in STEPS:
                            wait(seconds)
                            command(sock, stream, line)
                            events[key] = time.monotonic_ns()
                        wait(78)
                    # Leave the request clock alongside the WAV even on a failed assertion.
                    (self.args.output / "events.json").write_text(json.dumps(events, indent=2) + "\n")
            errors = [line for line in (root / "engine.log").read_text(errors="replace").splitlines()
                      if "output WAV" in line or "no audio output on the Mac" in line]
        self.alone()
        require(not root.exists(), "Guest cleanup failed")
        require(not errors, "\n".join(errors))
        self.report["audio"] = analyse(wav, events)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("engine", "renderer", "images", "bundle", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if args.dry_run:
        print("Require muted Mac output before boot, before the tone and throughout playback")
        print("Boot one temporary developer guest with", args.engine)
        print("Capture", args.output / "speaker.wav", "with the Mac queue silenced")
        print("Install", args.bundle / "EmulatteLab.apk", "and maximize guest music volume")
        print(" ".join(START))
        for seconds, _, line in STEPS:
            print(f"+{seconds}s {line}")
        print("+78s stop fixture, shut down, remove guest, check WAV and write audio.json")
        return 0
    if sys.platform != "darwin" or os.geteuid() == 0:
        parser.error("Use an unprivileged Mac account")
    lab = AudioLab(args)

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
        print(f"Speaker run failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
