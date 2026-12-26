"""Measure the developer engine's speaker submissions on a disposable Android guest."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

from audio_metrics import analyse, SECOND
from footprint import Lab, APP, STOP, command, connect, private_adb, require, Rejected

# Seconds from the host launch request. Keep the tail at unity for 60 seconds.
STEPS = ((6, "half", "output-gain 0.5"), (8, "quarter", "output-gain 0.25"),
         (10, "mute", "output-mute on"), (12, "restore", "output-mute off"),
         (14, "full", "output-gain 1"))
START = ("shell", "am", "start", "-W", "--user", "0", "-n", APP + "/.AudioActivity")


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
                            time.sleep(max(0, min(self.timeout(), remaining)))

                    try:
                        events["request"] = time.monotonic_ns()
                        reply = device(*START)
                        require("Status: ok" in reply, f"AudioActivity failed to start: {reply}")
                        for seconds, key, line in STEPS:
                            wait(seconds)
                            command(sock, stream, line)
                            events[key] = time.monotonic_ns()
                        wait(78)
                    finally:
                        device(*STOP)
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
