#!/usr/bin/env python3
"""Offline executables for test_lab_footprint. No Android device or host tools."""

import json
import os
from pathlib import Path
import socket
import struct
import sys
import threading

ROOT = Path(os.environ["FOOTPRINT_TEST"])
TOOL = Path(sys.argv[0]).name
ARGS = sys.argv[1:]
FEATURES = "stats guest-shutdown" + ("" if (ROOT / "old").exists() else " return-free-memory")


def record(*fields):
    with (ROOT / "calls").open("a") as stream:
        print(*fields, file=stream)


def engine():
    if ARGS == ["--version"]:
        return print("avo-vmm 0.1.0 developer")
    if ARGS == ["--features"]:
        return print(FEATURES)
    assert ARGS[0] == "cuttlefish"
    assert ARGS[ARGS.index("--mem") + 1] == "4096" and ARGS[ARGS.index("--cpus") + 1] == "4"
    runtime = Path(ARGS[ARGS.index("--runtime") + 1])
    assert runtime.stat().st_mode & 0o777 == 0o700
    record("child", os.getpid(), runtime.parent)
    if (ROOT / "fail").exists():
        sys.exit(75)
    on = "--return-free-memory" in ARGS
    (ROOT / "mode").write_text(str(on))
    print("[gpu] ctx=2 res=40 blobs=17 mapped=24MiB fences=0", file=sys.stderr)
    control = socket.socket(socket.AF_UNIX)
    control.bind(str(runtime / "control.sock"))
    control.listen()

    def serve():
        with control.accept()[0] as sock:
            for line in sock.makefile("r"):
                if line == "features\n":
                    answer = FEATURES
                else:
                    assert line == "stats\n"
                    answer = f"cpu0.hvc=43 memory.reports={int(on)} memory.returned_mib={128 * on}"
                sock.sendall(f"ok {answer}\n".encode())

    threading.Thread(target=serve, daemon=True).start()
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(runtime / "vsock.sock"))
    listener.listen()
    while True:
        with listener.accept()[0] as sock, sock.makefile("rb") as stream:
            target = stream.readline()
            sock.sendall(b"OK 1234\n")
            if target == b"CONNECT 5555\n":
                continue
            assert target == b"CONNECT 5701\n"
            length, = struct.unpack(">I", stream.read(4))
            op = json.loads(stream.read(length))["op"]
            record("guest", op)
            fields = {"image.info": dict(image=dict(type="userdebug", fingerprint="fixture", stockBuild="42")),
                      "list": dict(apps=[{}]), "shutdown": {}}[op]
            data = json.dumps(dict(v=1, ok=True, **fields)).encode()
            sock.sendall(struct.pack(">I", len(data)) + data)
            if op == "shutdown":
                return


def adb():
    if ARGS == ["version"]:
        return print("Android Debug Bridge version 1.0.41\nVersion 37.0.3-16887417")
    folder = Path(os.environ["HOME"])
    assert ARGS[:2] == ["-L", "localfilesystem:" + str(folder / "server")]
    assert all(os.environ[k] == "0" for k in ("ADB_EMU", "ADB_USB", "ADB_MDNS"))
    assert "ANDROID_SERIAL" not in os.environ and "ADB_SERVER_SOCKET" not in os.environ
    if ARGS[-2:] == ["server", "nodaemon"]:
        record("child", os.getpid(), folder)
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(str(folder / "server"))
        listener.listen()
        listener.accept()
        raise AssertionError("Unexpected client")
    serial = "localfilesystem:" + str(folder / "device")
    if ARGS[2:] == ["connect", serial]:
        with socket.socket(socket.AF_UNIX) as client:
            client.connect(str(folder / "device"))
        return print("connected to", serial)
    assert ARGS[2:4] == ["-s", serial]
    cmd = " ".join(ARGS[4:])
    current = folder / "foreground"
    if cmd.startswith("install -t "):
        return print("Success")
    if cmd.startswith("shell am start"):
        current.write_text("org.local.emulatte.lab" if "LabActivity" in cmd else "launcher")
        return
    if cmd.startswith("shell am force-stop"):
        current.write_text("launcher")
        return
    if cmd.startswith("shell cmd package resolve-activity"):
        return print("launcher/.Home")
    if cmd == "shell dumpsys activity activities":
        return print("  topResumedActivity=ActivityRecord{a u0 " + current.read_text() + "/.Main t3}")
    print({"shell getprop ro.debuggable": "1", "shell am get-current-user": "0",
           "shell getprop sys.boot_completed": "1", "shell getprop ro.build.fingerprint": "fixture",
           "get-state": "device", "shell dumpsys power": "  mWakefulness=Awake"}[cmd])


if __name__ == "__main__":
    record(TOOL, *ARGS)
    if TOOL == "avo-vmm-dev":
        engine()
    elif TOOL == "adb":
        adb()
    elif TOOL == "ps":
        print("  23 /usr/bin/python3")
        if (ROOT / "busy").exists():
            print("  702 /Applications/Some App.app/Contents/MacOS/avo-vmm")
    elif TOOL == "footprint":
        assert ARGS[0] == "-p" and ARGS[2:5] == ["-f", "bytes", "-j"]
        print("phys_footprint_peak: 2000000")
        print("phys_footprint:", 800000 if (ROOT / "mode").read_text() == "True" else 1000000)
    elif TOOL == "sysctl":
        print({"hw.model": "Mac14,7", "hw.memsize": 17179869184}[ARGS[-1]])
    elif TOOL == "sw_vers":
        print("15.4" if ARGS[-1] == "-productVersion" else "24E248")
    else:
        sys.exit(2)
