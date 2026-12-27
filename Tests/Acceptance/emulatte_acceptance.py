#!/usr/bin/env python3
"""Run selected acceptance checks against an Emulatte session or a private simulator."""

import argparse
from datetime import datetime, timezone
import errno
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import socket
import subprocess
import sys
import tempfile
import time

from accessibility import accessibility_option, verify_typing
from frames import Unavailable, save_png
from launch import LaunchLog, app_picture, baseline, check_pause, has_content, oriented_size
from protocol import Engine, Guest, Rejected, receive, require

# In execution order. Each check also runs its prerequisites.
CHECKS = {
    "engine": (),
    "pause": ("engine",),
    "list": (),
    "displays": (),
    "notifications": (),
    "clipboard": (),
    "import": (),
    "export": ("import",),
    "install": (),
    "attach": ("engine", "displays"),
    "launch": ("attach", "list"),
    "frame": ("launch",),
    "picture": ("frame",),
    "tap": ("picture",),
    "type": ("tap",),
    "fps": ("frame",),
    "usage": ("engine",),
    "resize": ("attach",),
    "replug": ("attach",),
    "warm": ("frame", "replug"),
    "locked": ("attach", "list"),
}

KEYS = {key: start + index for start, row in (
    (2, "1234567890-="), (16, "qwertyuiop[]"), (30, "asdfghjkl;'\x60"),
    (43, "\\zxcvbnm,./"), (57, " "), (28, "\n"), (15, "\t")
) for index, key in enumerate(row)}
SHIFT = dict(zip('!@#$%^&*()_+{}:"~|<>?', "1234567890-=[];'\x60\\,./"))


def keystrokes(text):
    for char in text:
        key = SHIFT.get(char, char.lower())
        require(char.isascii() and key in KEYS, "Use US keyboard ASCII for --text")
        yield KEYS[key], char.isupper() or char in SHIFT


def elapsed(start):
    return round((time.monotonic() - start) * 1000, 3)


def field(obj, name, kind):
    require(isinstance(obj, dict) and type(obj.get(name)) is kind, f"Invalid {name}")
    return obj[name]


