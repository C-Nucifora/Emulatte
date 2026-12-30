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


class MuteGuard:
    """Keep checking from preflight through engine exit, including blocked adb calls."""

    def __init__(self, lab):
        self.lab = lab
        self.child = None
        self.stage = "Before guest boot"
        self.changed = threading.Condition()
        self.wake = threading.Event()
        self.finished = False
        self.failure = None
        self.last = 0

    def __enter__(self):
        self.expires = time.monotonic() + 1.5
        self.watchdog = threading.Thread(target=self.watch, name="mute-watchdog")
        # A Core Audio call can hang forever. Never join this reader on teardown.
        threading.Thread(target=self.read, name="speaker-mute", daemon=True).start()
        self.watchdog.start()
        return self

    def __exit__(self, *exc):
        with self.changed:
            self.finished = True
            self.changed.notify_all()
            self.wake.set()
        self.watchdog.join()
        if self.failure is not None:
            raise self.failure

    def attach(self, child):
        # Called immediately after Popen, before waiting for Android to boot.
        with self.changed:
            self.child = child
            self.stage = "During guest boot and setup"
            self.changed.notify_all()
            if self.failure is not None:
                raise self.failure

    def abort(self, error):
        with self.changed:
            if self.finished or self.failure is not None:
                return
            self.failure = error
            self.changed.notify_all()
            self.wake.set()

    def confirm(self, stage):
        # Require a new sample taken after the request, even if a read is in flight.
        with self.changed:
            self.stage = stage
            requested = time.monotonic()
            self.wake.set()
            self.changed.wait_for(lambda: self.failure is not None or self.last >= requested)
            if self.failure is not None:
                raise self.failure

    def read(self):
        self.wake.wait()
        while True:
            with self.changed:
                if self.finished or self.failure is not None:
                    return
                self.wake.clear()
                started = time.monotonic()
                stage = self.stage
            try:
                check_mute(stage)
            except (ValueError, RuntimeError) as error:
                self.abort(error)
                return
            with self.changed:
                if self.finished or self.failure is not None:
                    return
                # A delayed answer cannot extend the deadline with stale data.
                if time.monotonic() >= self.expires:
                    self.abort(RuntimeError(f"{stage}: no fresh Mac mute reading for 1.5 seconds"))
                    return
                self.last = started
                self.expires = started + 1.5
                self.changed.notify_all()
            self.wake.wait(max(0, started + 0.5 - time.monotonic()))

    def watch(self):
        with self.changed:
            while not self.finished and self.failure is None:
                try:
                    self.lab.timeout()
                except (KeyboardInterrupt, TimeoutError) as error:
                    self.abort(error)
                    break
                left = self.expires - time.monotonic()
                if left <= 0:
                    self.abort(RuntimeError(f"{self.stage}: no fresh Mac mute reading for 1.5 seconds"))
                    break
                self.changed.wait(min(left, 0.1))
            if self.failure is None:
                return
            # A failure can race Popen. Wait for attach or the end of preflight.
            self.changed.wait_for(lambda: self.child is not None or self.finished)
            child = self.child

        # SIGTERM allows ten seconds of shutdown with sound still playing.
        # Keep trying outside the lock so the main thread can also clean up.
        if child is not None:
            while True:
                try:
                    child.kill()
                except OSError:
                    pass  # Only wait() confirms exit, even if the signal failed.
                try:
                    child.wait(timeout=0.1)
                    return
                except subprocess.TimeoutExpired:
                    continue

    def wait(self, seconds):
        with self.changed:
            self.changed.wait_for(lambda: self.failure is not None, seconds)
            if self.failure is not None:
                raise self.failure

    @contextmanager
    def tone(self, device):
        self.confirm("Before tone")
        self.stage = "During playback"
        try:
            yield
            device(*STOP)
        except BaseException as error:
            # A cancelled lab cannot run adb force-stop. Do not wait for shutdown.
            self.abort(error)
            raise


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


def engine_errors(path, request_offset):
    """Capture errors affect the whole WAV. Ignore startup reports from guest boot."""
    errors = []
    with path.open("rb") as log:
        for raw in log:
            line = raw.decode(errors="replace").rstrip()
            if ("output WAV" in line or "no audio output on the Mac" in line
                    or (line.startswith("[vmm] sound: playback startup ")
                        and log.tell() - len(raw) >= request_offset
                        and re.search(r"\senqueue-error\s+0*[1-9][0-9]*(?=\s|$)", line))):
                errors.append(line)
    return "\n".join(dict.fromkeys(errors))


class AudioLab(Lab):
    report_name = "audio.json"

    def display(self):
        print(json.dumps(self.report["audio"], indent=2))

    def measure_all(self):
        require("output-gain" in self.report["features"], "Build the current developer engine")
        wav = self.args.output.resolve() / "speaker.wav"
        with tempfile.TemporaryDirectory(prefix="audio.") as tmp:
            root = Path(tmp)
            events, offset = self.record(root, wav)
            self.alone()
            log = root / "engine.log"
            try:
                result = analyse(wav, events)
            except (ValueError, OSError) as error:
                errors = engine_errors(log, offset)
                if errors:
                    raise ValueError(f"{error}\n{errors}") from error
                raise
            errors = engine_errors(log, offset)
            require(not errors, errors)
        require(not root.exists(), "Guest cleanup failed")
        self.report["audio"] = result

    def record(self, root, wav):
        info = dict(start_s=time.monotonic() - self.started)
        self.report["boots"].append(info)
        events = {}
        with MuteGuard(self) as guard:
            env = dict(AVO_VMM_OUTPUT_WAV=str(wav), AVO_VMM_MUTE="1", AVO_VMM_SOUND_TIMING="1")
            guard.confirm("Before guest boot")
            with self.engine(root, False, info, extra_env=env, on_start=guard.attach) as (child, _, _):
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
                            guard.wait(max(0, min(self.timeout(), remaining, 0.5)))

                    with guard.tone(device):
                        offset = (root / "engine.log").stat().st_size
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
        return events, offset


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
        print("+78s stop fixture, shut down, check WAV and log, remove guest and write audio.json")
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
