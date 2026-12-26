"""Check a running, disposable Emulatte instance or a private simulator."""

import argparse
import base64
from contextlib import ExitStack
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import secrets
import signal
import struct
import subprocess
import tempfile
import time
import uuid

from accessibility import AccessibilityChecks, accessibility_option, check_text
from frames import Unavailable, save_png
from launch import LaunchLog, app_picture, baseline, check_pause, oriented_size
from protocol import (Engine, Guest, Rejected, Unsupported, command, connect, read_exact, receive,
                      require)
from device_state import StateChecks
from device_common import (HUMAN, OPERATIONS, RESTORE, ROOT, SAFE, SERVICE, STOP, check_shape,
                           checked_reply, fields, need, refused)

PAGES = "wifi apps notifications display languages datetime storage accessibility about".split()


def displays(reply):
    rows = checked_reply("displays", reply)["displays"]
    for d in rows:
        require(d["rotation"] in (0, 90, 180, 270) and min(d["density"], d["width"], d["height"]) > 0,
                f"Bad display {d}")
    by_port = {d["port"]: d for d in rows}
    require(len(by_port) == len(rows), f"Duplicate port in {rows}")
    return by_port


class Suite(StateChecks, AccessibilityChecks):
    def __init__(self, args, sim=None):
        require(sim is None or sim.runtime == args.runtime, "Simulator and runtime must match")
        self.args, self.sim = args, sim
        self.guest = Guest(args.runtime, args.timeout)
        self.call = self.guest.call
        self.port = args.port
        self.rows = []
        self.start_epoch = time.time()
        self.started = datetime.now(timezone.utc).isoformat()
        self.engine = self.watch = self.display = self.app = self.test_package = None
        self.token = "emulatte" + secrets.token_hex(8)
        self.missing = "org.example." + self.token
        self.package = args.package or ("local.emulatte.lime" if sim else "com.android.settings")

    def check(self, name, group, expected, action, /, *args, **kwargs):
        start = time.monotonic()
        status = "pass"
        value = None
        try:
            if group == HUMAN:
                need(self.args.interactive, "enable --interactive")
            if group == STOP:
                need(self.args.shutdown, "select --shutdown")
            evidence = value = action(*args, **kwargs)
            if evidence is None:
                evidence = "ok"
        except Unsupported as error:
            status, evidence = "not supported", str(error)
        except Unavailable as error:
            status, evidence = "skipped", str(error)
        except Exception as error:
            code = getattr(error, "code", None)
            status = "fail"
            evidence = f"{code or type(error).__name__}: {error}"
        row = dict(check=name, group=group, status=status, expected=expected, evidence=evidence,
                   seconds=round(time.monotonic() - start, 4))
        self.rows.append(row)
        print(self.line(row), flush=True)
        return value if status == "pass" else None

    @staticmethod
    def line(row):
        detail = row["evidence"]
        if not isinstance(detail, str):
            detail = json.dumps(detail, ensure_ascii=False)
        if row["status"] == "fail":
            detail = f"Expected {row['expected']}. Got {detail}"
        detail = detail.replace("|", "\\|").replace("\n", " ").replace("\r", " ")
        return (f"| {row['check']} | {row['group']} | {row['status']} | "
                f"{row['seconds']:.4f} | {detail} |")

    def report(self):
        data = dict(schema_version=1, started=self.started, target="simulator" if self.sim else "live",
                    results=self.rows)
        (self.args.output / "results.json").write_text(json.dumps(data, indent=2) + "\n")
        lines = ["# Device checks", "", self.started, "", self.header, self.rule,
                 *(self.line(row) for row in self.rows)]
        (self.args.output / "results.md").write_text("\n".join(lines) + "\n", encoding="utf-8")

    header = "| Check | Group | Result | Seconds | Evidence |"
    rule = "| --- | --- | --- | ---: | --- |"

    def run(self):
        self.args.output.mkdir(mode=0o700, parents=True)
        print(self.header, self.rule, sep="\n")
        try:
            with ExitStack() as stack:
                self.check("engine.subscribe", SAFE, "control and event sockets", self.connect, stack)
                self.inspect()
                self.controls()
                self.state_checks()
                self.clipboard_checks()
                self.obb_checks()
                self.display_checks(stack)
                self.check("adb.denials", SAFE, "no new guest service denials", self.denials)
                for path in ("guest", "locked", "sigterm", "parent"):
                    name = "locked.shutdown" if path == "locked" else "shutdown." + path
                    self.check(name, STOP, "engine exit", self.shutdown, path)
        finally:
            self.report()
        return int(any(row["status"] == "fail" for row in self.rows))

    def connect(self, stack):
        self.engine = Engine(self.args.runtime, self.port, self.args.timeout)
        stack.callback(self.engine.close)
        return "subscribed"

    def wait_for(self, read, matches):
        deadline = time.monotonic() + self.args.timeout
        while True:
            value = read()
            if matches(value):
                return value
            if time.monotonic() >= deadline:
                raise TimeoutError(f"Last observation: {value}")
            time.sleep(0.1)

    def reject(self, op, code=None, **args):
        return refused(lambda: self.call(op, **args), code)

    def inspect(self):
        self.check("list", SAFE, "launcher metadata", self.list_apps)
        self.check("image.info", SAFE, "build metadata and features", self.image)
        self.check("app.info", SAFE, "details matching list", self.app_info)
        for size in (None, 48, 1024):
            self.check(f"icon.{size or 'default'}", SAFE, "square PNG and adaptive flag", self.icon, size)
        for op, args in [
            ("icon", dict(size=47, package=self.package)),
            ("icon", dict(size=1025, package=self.package)),
            ("settings.open", dict(page="unknown", display=0)),
            ("location.set", dict(enabled="true")),
            ("clock.set", dict(millis=0)),
            ("clock.set", dict(millis=int(time.time()*1000), timezone="Invalid")),
            ("host.state", dict(fontScale=2.01)), ("host.state", dict(appearance="blue")),
            ("host.state", dict(hour24=24)), ("host.state", dict(languages=[])),
            ("host.state", dict(reduceMotion=1)), ("host.state", dict(increaseContrast="yes")),
            ("host.state", dict(resume=["unknown"])), ("install", dict(package=self.missing, parts=[])),
            ("file.import", dict(name="bad/name", size=0)),
            ("content.offer", dict(package=self.package, display=0, text="a", files=["a"])),
        ]:
            suffix = {"icon": str(args.get("size")), "content.offer": "mixed",
                      "install": "parts"}.get(
                          op, "timezone" if "timezone" in args else next(iter(args)))
            self.check(f"{op}.invalid.{suffix}", SAFE, "error without code", self.reject, op, **args)
        for op in ("uninstall", "app.info", "app.stop", "app.settings", "app.clear.request"):
            self.check(op + ".missing", SAFE, "not_installed", self.reject, op, "not_installed",
                       package=self.missing, display=0)
        for op in ("uninstall", "app.stop", "app.clear.request"):
            self.check(op + ".protected", SAFE, "refused", self.reject, op, "refused",
                       package=SERVICE, display=0)
        self.check("uninstall.system", SAFE, "refused", self.system_refusal)
        self.check("notifications.status", SAFE, "boolean allowed", self.notifications_status)
        self.check("notifications.request", HUMAN, "current access", self.notifications_request)
        self.check("notifications.watch", SAFE, "ready or denied without access", self.notifications)
        for op in ("notifications.open", "notifications.dismiss"):
            args = self.notification_args(op)
            self.check(op + ".invalid", SAFE, "refused", self.reject, op, "refused",
                       id="not a token", **args)
            self.check(op + ".unknown", SAFE, "stale", self.reject, op, "stale",
                       id=str(uuid.uuid4()), **args)
        self.check("folder.attach", SAFE, "root accepted, second share denied", self.folder)
        self.check("text.attach", SAFE, "ready then idle or editor", self.text, False)
        for port in (-1, 16):
            self.check(f"text.attach.invalid.{port}", SAFE, "invalid port", self.reject,
                       "text.attach", port=port)
        self.check("displays", SAFE, "physical modes, rotation and density", self.read_displays)

    def system_refusal(self):
        package = self.package
        if self.call("app.info", package=package)["system"] is not True:
            package = "com.android.settings"
            need(self.call("app.info", package=package)["system"] is True, "no known system app")
        return self.reject("uninstall", "refused", package=package)

    def list_apps(self):
        reply = checked_reply("list", self.call("list"))
        self.apps = reply["apps"]
        self.app = next((a for a in self.apps if a["package"] == self.package), None)
        require(reply["sdk"] > 0 and self.apps, "Expected a positive SDK and launcher activities")
        return dict(sdk=reply["sdk"], activities=len(self.apps), selected=self.app)

    def image(self):
        return checked_reply("image.info", self.call("image.info"))["image"]

    def app_info(self):
        need(self.app, f"No launcher for {self.package}")
        info = checked_reply("app.info", self.call("app.info", package=self.package))
        for key in ("versionName", "versionCode", "system"):
            require(info[key] == self.app[key], f"{key} disagrees: {info[key]} vs {self.app[key]}")
        actual = {(a["activity"], a["label"]) for a in info["activities"]}
        expected = {(a["activity"], a["label"]) for a in self.apps if a["package"] == self.package}
        require(actual == expected, f"Expected {expected}, got {actual}")
        return dict(label=info["label"], version=info["versionCode"], activities=len(actual),
                    permissions=len(info["permissions"]))

    def icon(self, size):
        reply = self.call("icon", package=self.package, **({"size": size} if size else {}))
        data = base64.b64decode(fields(reply, adaptive=bool, png=str)["png"], validate=True)
        require(data.startswith(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR"), "Invalid PNG")
        dims = struct.unpack(">II", data[16:24])
        require(dims == (size or 192,) * 2, f"Got {dims}")
        return dict(size=dims, adaptive=reply["adaptive"])

    def notifications_status(self):
        return fields(self.call("notifications.status"), allowed=bool)

    def notifications_request(self):
        allowed = self.notifications_status()["allowed"]
        reply = self.call("notifications.request")
        require(reply["allowed"] is allowed, str(reply))
        return reply

    def notification_args(self, op):
        if op == "notifications.dismiss":
            return {}
        return dict(package=self.package, activity=self.app["activity"] if self.app else "missing",
                    display=self.display["id"] if self.display else 0)

    def notifications(self, locked=False):
        if not self.notifications_status()["allowed"]:
            result = self.reject("notifications.watch", "revoked")
            if locked:
                raise Unavailable("notification access off")
            return result
        with self.guest.request("notifications.watch") as pair:
            event = receive(pair[1])["event"]
            need(event != "disconnected", "listener not yet bound")
            require(event == "ready", event)
            if locked:
                self.quiet(pair)
            elif self.sim:
                # Never open or clear a real user's notification during a device check.
                for op in ("notifications.open", "notifications.dismiss"):
                    self.sim.post_notification()
                    post = receive(pair[1])
                    require(post["event"] == "posted", "Expected a simulated notification")
                    args = dict(id=post["id"], **self.notification_args(op))
                    self.call(op, **args)
                    removed = receive(pair[1])
                    require(removed["event"] == "removed" and removed["id"] == post["id"],
                            "Expected removal of the same notification")
                    self.reject(op, "stale", **args)
                self.sim.post_notification(ongoing=True)
                self.reject("notifications.dismiss", "refused", id=receive(pair[1])["id"])
            return event

    def folder(self):
        with self.guest.request("folder.attach", root=ROOT) as (_, stream):
            receive(stream)
            return self.reject("folder.attach", root=ROOT)

    def text(self, locked):
        return check_text(self.guest, self.port, locked)

    def send(self, line):
        return need(self.engine, "no control connection").send(line)

    def controls(self):
        self.check("engine.stats", SAFE, "nonnegative counters", self.stats)
        for line in ("motion 0 9.81 0 0 0 0 10 20 30", "location 0 0 10 5 0 0", "microphone on"):
            group = HUMAN if line == "microphone on" else RESTORE
            self.check("engine." + line.split()[0], group, "accepted then off", self.feed, line)
        self.check("engine.microphone.off", RESTORE, "microphone off accepted", self.send, "microphone off")
        self.check("engine.pause.resume", RESTORE, "paused then resumed", self.pause)
        self.check("engine.subscribe.none", RESTORE, "pause events without frames", self.no_frames)

    def no_frames(self):
        need(self.engine, "no control connection")
        with ExitStack() as stack:
            sock = connect(stack, self.args.runtime / "control.sock", self.args.timeout)
            stream = stack.enter_context(sock.makefile("rb"))
            command(sock, stream, "subscribe none")
            self.pause()
            seen = []
            deadline = time.monotonic() + self.args.timeout
            while time.monotonic() < deadline:
                event = stream.readline().decode().split()
                require(event and event[0] not in ("frames", "frame", "frames-off"), str(event))
                if event[0] in ("paused", "resumed"):
                    seen.append(event[0])
                if seen == ["paused", "resumed"]:
                    return seen
            raise TimeoutError(str(seen))

    def stats(self):
        stats = self.send("stats")
        counters = dict(item.split("=") for item in stats.split())
        require({"cpu0.mmio", "disk.flushes", "net.tcp", "net.udp"} <= counters.keys()
                and all(value.isdigit() for value in counters.values()), stats)
        return f"{len(counters)} counters, cpu0.mmio={counters['cpu0.mmio']}"

    def feed(self, line):
        off = line.split()[0] + " off"
        try:
            self.send(line)
        finally:
            self.send(off)
        return f"{line}, {off}"

    def pause(self):
        return check_pause(need(self.engine, "no engine"))

    def read_displays(self):
        return displays(self.call("displays"))

    def watch_start(self, stack):
        pair = stack.enter_context(self.guest.request("displays.watch"))
        snapshot = self.snapshot(pair)
        current = self.read_displays()
        require(snapshot == current, f"Expected {current}, got {snapshot}")
        self.watch = pair
        return snapshot

    @staticmethod
    def snapshot(pair):
        reply = receive(pair[1])
        require(reply["event"] == "displays", str(reply))
        return displays(reply)

    def changed(self, matches):
        sock, _ = need(self.watch, "no initial snapshot")
        deadline = time.monotonic() + self.args.timeout
        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError("No matching display snapshot")
                sock.settimeout(remaining)
                snapshot = self.snapshot(self.watch)
                if matches(snapshot.get(self.port)):
                    require(snapshot == self.read_displays(), f"Stale snapshot {snapshot}")
                    return snapshot
        finally:
            sock.settimeout(self.args.timeout)

    def display_checks(self, stack):
        self.check("displays.watch.initial", SAFE, "same snapshot as displays", self.watch_start, stack)
        owned = False
        width, height = oriented_size((720, 1280), self.package)
        try:
            def attach():
                nonlocal owned
                need(self.port not in self.read_displays(), f"port {self.port} occupied")
                self.send(f"display {self.port} {width} {height} 60")
                owned = True
                self.display = self.mode(width, height)
                return self.display

            self.check("display.attach", RESTORE, f"{width} x {height} on free port", attach)
            self.check("displays.watch.add", SAFE, "new port in snapshot", self.watch_mode)
            self.check("engine.subscribe.port", SAFE, "only requested port", self.filtered)
            self.check("adb.focus", SAFE, "launched package resumed on test display", self.focus)
            self.accessibility()
            resized = self.check("display.resize", RESTORE, "960 x 720 in both protocols", self.resize)
            self.check("displays.watch.resize", SAFE, "changed panel size", self.watch_mode, resized)
            self.check("displays.watch.rotate", RESTORE, "quarter turn with unchanged panel",
                       self.rotate)
            self.densities()
            for op in ("app.settings", "app.clear.request"):
                self.check(op, RESTORE, "page accepted", self.on_display, op, package=self.package)
            for page in PAGES:
                self.check("settings.open." + page, RESTORE, "page accepted", self.on_display,
                           "settings.open", page=page)
            self.file_checks()
            # Exercise bulk transfers without requesting real logs or display contents.
            if self.sim:
                self.check("diagnostics.log", SAFE, "complete log stream", self.simulated_log)
                self.check("capture.frames", SAFE, "raw frame and stop", self.simulated_capture)
                self.check("capture.stop", SAFE, "late stop acknowledged", self.call,
                           "capture.stop", display=self.display["id"] if self.display else 0, session=self.token)
            try:
                self.check("install", HUMAN, "new test package", self.install)
                self.lock_checks()
                self.check("app.stop", HUMAN, "test package stopped", self.stop_test)
                self.check("uninstall.cancel", HUMAN, "cancelled and still installed", self.remove, True)
            finally:
                self.check("uninstall", HUMAN, "test package absent", self.remove, False)
        finally:
            self.check("display.remove", RESTORE, "frames-off and port absent", self.unplug, owned)
        self.check("displays.watch.remove", SAFE, "port removed from snapshot", self.removed, owned)
        self.check("display.density.detached", SAFE, "rejected", self.detached, owned)

    def watch_mode(self, changed=True):
        need(self.display and changed, "no mode change")
        return self.changed(lambda d: d and d == self.display)

    def mode(self, width, height):
        def matches(items):
            d = items.get(self.port)
            return d and (d["width"], d["height"]) == (width, height)
        return self.wait_for(self.read_displays, matches)[self.port]

    def on_display(self, op, **fields):
        d = need(self.display, "no test display")
        return self.call(op, display=d["id"], **fields)

    def filtered(self):
        with ExitStack() as stack:
            try:
                need(self.display, "no test display")
                sock = connect(stack, self.args.runtime / "control.sock", self.args.timeout)
                stream = stack.enter_context(sock.makefile("rb"))
                command(sock, stream, f"subscribe {self.port}")
            finally:
                # An idle display may never publish. Keep the subscription open
                # across launch, and still test launch on older engines.
                self.check("launch", RESTORE, "sustained app content after launch", self.launch)
            deadline = time.monotonic() + self.args.timeout
            seen = set()
            while time.monotonic() < deadline:
                sock.settimeout(max(0, deadline - time.monotonic()))
                event = stream.readline().decode().split()
                require(event, "event socket closed")
                if event[0] in ("frames", "frames-off", "frame"):
                    require(int(event[1]) == self.port, f"Unrequested {event}")
                    seen.add(event[0])
                    if seen >= {"frames", "frame"}:
                        return f"layout and frame for {self.port}"
            raise TimeoutError(f"Events: {seen}")

    def picture(self, since):
        deadline = time.monotonic() + self.args.timeout
        while time.monotonic() < deadline:
            when, event = self.engine.event(deadline)
            if when < since or event[0] != "frame" or not self.engine.ring:
                continue
            layout = self.engine.layout
            if (layout.width, layout.height) != (self.display["width"], self.display["height"]):
                continue
            rgb = self.engine.ring.snapshot(self.engine.sequence)
            if rgb is not None:
                return rgb
        raise TimeoutError("No matching frame")

    def launch(self):
        app = need(self.app, "no matching launcher")
        need(self.display, "no test display")
        log = LaunchLog(self.args)
        before = baseline(self.engine)
        start = self.guest.launch(package=self.package, activity=app["activity"], display=self.display["id"])
        size = (self.display["width"], self.display["height"])
        layout, rgb, timings = app_picture(self.engine, start, before, size, self.package, log)
        png = None
        if self.sim is not None:
            png = "launch.png"
            save_png(self.args.output / png, layout, rgb)
        return dict(package=self.package, display=self.display["id"], png=png, **timings)

    def resize(self):
        need(self.display, "no test display")
        start = time.monotonic()
        self.send(f"display {self.port} 960 720 60")
        self.display = self.mode(960, 720)
        self.picture(start)
        return self.display

    def rotate(self):
        need(self.display and self.watch, "no display watch")
        with self.guest.request("displays.watch") as second:
            before = self.snapshot(second)[self.port]
        if self.sim:
            with self.sim.lock:
                screen = self.sim.screens[self.port]
                screen.rotation = (screen.rotation + 90) % 360
                self.sim.display_event()
        else:
            package = need(self.args.rotate_package, "supply --rotate-package with portrait activity")
            app = need(next((a for a in self.apps if a["package"] == package), None),
                       "rotation app missing")
            self.on_display("launch", package=package, activity=app["activity"])
        after = self.changed(lambda d: d and (d["rotation"] - before["rotation"]) % 180 == 90)[self.port]
        require(all(before[k] == after[k] for k in ("width", "height", "port", "id")), str(after))
        self.display = after
        return dict(rotation=after["rotation"], panel=[after["width"], after["height"]])

    def densities(self):
        original = self.display and self.display["density"]
        try:
            for value in (72, 240, 480, 640):
                self.check(f"display.density.{value}", RESTORE, f"{value} dpi only on test port",
                           self.density, value)
            for name, args in [("low", dict(density=71)), ("high", dict(density=641)),
                               ("primary", dict(display=0)), ("port", dict(port=self.port % 15 + 1))]:
                self.check("display.density." + name, RESTORE, "rejected", self.bad_density, args)
        finally:
            self.check("display.density.restore", RESTORE, "original dpi", self.density, original)

    def density(self, value):
        need(self.display and value and 72 <= self.display["density"] <= 640,
             "no restorable original density")
        before = self.read_displays()
        other = {k: d["density"] for k, d in before.items() if k != self.port}
        self.on_display("display.density", density=value, port=self.port)
        current = self.wait_for(self.read_displays, lambda ds: ds[self.port]["density"] == value)
        require(other == {k: d["density"] for k, d in current.items() if k != self.port},
                f"Other displays changed: {before} to {current}")
        if self.watch and before[self.port]["density"] != value:
            self.changed(lambda d: d and d["density"] == value)
        return dict(density=value, unchanged=other)

    def bad_density(self, overrides):
        d = need(self.display, "no test display")
        args = dict(display=d["id"], port=self.port, density=d["density"])
        return self.reject("display.density", **{**args, **overrides})

    def unplug(self, owned):
        need(owned, "no port attached")
        start = time.monotonic()
        self.send(f"display {self.port} off")
        self.engine.wait("frames-off", start)
        return self.wait_for(self.read_displays, lambda ds: self.port not in ds)

    def removed(self, owned):
        need(owned, "no port attached")
        return self.changed(lambda d: d is None)

    def detached(self, owned):
        need(owned and self.port not in self.read_displays(), "no disconnected display")
        return self.bad_density({})

    def upload(self, op, name, data, **args):
        with self.guest.request(op, name=name, size=len(data), **args) as (sock, stream):
            sock.sendall(data)
            return receive(stream)

    @staticmethod
    def obb_error(error):
        if error.code == "unavailable":
            raise Unavailable("unavailable: restart Android for expansion file access")
        if error.code == "refused" or (not error.code and "Allow Emulatte Guest Service to install"
                                       in str(error)):
            raise Unavailable("refused: allow the guest service to install unknown apps, "
                              "then restart Android")

    def invalid_obb(self, op, expected, **args):
        try:
            self.call(op, package=self.package, **args)
        except Rejected as error:
            self.obb_error(error)
            require(error.code is None and expected in str(error), f"{error.code}: {error}")
            return str(error)
        raise ValueError("unexpected success")

    def obb_list(self):
        try:
            reply = self.call("obb.list", package=self.package)
        except Rejected as error:
            self.obb_error(error)
            raise
        reply = checked_reply("obb.list", reply)
        require(reply["free"] >= 0, "free space is negative")
        return {f["name"]: f["size"] for f in reply["files"]}

    def obb_checks(self):
        name = self.token + ".obb"
        data = self.token.encode()
        before = self.check("obb.list", SAFE, "file names and sizes", self.obb_list)
        listing = self.rows[-1]["evidence"]

        self.check("obb.import.invalid.name", SAFE, "invalid file name", self.invalid_obb,
                   "obb.import", "single .obb file name", name="bad.txt", size=0)

        def missing():
            if before is None:
                raise Unavailable(f"Cannot establish a missing file. obb.list: {listing}")
            need(name not in before, "test file already exists")
            return self.invalid_obb("obb.remove", "No such expansion file", name=name)

        self.check("obb.remove.invalid.missing", SAFE, "missing expansion file", missing)

        def write():
            need(before is not None and name not in before, "cannot establish fresh name")
            self.upload("obb.import", name, data, package=self.package)
            actual = self.obb_list()
            require(actual == {**before, name: len(data)}, str(actual))
            return f"{name}, {len(data)} bytes"

        def remove():
            need(before is not None and name not in before and name in self.obb_list(), "no new OBB")
            self.call("obb.remove", name=name, package=self.package)
            actual = self.obb_list()
            require(actual == before, f"Expected {before}, got {actual}")
            return "original listing restored"

        try:
            self.check("obb.import", RESTORE, "new OBB listed with exact size", write)
        finally:
            self.check("obb.remove", RESTORE, "original listing", remove)

    def simulated_capture(self):
        need(self.display, "no test display")
        display = self.read_displays()[self.port]
        args = dict(display=display["id"], uniqueID=display["uniqueID"], durationMs=5000)
        events = OPERATIONS["capture.frames"]["events"]
        with self.guest.request("capture.frames", **args) as (_, stream):
            ready = receive(stream)
            check_shape(ready, events["ready"], "ready")
            require(ready["event"] == "ready" and ready["display"] == args["display"]
                    and ready["session"], str(ready))
            frame = receive(stream)
            check_shape(frame, events["FRAME"], "FRAME")
            require(frame["event"] == "FRAME" and frame["sequence"] == 1
                    and frame["format"] == "RGBX8888" and frame["timestampNs"] > 0
                    and frame["width"] == display["width"] and frame["height"] == display["height"]
                    and frame["bytes"] == display["width"] * display["height"] * 4, str(frame))
            require(read_exact(stream, frame["bytes"]) == b"\x00\xff\x00\xff" * (frame["bytes"] // 4),
                    "Expected a packed green frame")
            self.call("capture.stop", display=args["display"], session=self.token)
            self.reject("capture.frames", "busy", **args)
            self.call("capture.stop", display=args["display"], session=ready["session"])
            require(stream.read(1) == b"", "Expected EOF on stop")
            return frame

    def simulated_log(self):
        with self.guest.request("diagnostics.log") as (_, stream):
            receive(stream)
            total = 0
            while True:
                size, = struct.unpack(">I", read_exact(stream, 4))
                if not size:
                    break
                total += size
                require(size <= 32 * 1024 and total <= 512 * 1024, "Log too large")
                read_exact(stream, size)
            receive(stream)
            require(total > 0, "Empty log")
            return total

    def file_checks(self):
        names = []
        group = RESTORE if self.sim or self.args.adb else HUMAN
        target = self.args.receiver or (self.package if self.sim else None)
        payload = self.token.encode()

        def send(suffix):
            name = self.token + suffix
            if not self.sim and self.args.adb:
                self.absent(name)
            if not self.sim and not self.args.adb:
                print(f"Keep {name} in Downloads until the cleanup prompt.", flush=True)
            names.append(name)
            result = self.upload("file.import", name, payload)
            require(result["name"] == name, f"Assigned {result['name']}, inspect Downloads")
            return name

        def offer(mode):
            need(target, "supply --receiver with share handlers")
            if mode == "text":
                return self.on_display("content.offer", package=target, text="café")
            need(first and (mode == "single" or second), "import missing")
            return self.on_display("content.offer", package=target,
                                   files=[first] if mode == "single" else [first, second])

        def export():
            need(second, "no second download")
            print(f"Pick {second} in Downloads.", flush=True)
            digest = hashlib.sha256()
            count = self.guest.export(second, digest)
            require(count == len(payload) and digest.digest() == hashlib.sha256(payload).digest(),
                    f"Got {count} bytes, SHA-256 {digest.hexdigest()}")
            return digest.hexdigest()

        try:
            first = self.check("file.import", group, "assigned name", send, ".txt")
            second = self.check("file.import.mixed", group, "assigned name", send, ".bin")
            self.check("file.import.find", group, "same bytes in Downloads", self.find, first, payload)
            for mode in ("text", "single", "mixed"):
                self.check("content.offer." + mode, RESTORE if mode == "text" else group,
                           "share accepted", offer, mode)
            self.check("content.offer.unsupported", SAFE, "unsupported", self.reject, "content.offer",
                       "unsupported", package=SERVICE, display=0, text="acceptance")
            self.check("file.export", HUMAN, "same name, length and digest", export)
        finally:
            for suffix in (".txt", ".bin"):
                name = self.token + suffix
                self.check("file.restore" + suffix, group, "test file gone",
                           self.delete_download, name if name in names else None)

    def install(self):
        package = need(self.args.install_package, "supply --install-package and --apk")
        self.reject("app.info", "not_installed", package=package)
        print(f"Confirm a fresh install of {package} only. Cancel any update.", flush=True)
        if self.args.adb:
            packages = self.adb("shell", "pm", "list", "packages", "--user", "0").splitlines()
            need(packages and "package:" + package not in packages, "package already present or hidden")
        self.guest.install(package, self.args.apk)
        self.test_package = package
        reply = self.call("app.info", package=package)
        require(reply["system"] is False, "Unexpected system package")
        return package

    def stop_test(self):
        package = need(self.test_package, "no new test app")
        return self.call("app.stop", package=package)

    def remove(self, cancel):
        package = need(self.test_package, "no new test app")
        print(f"{'Cancel' if cancel else 'Confirm'} removal of {package}.", flush=True)
        if self.sim:
            self.sim.cancel = cancel
        with self.guest.request("uninstall", package=package) as (sock, stream):
            sock.settimeout(None)
            if cancel:
                refused(lambda: receive(stream), "cancelled")
                self.call("app.info", package=package)
                return "cancelled, still installed"
            receive(stream)
        return self.reject("app.info", "not_installed", package=package)

    def shutdown(self, path):
        need(path == self.args.shutdown, f"selected {self.args.shutdown}")
        engine = need(self.engine, "no control connection")
        if not self.sim:
            pid = engine.pid()
            require(pid > 1 and pid != os.getpid(), f"Invalid peer PID {pid}")
        if path == "locked":
            if self.sim:
                self.sim.locked = True
            else:
                input("Lock Android before shutdown, then press Return. ")
            self.reject("settings.open", "locked", page="wifi", display=0)
        if path in ("guest", "locked"):
            self.call("shutdown")
        elif self.sim:
            self.sim.shutdown = path
        elif path == "sigterm":
            process = subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True,
                                     text=True, timeout=self.args.timeout, check=True)
            need(Path(process.stdout.strip()).name in ("avo-vmm", "avo-vmm-dev"),
                 "control peer is not a known VMM executable")
            os.kill(pid, signal.SIGTERM)
        else:
            print("Exit the engine's parent process now.", flush=True)
        if self.sim:
            require(self.sim.shutdown == ("guest" if path == "locked" else path), "shutdown missing")
            return f"simulated {path} request"
        deadline = time.monotonic() + 30
        engine.control.settimeout(30)
        require(engine.control.recv(1) == b"", "Control socket still sent data")
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return f"control closed, PID {pid} exited"
            time.sleep(0.1)
        raise TimeoutError(f"PID {pid} still present")


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--runtime", type=Path)
    source.add_argument("--simulate", action="store_true")
    parser.add_argument("--output", type=Path, default=Path(datetime.now().strftime("device-%Y%m%d-%H%M%S-%f")))
    parser.add_argument("--port", type=int, default=1)
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--adb", metavar="SERIAL")
    parser.add_argument("--package")
    parser.add_argument("--receiver")
    parser.add_argument("--rotate-package")
    accessibility_option(parser)
    parser.add_argument("--interactive", action="store_true")
    parser.add_argument("--apk", type=Path)
    parser.add_argument("--install-package")
    parser.add_argument("--shutdown", choices=("guest", "locked", "sigterm", "parent"))
    args = parser.parse_args(argv)
    if not 1 <= args.port <= 15 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Use port 1 to 15 and a positive finite timeout")
    if bool(args.apk) != bool(args.install_package) or args.apk and not args.interactive:
        parser.error("Use --interactive, --apk and --install-package together")
    if args.shutdown == "locked" and not args.interactive:
        parser.error("--shutdown locked needs --interactive")
    if args.simulate and args.adb:
        parser.error("--adb needs a live runtime")
    return args


def main(argv=None):
    args = parse_args(argv)
    with ExitStack() as stack:
        sim = None
        if args.simulate:
            from sim import Simulator
            args.runtime = Path(stack.enter_context(tempfile.TemporaryDirectory()))
            sim = stack.enter_context(Simulator(args.runtime, primary=True, icons=True))
            if args.interactive and not args.apk:
                args.apk = args.runtime / "test.apk"
                args.apk.write_bytes(b"simulation")
                args.install_package = "org.example.fixture"
        return Suite(args, sim).run()


if __name__ == "__main__":
    raise SystemExit(main())
