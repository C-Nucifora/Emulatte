"""Inspect a disposable development VM without opening a Mac app window."""

import argparse
from contextlib import ExitStack
import json
import math
from pathlib import Path
import subprocess
import sys
import time

from lab_cases import CASES, run_cases
from lab_window import CASES as WINDOW_CASES
from lab_lock import check_lock
from lab_watch import Watch
from device_common import checked_reply
from device_suite import displays
from frames import Unavailable
from launch import adb
from protocol import Guest, Rejected, command, connect, receive, require


def emit(**fields):
    print(json.dumps(dict(time_ns=time.time_ns(), **fields), ensure_ascii=False), flush=True)


class DisplayManager:
    def __init__(self, stack, args):
        self.args = args
        self.control = connect(stack, args.runtime / "control.sock", args.timeout)
        self.stream = stack.enter_context(self.control.makefile("rb"))
        self.guest = Guest(args.runtime, args.timeout)

    def send(self, line):
        return command(self.control, self.stream, line)

    def screens(self):
        return displays(self.guest.call("displays"))

    def change(self, args, *, report=True):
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
            screen = initial
            created = None
            try:
                while True:
                    left = deadline - time.monotonic()
                    if left <= 0:
                        raise TimeoutError(f"Waiting for {args.command} on port {args.port}, "
                                           f"last display={screen if report else bool(screen)}")
                    if create == (screen is not None):
                        # Density and rotation can settle between the event and the list.
                        # Keep the first identity. Never take over a replacement panel.
                        current = self.screens().get(args.port)
                        if current == screen:
                            if report:
                                emit(port=args.port, display=screen)
                            return screen
                        if current is not None:
                            expected = created if create else args.display
                            require(current["id"] == expected, "Display ID or port changed")
                        screen = current
                        continue
                    sock.settimeout(left)
                    screen = displays(receive(stream)).get(args.port)
                    if create and screen is not None:
                        if created is None:
                            created = screen["id"]
                        require(screen["id"] == created, "Display ID or port changed")
            except BaseException:
                # The caller cannot register its cleanup until we return the ID.
                if create:
                    panel = displays(self.guest.call("displays")).get(args.port)
                    if panel and panel["id"] == created:
                        self.change(argparse.Namespace(command="remove", port=args.port,
                                                       display=panel["id"], timeout=args.timeout),
                                    report=report)
                raise

    def panel(self, stack, port, *, report=True):
        """Create a fixture panel and register its removal before any other guest calls."""
        screen = self.change(argparse.Namespace(command="create", port=port, width=720,
                                                height=1280, hz=60, timeout=self.args.timeout),
                             report=report)
        stack.callback(self.change, argparse.Namespace(command="remove", port=port,
                                                       display=screen["id"], timeout=self.args.timeout),
                       report=report)
        return screen["id"]


class Lab(DisplayManager):
    def __init__(self, stack, args):
        super().__init__(stack, args)
        features = set((self.send("features") or "").split())
        release = {"verified-boot", "min-rollback", "guarded-revert", "updates-in-place"}
        require({"stats", "subscribe-displays"} <= features and not features & release,
                "Expected a current developer engine")
        image = checked_reply("image.info", self.guest.call("image.info"))["image"]
        self.image = image
        require(image["type"] in ("userdebug", "eng"), "Expected a development instance")
        if args.adb:
            require(adb(args, "shell", "getprop", "ro.debuggable") == "1"
                    and adb(args, "shell", "getprop", "ro.build.type") == image["type"]
                    and image["fingerprint"]
                    and adb(args, "shell", "getprop", "ro.build.fingerprint") == image["fingerprint"],
                    "adb must point at the same debuggable Android build")

    def launch(self, args):
        apps = self.guest.call("list")["apps"]
        matches = [a["activity"] for a in apps if a["package"] == args.package
                   and (not args.activity or a["activity"] == args.activity)]
        require(len(matches) == 1, "Specify one launcher activity from the package's list")
        self.guest.launch(display=args.display, package=args.package, activity=matches[0])
        emit(display=args.display, package=args.package, activity=matches[0])


def log_check(guest, check):
    if check == "interrupted":
        print("Leave the log request unanswered until the guest ends it.", file=sys.stderr)
        try:
            guest.drain_log()
        except Rejected as error:
            if error.code or str(error) != "Android log unavailable.":
                raise
        else:
            raise ValueError("The reader completed. Wait for cooldown and try again.")
        seconds = 360
    else:
        print("Approve the log request in Android System.", file=sys.stderr)
        emit(bytes=guest.drain_log())
        if not check:
            return
        seconds = 60

    start = time.monotonic()
    for offset in (0, seconds - 1, seconds + 1):
        time.sleep(max(0, start + offset - time.monotonic()))
        elapsed = time.monotonic() - start
        if offset < seconds:
            require(elapsed < seconds, "Missed the pre-expiry check. Keep the lab awake.")
            try:
                guest.drain_log()
            except Rejected as error:
                if error.code != "log_cooldown":
                    raise
                emit(elapsed=elapsed, code=error.code)
            else:
                raise ValueError("The guest allowed another request during cooldown")
        else:
            print("Approve the new request in Android System.", file=sys.stderr)
            emit(elapsed=elapsed, bytes=guest.drain_log(), checked=seconds)