def file_identity(data):
    return {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def check_identity(expected, actual):
    for key in ("size", "sha256"):
        require(actual.get(key) == expected[key], f"File {key} mismatch")


def selected(args):
    wanted = set()

    def include(name):
        if name in wanted:
            return
        wanted.add(name)
        if name in ("install", "export") and not args.interactive:
            return
        for dependency in CHECKS[name]:
            include(dependency)

    for name in CHECKS if args.all else args.checks:
        include(name)
    return [name for name in CHECKS if name in wanted]


class Run:
    def __init__(self, args, sim=None):
        self.args = args
        self.runtime = sim.runtime if sim is not None else args.runtime
        self.save_pictures = sim is not None and args.png
        self.guest = Guest(self.runtime, args.timeout)
        self.engine = None
        self.port = args.port
        self.attached = False
        self.fixture = False
        self.kernel_guest = False
        self.results = {}
        self.metrics = {}
        self.report = dict(started=datetime.now(timezone.utc).isoformat(), host=platform.platform(),
                           runtime=str(self.runtime), port=self.port, size=args.size, hz=args.hz,
                           checks=self.results, measurements=self.metrics)

    def record(self, name, status, detail, start):
        self.results[name] = dict(status=status, detail=detail, duration_ms=elapsed(start))
        print(f"{status:4} {name}  {detail}", flush=True)

    def attempt(self, name, action):
        start = time.monotonic()
        try:
            if name in ("export", "install") and not self.args.interactive:
                raise Unavailable("Requires --interactive")
            if self.kernel_guest and name in ("clipboard", "import", "export", "install",
                                              "notifications", "picture"):
                raise Unavailable("Linux diagnostic has flat colours and no Android services")
            for dependency in CHECKS.get(name, ()):
                if self.results[dependency]["status"] != "pass":
                    raise Unavailable(f"Needs {dependency}")
            self.record(name, "pass", action(), start)
        except Unavailable as error:
            self.record(name, "skip", str(error), start)
        except (OSError, ValueError, KeyError, TypeError, Rejected, EOFError,
                subprocess.SubprocessError) as error:
            self.record(name, "fail", str(error) or type(error).__name__, start)

    def run(self):
        try:
            for name in selected(self.args):
                self.attempt(name, getattr(self, "check_" + name))
        finally:
            if self.attached:
                self.attempt("cleanup", self.unplug)
            if self.engine:
                self.engine.close()
            self.write_report()
        return int(any(row["status"] == "fail" for row in self.results.values()))

    def write_report(self):
        output = self.args.output
        (output / "report.json").write_text(json.dumps(self.report, indent=2) + "\n", encoding="utf-8")
        lines = ["# Emulatte acceptance", "", self.report["started"], self.report["host"],
                 f"Port {self.port}, {self.args.size[0]} × {self.args.size[1]} at {self.args.hz} Hz",
                 "", "| Check | Result | Detail | ms |", "| --- | --- | --- | ---: |"]
        for name, row in self.results.items():
            detail = " ".join(row["detail"].splitlines()).replace("|", "\\|")
            lines.append(f"| {name} | {row['status']} | {detail} | {row['duration_ms']} |")
        lines.extend(["", "## Measurements", ""])
        lines.extend(f"- `{key}` {value}" for key, value in self.metrics.items())
        if "import" in self.report:
            receipt = self.report["import"]
            lines.append(f"- Import source, {receipt['size']} bytes, SHA-256 `{receipt['sha256']}`")
        lines.extend(["", "Draw uses Android Displayed when available, otherwise sustained frame content.",
                      "Cold assumes a prior force-stop. Warm assumes Android kept the app alive.",
                      "FPS counts frame events. RSS is resident memory reported by ps.", ""])
        (output / "report.md").write_text("\n".join(lines), encoding="utf-8")

    def check_engine(self):
        self.engine = Engine(self.runtime, self.port, self.args.timeout)
        return "Connected and subscribed to control.sock"

    def check_pause(self):
        return check_pause(self.engine)

    def check_list(self):
        start = time.monotonic()
        deadline = start + self.args.startup_timeout
        while True:
            try:
                self.guest.timeout = min(self.args.timeout, max(0.001, deadline - time.monotonic()))
                reply = self.guest.call("list")
                break
            except OSError as error:
                if not isinstance(error, (ConnectionError, socket.timeout)) and error.errno not in (
                        errno.ENOENT, errno.ENOTCONN, errno.ETIMEDOUT, errno.EAGAIN):
                    raise
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"Waiting for list, last error was {error}") from error
                time.sleep(min(0.5, max(0, deadline - time.monotonic())))
            finally:
                self.guest.timeout = self.args.timeout
        sdk = self.read_apps(reply)
        self.metrics["first_list_ms"] = elapsed(start)
        self.kernel_guest = sdk == 1 and any(a["package"] == "local.emulatte.linux" for a in self.apps)
        self.fixture = reply.get("fixture") == "acceptance" or self.kernel_guest
        return f"SDK {sdk}, {len(self.apps)} activities" + (" (fixture)" if self.fixture else "")

    def read_apps(self, reply):
        sdk = field(reply, "sdk", int)
        require(sdk > 0, "Invalid SDK")
        self.apps = field(reply, "apps", list)
        for app in self.apps:
            for key in ("package", "activity", "label"):
                field(app, key, str)
        self.report.update(sdk=sdk, apps=self.apps)
        return sdk

    def displays(self):
        displays = field(self.guest.call("displays"), "displays", list)
        for display in displays:
            field(display, "uniqueID", str)
            for key in ("id", "port", "width", "height"):
                require(field(display, key, int) >= (1 if key in ("width", "height") else 0),
                        f"Invalid display {key}")
        return displays

    def check_displays(self):
        displays = self.displays()
        self.report["displays"] = displays
        return f"{len(displays)} physical displays"

    def resolve(self, size):
        deadline = time.monotonic() + self.args.timeout
        while True:
            matches = [d for d in self.displays() if d["port"] == self.port]
            require(len(matches) <= 1, f"Ambiguous port {self.port}")
            if not size and not matches:
                return
            if size and matches:
                display = matches[0]
                if display["id"] > 0 and (display["width"], display["height"]) == size:
                    return display["id"]
            if time.monotonic() >= deadline:
                raise TimeoutError(f"Port {self.port} expected {size or 'off'}, saw {matches}")
            time.sleep(0.15)

    def mode(self, size):
        self.size = size
        self.mode_start = time.monotonic()
        self.engine.send(f"display {self.port} {size[0]} {size[1]} {self.args.hz}")
        self.attached = True
        return self.resolve(size)

    def check_attach(self):
        require(all(d["port"] != self.port for d in self.displays()), "Port already in use")
        display = self.mode(self.args.size)
        return f"Port {self.port} maps to Android display {display}"

    def component(self):
        name = self.args.activity or ("local.emulatte.lime" if self.fixture else "com.android.settings")
        package, _, activity = name.partition("/")
        matches = [a for a in self.apps if a["package"] == package
                   and (not activity or a["activity"] == activity)]
        require(len(matches) == 1, f"Choose one listed --activity PACKAGE/ACTIVITY for {name}")
        return dict(package=package, activity=matches[0]["activity"])

    def check_launch(self):
        component = self.component()
        display = self.resolve(self.size)
        self.log = LaunchLog(self.args)
        self.baseline = baseline(self.engine)
        self.launch_start = self.guest.launch(**component, display=display)
        return f"{component['package']}/{component['activity']} on display {display}"

    def frame(self, since, *, changed=None, new_layout=False):
        deadline = time.monotonic() + self.args.timeout
        engine = self.engine
        layout_seen = not new_layout
        while time.monotonic() < deadline:
            when, fields = engine.event(deadline)
            if when < since:
                continue
            if fields[0] == "frames":
                layout_seen = True
            if fields[0] != "frame" or not layout_seen or not engine.ring:
                continue
            layout = engine.layout
            if (layout.width, layout.height) != self.size:
                continue
            rgb = engine.ring.snapshot(int(fields[2]), exact=True)
            if rgb is None:
                continue
            if changed is not None and (rgb == changed or not has_content(layout, rgb)):
                continue
            return rgb
        raise TimeoutError("No matching fresh frame")

    def screenshot(self, name, rgb):
        if self.save_pictures:
            save_png(self.args.output / (name + ".png"), self.engine.layout, rgb)

    def drawn(self, prefix):
        if self.kernel_guest:
            return self.frame(self.launch_start)
        _, rgb, measurements = app_picture(self.engine, self.launch_start, self.baseline,
                                           self.size, self.component()["package"], self.log)
        for key, value in measurements.items():
            self.metrics[prefix + "_" + key] = value
        return rgb

    def check_frame(self):
        self.before = self.drawn("cold")
        self.screenshot("first", self.before)
        return "Diagnostic frame" if self.kernel_guest else "App content persisted after launch"

    def check_picture(self):
        require(has_content(self.engine.layout, self.before), "No app content")
        self.screenshot("picture", self.before)
        return "Interior contrast exceeds the transition threshold"

    def check_tap(self):
        x, y = [int(v * 32767 + 0.5) for v in self.args.tap]
        before = self.engine.ring.snapshot()
        if before is None:
            before = self.before
        start = time.monotonic()
        try:
            self.engine.send(f"touch {self.port} 1:{x}:{y}")
        finally:
            self.engine.send(f"touch {self.port}")
        after = self.frame(start, changed=before)
        self.screenshot("tap", after)
        return f"RGB changed after touch at {x}, {y}"

    def check_type(self):
        if not self.args.allow_accessibility:
            raise Unavailable("Requires --allow-accessibility")
        return verify_typing(self.guest, self.port, self.resolve(self.size),
                             self.component()["package"], self.args.text, self.send_keys)

    def send_keys(self):
        for code, shift in keystrokes(self.args.text):
            try:
                if shift:
                    self.engine.send("key 42 1")
                try:
                    self.engine.send(f"key {code} 1")
                finally:
                    self.engine.send(f"key {code} 0")
            finally:
                if shift:
                    self.engine.send("key 42 0")

    def check_fps(self):
        start = time.monotonic()
        end = start + self.args.seconds
        count = 0
        while time.monotonic() < end:
            try:
                when, fields = self.engine.event(end)
            except TimeoutError:
                break
            if start <= when < end and fields[0] == "frame":
                count += 1
        self.metrics.update(frame_events=count, sample_seconds=self.args.seconds,
                            fps=round(count / self.args.seconds, 3))
        return f"{count} events over {self.args.seconds} seconds"

    def check_usage(self):
        try:
            if self.args.simulate and self.args.pid is None:
                pid = os.getpid()
            else:
                pid = self.engine.vmm_pid(self.args.pid)
            sample = subprocess.check_output(["ps", "-p", str(pid), "-o", "%cpu=", "-o", "rss="],
                                             env=dict(os.environ, LC_ALL="C"), text=True)
        except (OSError, subprocess.CalledProcessError, Unavailable) as error:
            raise Unavailable(f"Cannot sample engine ({error}), specify the engine PID with --pid") from error
        cpu, rss = sample.split()
        self.metrics.update(pid=pid, cpu_percent=float(cpu), rss_kib=int(rss))
        return f"PID {pid}, {cpu}% CPU, {rss} KiB RSS"

    def check_resize(self):
        size = self.args.resize
        self.mode(size)
        rgb = self.frame(self.mode_start, new_layout=True)
        self.screenshot("resize", rgb)
        return f"New layout and frame at {size[0]} × {size[1]}"

    def unplug(self):
        start = time.monotonic()
        self.engine.send(f"display {self.port} off")
        self.attached = False
        self.resolve(None)
        # A layout can still be in flight on the separate subscription socket.
        # Only a display that stayed idle can time out without frames-off.
        try:
            self.engine.wait("frames-off", start)
        except TimeoutError:
            if self.engine.layout is not None:
                raise
        return f"Port {self.port} removed"

    def check_replug(self):
        self.unplug()
        display = self.mode(self.args.size)
        # A new display may be idle until the warm launch requests content.
        return f"Observed removal and reattachment on Android display {display}"

    def check_warm(self):
        detail = self.check_launch()
        self.drawn("warm")
        return detail

    def check_locked(self):
        component = self.component()
        if not self.fixture:
            if self.args.interactive:
                input("Lock Android, then press Return to test launch denial. ")
            elif self.args.all:
                raise Unavailable("Run locked separately with Android already locked")
        display = self.resolve(self.size)
        was_locked = self.fixture and field(self.guest.call("status"), "locked", bool)
        try:
            if self.fixture and not was_locked:
                self.guest.call("test.lock", locked=True)
            try:
                self.guest.call("launch", **component, display=display)
            except Rejected as error:
                require(error.code == "locked", f"Expected locked, got {error.code}")
                return "Launch refused with code locked"
            raise ValueError("Launch succeeded while expecting a locked guest")
        finally:
            if self.fixture and not was_locked:
                self.guest.call("test.lock", locked=False)

    def check_notifications(self):
        allowed = field(self.guest.call("notifications.status"), "allowed", bool)
        return f"Notification access allowed = {allowed}"

    def check_clipboard(self):
        text = "Emulatte acceptance"
        self.guest.call("clipboard.set", text=text)
        try:
            self.guest.call("clipboard.get")
        except Rejected as error:
            if "Sensitive items cannot be exported" in str(error):
                return "Set accepted, sensitive readback refused"
            raise
        raise ValueError("Expected sensitive clipboard readback to be blocked")

    def check_import(self):
        data = os.urandom(65537)
        self.identity = file_identity(data)
        name = f"acceptance-{self.identity['sha256'][:12]}.bin"
        with self.guest.request("file.import", name=name, size=len(data)) as (sock, stream):
            sock.sendall(data)
            reply = receive(stream)
        self.imported = field(reply, "name", str)
        require(self.imported, "Empty import receipt")
        self.report["import"] = dict(name=self.imported, **self.identity)
        if "sha256" in reply or "size" in reply:
            check_identity(self.identity, reply)
            return f"{self.imported}, size and SHA-256 verified by fixture"
        return f"{self.imported}, receipt only. Run interactive export to verify size and SHA-256"

    def check_export(self):
        print(f"Select {self.imported} in Android Downloads", flush=True)
        digest = hashlib.sha256()
        size = self.guest.export(self.imported, digest)
        check_identity(self.identity, dict(size=size, sha256=digest.hexdigest()))
        return f"Matched {size} bytes and SHA-256"

    def check_install(self):
        if not self.args.apk or not self.args.install_package:
            raise Unavailable("Supply --apk and --install-package")
        print("Confirm the installation in Android System", flush=True)
        self.guest.install(self.args.install_package, self.args.apk)
        if "list" in self.results:
            self.read_apps(self.guest.call("list"))
        return f"Guest confirmed installation of {self.args.install_package}"


