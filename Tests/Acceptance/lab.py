"""Inspect a disposable development VM without opening a Mac app window."""

import argparse
from contextlib import ExitStack
import json
import math
from pathlib import Path
import subprocess
import sys
import time

from device_common import checked_reply
from device_suite import displays
from frames import Unavailable
from launch import adb
from protocol import Guest, Rejected, command, connect, receive, require


def emit(**fields):
    print(json.dumps(dict(time_ns=time.time_ns(), **fields), ensure_ascii=False), flush=True)


class Lab:
    def __init__(self, stack, args):
        self.args = args
        self.control = connect(stack, args.runtime / "control.sock", args.timeout)
        self.stream = stack.enter_context(self.control.makefile("rb"))
        features = set(self.send("features").split())
        release = {"verified-boot", "min-rollback", "guarded-revert", "updates-in-place"}
        require({"stats", "subscribe-displays"} <= features and not features & release,
                "Expected a current developer engine")
        self.guest = Guest(args.runtime, args.timeout)
        image = checked_reply("image.info", self.guest.call("image.info"))["image"]
        require(image["type"] in ("userdebug", "eng"), "Expected a development instance")
        if args.adb:
            require(adb(args, "shell", "getprop", "ro.debuggable") == "1"
                    and adb(args, "shell", "getprop", "ro.build.type") == image["type"]
                    and image["fingerprint"]
                    and adb(args, "shell", "getprop", "ro.build.fingerprint") == image["fingerprint"],
                    "adb must point at the same debuggable Android build")

    def send(self, line):
        return command(self.control, self.stream, line)

    def screens(self):
        return displays(self.guest.call("displays"))

    def change(self, args):
        with self.guest.request("displays.watch") as (sock, stream):
            initial = displays(receive(stream)).get(args.port)
            create = args.command == "create"
            if create:
                require(initial is None, "That port is already in use")
                self.send(f"display {args.port} {args.width} {args.height} {args.hz}")
            else:
                require(initial and initial["id"] == args.display, "Display ID or port changed")
                self.send(f"display {args.port} off")
            deadline = time.monotonic() + args.timeout
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    raise TimeoutError("Android did not report the display change")
                sock.settimeout(left)
                screen = displays(receive(stream)).get(args.port)
                if create == (screen is not None):
                    require(self.screens().get(args.port) == screen, "Stale display event")
                    emit(port=args.port, display=screen)
                    return

    def launch(self, args):
        apps = self.guest.call("list")["apps"]
        matches = [a["activity"] for a in apps if a["package"] == args.package
                   and (not args.activity or a["activity"] == args.activity)]
        require(len(matches) == 1, "Specify one launcher activity from the package's list")
        self.guest.launch(display=args.display, package=args.package, activity=matches[0])
        emit(display=args.display, package=args.package, activity=matches[0])


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--runtime", required=True, type=Path)
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--adb", metavar="SERIAL")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("displays")
    create = commands.add_parser("create")
    remove = commands.add_parser("remove")
    for sub in (create, remove):
        sub.add_argument("port", type=int, choices=range(1, 16))
    for name in ("width", "height", "hz"):
        create.add_argument(name, type=int)
    remove.add_argument("display", type=int)
    launch = commands.add_parser("launch")
    launch.add_argument("display", type=int)
    launch.add_argument("package")
    launch.add_argument("activity", nargs="?")
    args = parser.parse_args(argv)
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Use a positive finite timeout")
    return args


def main(argv=None):
    args = parse_args(argv)
    with ExitStack() as stack:
        lab = Lab(stack, args)
        if args.command == "displays":
            emit(displays=list(lab.screens().values()))
        elif args.command in ("create", "remove"):
            lab.change(args)
        elif args.command == "launch":
            lab.launch(args)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, Unavailable, Rejected, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
