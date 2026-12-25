"""Serve two synthetic launchers for the AppKit window probe until STOP or EOF."""

import json
import os
from pathlib import Path
import sys

# Under python3 -IB, import the simulator beside this script, never from the runtime.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from sim import Simulator, VirtualWindows


class ProbeWindows(VirtualWindows):
    fields = {
        "vdm.open": ("package", "mode", "width", "height", "density", "ime"),
        "vdm.launch": ("activity",),
        "vdm.resize": ("width", "height", "density"),
        "vdm.key": ("action", "keyCode"),
        "vdm.touch": ("action", "pointer", "x", "y"),
        "vdm.ime": ("ime",),
        "vdm.close": (),
    }

    def __init__(self, trace):
        super().__init__()
        self.trace = trace

    def apply(self, session, command):
        # Only the control stream reaches apply. Keep frame data and session IDs out.
        if command["op"] in self.fields:
            fields = ("v", "op", "request", "window", "generation") + self.fields[command["op"]]
            record = {key: command[key] for key in fields if key in command}
            print(json.dumps(record), file=self.trace, flush=True)
        super().apply(session, command)


def main(runtime):
    # Bind relative to the checked directory even if its path changes.
    fd = os.open(runtime, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if info.st_uid != os.getuid() or info.st_mode & 0o077 or os.listdir(fd):
            raise SystemExit("Expected an empty private runtime directory")
        os.fchdir(fd)
    finally:
        os.close(fd)

    with open("trace.jsonl", "x", encoding="utf-8") as trace:
        sim = Simulator(".")
        sim.vdm = ProbeWindows(trace)
        sim.vdm.launchers[sim.app["package"]] = sim.app["activity"]
        sim.installed["local.emulatte.plum"] = b""
        sim.vdm.launchers["local.emulatte.plum"] = "local.emulatte.plum.PlumActivity"
        with sim:
            print("READY", flush=True)
            for line in sys.stdin:
                if line.rstrip("\r\n") == "STOP":
                    break


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: window_probe_guest.py RUNTIME")
    main(sys.argv[1])