def dimensions(text):
    width, height = map(int, text.lower().split("x"))
    if not (64 <= width <= 8192 and 64 <= height <= 8192):
        raise argparse.ArgumentTypeError("Each side must be 64 to 8192 pixels")
    return width, height


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--runtime", type=Path)
    source.add_argument("--simulate", action="store_true", help="start a private test simulator")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("checks", nargs="*", help=", ".join(CHECKS))
    parser.add_argument("--output", type=Path, default=Path("acceptance-" + datetime.now().strftime(
        "%Y%m%d-%H%M%S-%f")), help="new directory for reports")
    parser.add_argument("--png", action="store_true", help="save synthetic pictures with --simulate")
    parser.add_argument("--port", type=int, default=1)
    parser.add_argument("--size", type=dimensions, default="720x1280")
    parser.add_argument("--resize", type=dimensions, default="960x720")
    parser.add_argument("--hz", type=int, default=60)
    parser.add_argument("--adb", metavar="SERIAL")
    parser.add_argument("--activity", help="PACKAGE or PACKAGE/ACTIVITY from list")
    parser.add_argument("--tap", type=float, nargs=2, default=(0.5, 0.5), metavar=("X", "Y"))
    parser.add_argument("--text", default="Emulatte 17")
    parser.add_argument("--seconds", type=float, default=5, help="frame event sample length")
    parser.add_argument("--timeout", type=float, default=10, help="socket and event wait in seconds")
    parser.add_argument("--startup-timeout", type=float, default=60, help="list retry window")
    parser.add_argument("--pid", type=int, help="engine PID if peer lookup is unavailable")
    accessibility_option(parser)
    parser.add_argument("--interactive", action="store_true")
    parser.add_argument("--apk", type=Path)
    parser.add_argument("--install-package")
    args = parser.parse_args(argv)
    if args.png and not args.simulate:
        parser.error("--png requires --simulate because external runtimes lack verified Android redaction")
    if args.simulate and args.adb:
        parser.error("--adb needs a live runtime")
    if args.activity:
        args.size = oriented_size(args.size, args.activity.partition("/")[0])
    if args.all == bool(args.checks) or set(args.checks).difference(CHECKS):
        parser.error("Choose --all or named checks from " + ", ".join(CHECKS))
    if not 1 <= args.port <= 15 or not 24 <= args.hz <= 240:
        parser.error("Use app port 1 to 15 and refresh rate 24 to 240 Hz")
    if any(not 0 <= coordinate <= 1 for coordinate in args.tap):
        parser.error("Tap coordinates are fractions between 0 and 1")
    if args.pid is not None and args.pid <= 0:
        parser.error("Use a positive PID")
    if any(not math.isfinite(t) or t <= 0 for t in (args.seconds, args.timeout, args.startup_timeout)):
        parser.error("Durations must be finite and positive")
    if "resize" in selected(args) and args.resize == args.size:
        parser.error("Choose a different --resize size")
    try:
        require(args.text, "Empty --text")
        list(keystrokes(args.text))
    except ValueError as error:
        parser.error(str(error))
    return args


def main(argv=None):
    args = parse_args(argv)
    try:
        args.output.mkdir(mode=0o700, parents=True)
    except OSError as error:
        print(error, file=sys.stderr)
        return 2
    print(f"Reports in {args.output}")
    if args.simulate:
        from sim import Simulator
        with tempfile.TemporaryDirectory(prefix="emu-") as folder, Simulator(folder) as sim:
            return Run(args, sim).run()
    return Run(args).run()


if __name__ == "__main__":
    sys.exit(main())