def accessibility_option(parser):
    parser.add_argument("--allow-accessibility", action="store_true",
                        help="confirm permission to use the guest accessibility bridge directly")


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--runtime", type=Path)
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
    for name in ("watch", "field"):
        watch = commands.add_parser(name)
        watch.add_argument("display", type=int)
        accessibility_option(watch)
        if name == "watch":
            mode = watch.add_mutually_exclusive_group()
            mode.add_argument("--once", action="store_true")
            mode.add_argument("--interactive", action="store_true")
        else:
            watch.set_defaults(once=False, interactive=True)
    cases = commands.add_parser("cases", help="run the installed Emulatte test fixtures")
    cases.add_argument("--dry-run", action="store_true",
                       help="print the steps and adb commands without contacting an engine or device")
    cases.add_argument("case", choices=("all", *CASES, "swipe", "service-off", "install-locked",
                                        "install-lock-pending", "tree", "limits", "mac-commit", "browser",
                                        "installer-appop", "controls", "tap-frames", "panel-reopen", *WINDOW_CASES),
                       nargs="?", default="all")
    cases.add_argument("--probe", type=Path, help="bundled EmulatteProbe.apk for the install lock cases")
    cases.add_argument("--controls-probe", type=Path, help="GameControlsProbe executable on the Mac")
    views = cases.add_mutually_exclusive_group()
    views.add_argument("--grouped-views", action="store_const", dest="view_layout", const="grouped",
                       help="group the 2,400 text views in mac-commit under 50 layout nodes")
    views.add_argument("--mixed-views", action="store_const", dest="view_layout", const="mixed",
                       help="mix nested and flat siblings in the mac-commit text views")
    views.add_argument("--nested-views", action="store_const", dest="view_layout", const="nested",
                       help="put 1,600 mac-commit text views in 50 groups with nested rows")
    cases.add_argument("--burst", choices=("window", "manager"),
                       help="in mac-commit, type ten letters on one connection through 5702 or 5701")
    cases.add_argument("--frame-times", action="store_true",
                       help="time the lab typing marker in headless engine frames during a burst")
    accessibility_option(cases)
    cases.add_argument("--allow-temporary-pin", action="store_true",
                       help="set and clear a temporary PIN on an empty disposable guest")
    cases.add_argument("--allow-notifications", action="store_true",
                       help="allow temporary notification access for the lock case")
    lock = commands.add_parser("lock", help="test watches and an open Mac file across a PIN lock")
    lock.add_argument("display", type=int)
    lock.add_argument("--bytes", type=int, required=True, help="synthetic file size")
    accessibility_option(lock)
    log = commands.add_parser("log")
    log.add_argument("--check", choices=("completed", "interrupted"))
    args = parser.parse_args(argv)
    if getattr(args, "view_layout", None) and args.case != "mac-commit":
        parser.error(f"--{args.view_layout}-views requires cases mac-commit")
    if getattr(args, "burst", None) and args.case != "mac-commit":
        parser.error("--burst requires cases mac-commit")
    if getattr(args, "frame_times", False) and not args.burst:
        parser.error("--frame-times requires cases mac-commit --burst")
    needs_engine = not getattr(args, "dry_run", False) and getattr(args, "case", None) != "installer-appop"
    if needs_engine and not args.runtime:
        parser.error("Specify --runtime for a live session")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Use a positive finite timeout")
    return args


def main(argv=None):
    args = parse_args(argv)
    if getattr(args, "case", None) == "tap-frames":
        import lab_taps
        if args.dry_run:
            return lab_taps.preview()
        require(args.adb, "Specify --adb for tap-frames")
        args.runtime = args.runtime.absolute()
        with ExitStack() as stack:
            return lab_taps.run(Lab(stack, args), args, emit)
    if getattr(args, "case", None) == "controls":
        import lab_controls
        if args.dry_run:
            return lab_controls.preview()
        require(args.adb and args.controls_probe, "Specify --adb and --controls-probe")
        args.runtime = args.runtime.absolute()
        with ExitStack() as stack:
            return lab_controls.run(Lab(stack, args), args, emit)
    if getattr(args, "case", None) == "installer-appop":
        import lab_appop
        return lab_appop.preview(args) if args.dry_run else lab_appop.run(args, emit)
    if getattr(args, "case", None) in WINDOW_CASES:
        import lab_window
        if args.dry_run:
            return lab_window.preview(args.case)
        with ExitStack() as stack:
            return lab_window.run(Lab(stack, args), args, emit)
    if getattr(args, "dry_run", False):
        from lab_plan import preview
        return preview(args)
    with ExitStack() as stack:
        lab = Lab(stack, args)
        if args.command == "cases":
            run_cases(lab, args, emit)
        elif args.command == "displays":
            emit(displays=list(lab.screens().values()))
        elif args.command in ("create", "remove"):
            lab.change(args)
        elif args.command == "launch":
            lab.launch(args)
        elif args.command == "log":
            log_check(lab.guest, args.check)
        elif args.command in ("watch", "field", "lock"):
            require(args.allow_accessibility, "Confirm permission with --allow-accessibility")
            if args.command == "lock":
                return check_lock(stack, lab.guest, args, emit)
            require(args.command != "field" or args.adb, "Field samples need --adb SERIAL")
            Watch(lab.guest, args, emit).run(stack, sys.stdin)


if __name__ == "__main__":
    try:
        main()
    except (EOFError, OSError, ValueError, Unavailable, Rejected, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
