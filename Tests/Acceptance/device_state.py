"""Checks that need an Android observation, a user action or a saved value."""

from contextlib import ExitStack
import hashlib
import select
import shlex
import time
import uuid

from device_common import HUMAN, OPERATIONS, RESTORE, ROOT, SAFE, checked_reply, need
from frames import Unavailable
from launch import adb, foreground
from protocol import receive, require

SETTINGS = {
    "appearance": [("secure", "ui_night_mode")],
    "hour24": [("system", "time_12_24")],
    "fontScale": [("system", "font_scale")],
    "languages": [("system", "system_locales")],
    "reduceMotion": [("global", name) for name in
                     ("window_animation_scale", "transition_animation_scale", "animator_duration_scale")],
    "increaseContrast": [("secure", name) for name in
                         ("contrast_level", "high_text_contrast_enabled", "accessibility_hct_rect_prompt_status")],
}
TARGETS = dict(appearance=("dark", "light"), hour24=(True, False), fontScale=(1.15, 1.0),
               languages=(["en-AU", "fr-FR"], ["en-US"]), reduceMotion=(True, False),
               increaseContrast=(True, False))


def host_items():
    return [key.rstrip("?") for key in OPERATIONS["host.state"]["request"]
            if key.rstrip("?") != "resume"]


class StateChecks:
    def adb(self, *command):
        need(self.args.adb, "needs --adb for observation or restoration")
        return adb(self.args, *command)

    def setting(self, namespace, key):
        return self.adb("shell", "settings", "get", namespace, key)

    def denials(self):
        since = str(self.start_epoch)
        logs = self.adb("logcat", "-d", "-v", "epoch", "-T", since)
        hits = [line for line in logs.splitlines() if "avc: denied" in line
                and ("player_guest_app" in line or "emulatte" in line.lower())]
        require(not hits, str(hits))
        return "no matching SELinux denials"

    def focus(self):
        d = need(self.display, "no test display")

        def resumed():
            dump = self.adb("shell", "dumpsys", "activity", "activities")
            return foreground(dump, d["id"], self.package)

        self.wait_for(resumed, bool)
        return f"{self.package} resumed on display {d['id']}"

    def absent(self, name):
        path = "/sdcard/Download/" + name
        self.adb("shell", "test", "!", "-e", path)

    def find(self, name, payload):
        need(name, "no imported file")
        if self.sim:
            actual = hashlib.sha256(self.sim.downloads[name]).hexdigest()
        else:
            actual = self.adb("shell", "sha256sum", "/sdcard/Download/" + name).split()[0]
        expected = hashlib.sha256(payload).hexdigest()
        require(actual == expected, f"Expected {expected}, got {actual}")
        return actual

    def delete_download(self, name):
        need(name, "no download attempted")
        if self.sim:
            self.sim.downloads.pop(name, None)
        elif self.args.adb:
            require(name in (self.token + ".txt", self.token + ".bin"), "Unexpected name")
            self.adb("shell", "rm", "-f", "/sdcard/Download/" + name)
            self.absent(name)
        else:
            input(f"Delete {name} in Downloads, then press Return. ")
        return name

    def state_checks(self):
        self.check("clock.set.pause", RESTORE, "host time plus 10 s after resume", self.clock)
        self.check("location.set", RESTORE, "both switch values and restoration", self.location)
        self.check("host.state.following", SAFE, "known item names", self.following)
        for key in host_items():
            self.check("host.state." + key, RESTORE, "value applied and restored", self.apply, key)
        self.check("host.state.override", HUMAN, "stop following then resume", self.override)

    def clock(self):
        def now():
            if self.sim:
                return time.time() + self.sim.offset
            return int(self.adb("shell", "date", "+%s"))

        auto = "0" if self.sim else self.setting("global", "auto_time")
        need(auto in ("0", "1"), "cannot determine automatic time")
        offset = now() - time.time()
        try:
            self.call("clock.set", millis=int((time.time() + 10) * 1000))
            self.pause()
            observed = now()
            require(abs(observed - time.time() - 10) <= 3, f"Host {time.time()}, Android {observed}")
            return dict(android=observed, host=time.time())
        finally:
            try:
                self.call("clock.set", millis=int((time.time() + offset) * 1000))
                require(abs(now() - time.time() - offset) <= 3, "Clock offset not restored")
            finally:
                if auto == "1":
                    self.adb("shell", "settings", "put", "global", "auto_time", auto)
                    require(self.setting("global", "auto_time") == auto, "Automatic time not restored")

    def location(self):
        def read():
            if self.sim:
                return self.sim.location
            mode = self.setting("secure", "location_mode")
            need(mode in ("0", "3"), f"Cannot restore location mode {mode}")
            return mode == "3"

        initial = read()
        try:
            for enabled in (not initial, initial):
                self.call("location.set", enabled=enabled)
                self.wait_for(read, lambda observed: observed is enabled)
        finally:
            self.call("location.set", enabled=initial)
            self.wait_for(read, lambda value: value is initial)
        return f"on and off, restored enabled={initial}"

    def following(self, **args):
        reply = checked_reply("host.state", self.call("host.state", **args))
        names = reply["following"] + reply["held"]
        require(len(names) == len(set(names)) and set(names) == set(host_items()),
                f"Expected each of {host_items()} once across following and held, got {names}")
        return reply["following"]

    def read_host(self, key):
        if self.sim:
            return self.sim.settings[key]
        values = [self.setting(*setting) for setting in SETTINGS[key]]
        value = values[0]
        if key == "appearance":
            # The image uses AOSP's default night mode, MODE_NIGHT_NO.
            need(value in ("1", "2", "null"), f"Scheduled or unknown night mode {value}")
            return "dark" if value == "2" else "light"
        if key == "hour24":
            need(value in ("12", "24", "null"), f"Unknown time format {value}")
            return None if value == "null" else value == "24"
        if key == "languages":
            if value in ("", "null"):
                value = (self.adb("shell", "getprop", "persist.sys.locale")
                         or self.adb("shell", "getprop", "ro.product.locale"))
            need(value, "no restorable locale list")
            return value.split(",")
        if key in ("reduceMotion", "increaseContrast"):
            motion = key == "reduceMotion"
            scales = {float(v) if v != "null" else float(motion)
                      for v in (values if motion else values[:2])}
            if scales in ({0}, {1}):
                return (0 if motion else 1) in scales
            return "custom"
        need(value != "null" and 0.85 <= float(value) <= 2, f"Unknown font scale {value}")
        return float(value)

    def saved_settings(self, key):
        if self.sim:
            return {}, None
        # Android can persist font scale and locales in the same snapshot.
        keys = ("fontScale", "languages") if key in ("fontScale", "languages") else (key,)
        saved = {pair: self.setting(*pair) for item in keys for pair in SETTINGS[item]}
        locale = self.adb("shell", "getprop", "persist.sys.locale") if "languages" in keys else None
        return saved, locale

    def restore_setting(self, pair, value):
        if self.setting(*pair) != value:
            if value == "null":
                self.adb("shell", "settings", "delete", *pair)
            else:
                self.adb("shell", "settings", "put", *pair, shlex.quote(value))
            self.wait_for(lambda: self.setting(*pair), lambda v: v == value)

    def restore_locale(self, locale):
        if self.adb("shell", "getprop", "persist.sys.locale") != locale:
            self.adb("shell", "setprop", "persist.sys.locale", shlex.quote(locale))
            self.wait_for(lambda: self.adb("shell", "getprop", "persist.sys.locale"), lambda v: v == locale)

    def restore_host(self, key, initial, saved, locale):
        # Restore each saved row even if the live configuration update fails.
        with ExitStack() as cleanup:
            if locale is not None:
                cleanup.callback(self.restore_locale, locale)
            for pair, value in saved.items():
                cleanup.callback(self.restore_setting, pair, value)
            if initial is not None:
                self.following(resume=[key], **{key: initial})
                self.wait_for(lambda: self.read_host(key), lambda v: v == initial)
        if initial is None:
            self.following(resume=[key])
        self.wait_for(lambda: self.read_host(key), lambda v: v == initial)

    def apply(self, key):
        need(key in TARGETS, f"No restorable Android observation for {key}")
        initial = self.read_host(key)
        need(initial != "custom", "custom Android settings cannot be restored through host.state")
        need(key in self.following(), "user override already active")
        saved, locale = self.saved_settings(key)
        first, alternate = TARGETS[key]
        target = alternate if initial == first else first
        restore = True
        try:
            following = self.following(**{key: target})
            if key not in following:
                require(self.read_host(key) == initial, "Changed a held value")
                restore = False
                raise Unavailable("first request preserved an Android preference")
            self.wait_for(lambda: self.read_host(key), lambda v: v == target)
        finally:
            if restore:
                self.restore_host(key, initial, saved, locale)
        return dict(applied=target, restored=initial)

    def override(self):
        key = "hour24"
        start = self.read_host(key)
        saved, locale = self.saved_settings(key)
        need(key in self.following(), "user override already active")
        try:
            self.following(resume=[key], hour24=True)
            self.wait_for(lambda: self.read_host(key), lambda v: v is True)
            if self.sim:
                self.sim.settings[key] = False
            else:
                input("Switch Android Settings to 12-hour time, then press Return. ")
            require(key not in self.following(hour24=True) and self.read_host(key) is False,
                    "Android change did not hold")
            require(key in self.following(resume=[key], hour24=True), "Still held")
            self.wait_for(lambda: self.read_host(key), lambda v: v is True)
        finally:
            self.restore_host(key, start, saved, locale)
        return "12-hour choice held, resumed 24-hour time"

    @staticmethod
    def quiet(pair):
        # Include bytes already buffered by makefile when it read the ready frame.
        sock, stream = pair
        timeout = sock.gettimeout()
        try:
            sock.setblocking(False)
            require(not stream.peek(1), "Unexpected buffered event")
        finally:
            sock.settimeout(timeout)
        require(not select.select([sock], [], [], 0.25)[0], "Unexpected event or disconnect")
        return "quiet for 0.25 s"

    def clipboard_checks(self):
        group = RESTORE if self.sim else HUMAN
        old = (self.sim.clipboard, self.sim.sensitive) if self.sim else None

        def copy(text):
            if self.sim:
                self.sim.copy(text)
            else:
                input(f"Copy exactly {text!r} as plain text in Android, then press Return. ")

        def next_clip(seq, text):
            copy(text)
            event = receive(need(pair, "no clipboard watch")[1])
            require(event["event"] == "changed" and event["seq"] == seq and event["text"] == text,
                    f"Unexpected event {event.get('event')}, seq={event.get('seq')}")
            return f"seq={seq}, {len(text.encode())} UTF-8 bytes"

        def get():
            require(self.call("clipboard.get")["text"] == "café ☕", "Clipboard text differs")
            return "Unicode matched"

        def oversized():
            need(self.sim, "no Android source for a clip over 1 MiB")
            self.sim.copy("a" * ((1 << 20) + 1))
            return self.quiet(need(pair, "no clipboard watch"))

        def mac():
            self.call("clipboard.set", text="Mac café")
            self.reject("clipboard.get")
            return self.quiet(need(pair, "no clipboard watch"))

        def ready():
            nonlocal pair
            pair = stack.enter_context(self.guest.request("clipboard.watch"))
            reply = receive(pair[1])
            require(reply["event"] == "ready", str(reply))
            return "ready"

        with ExitStack() as stack:
            if old:
                stack.callback(self.sim.copy, *old)
            elif self.args.interactive:
                print("Use a disposable clipboard. This replaces its contents.", flush=True)
            self.check("clipboard.seed", group, "preexisting clip", copy, "before")
            pair = None
            self.check("clipboard.watch", SAFE, "ready", ready)
            self.check("clipboard.watch.busy", SAFE, "busy", self.reject, "clipboard.watch", "busy")
            self.check("clipboard.watch.backlog", group, "no prior text",
                       lambda: self.quiet(need(pair, "no watch")))
            self.check("clipboard.watch.unicode", group, "Unicode seq 1", next_clip, 1, "café ☕")
            self.check("clipboard.get", group, "same Unicode text", get)
            self.check("clipboard.watch.oversized", group, "over 1 MiB filtered", oversized)
            self.check("clipboard.watch.sequence", group, "next seq 2", next_clip, 2, "second")
            self.check("clipboard.set", group, "sensitive, no watch echo", mac)

    def lock_checks(self):
        # A live guest has no RPC for entering or leaving the keyguard.
        group = RESTORE if self.sim else HUMAN
        if self.sim:
            old = self.sim.locked
            clip = self.sim.clipboard, self.sim.sensitive
            self.sim.locked = True
        elif self.args.interactive:
            input("Lock Android and leave the keyguard showing. Press Return. ")
        try:
            self.lock_matrix(group)
        finally:
            if self.sim:
                self.sim.copy(*clip)
                self.sim.locked = old
            elif self.args.interactive:
                input("Unlock Android, then press Return. ")

    def lock_matrix(self, group):
        display = self.display["id"] if self.display else 0
        package = self.package
        test = self.test_package
        activity = self.app["activity"] if self.app else "missing"
        name = self.token + ".obb"
        denied = {
            "launch": dict(package=package, activity=activity, display=display),
            "app.settings": dict(package=package, display=display),
            "app.clear.request": dict(package=package, display=display),
            "settings.open": dict(page="wifi", display=display),
            "content.offer": dict(package=package, display=display, text="test"),
            "app.stop": dict(package=test), "uninstall": dict(package=test),
            "clipboard.set": dict(text="locked"), "clipboard.get": {},
            "file.import": dict(name=self.token, size=0), "file.export": {}, "diagnostics.log": {},
            "capture.frames": dict(display=display, uniqueID="locked-test", durationMs=1000),
            "obb.list": dict(package=package),
            "obb.import": dict(package=package, name=name, size=0),
            "obb.remove": dict(package=package, name=name), "folder.attach": dict(root=ROOT),
        }
        for op in ("notifications.open", "notifications.dismiss"):
            denied[op] = dict(id=str(uuid.uuid4()), **self.notification_args(op))

        def block(op, args):
            if op in ("app.stop", "uninstall"):
                need(test, "needs a fresh test install")
            if op != "launch":
                need(confirmed, "lock not confirmed by launch")
            return self.reject(op, "locked", **args)

        confirmed = False
        for op, args in denied.items():
            result = self.check("locked." + op, HUMAN if op in ("app.stop", "uninstall") else group,
                                "locked", block, op, args)
            if op == "launch":
                confirmed = bool(result)

        def watch():
            with self.guest.request("displays.watch") as pair:
                return self.snapshot(pair)

        def clipboard():
            with self.guest.request("clipboard.watch") as pair:
                require(receive(pair[1])["event"] == "ready", "Missing ready")
                if self.sim:
                    self.sim.copy("private")
                return self.quiet(pair)

        def available(fn):
            need(confirmed, "lock not confirmed by launch")
            return fn()

        for op, fn in {
            "list": self.list_apps, "image.info": self.image, "displays": self.read_displays,
            "displays.watch": watch, "display.density": lambda: self.density(self.display["density"])
            if self.display else need(False, "no display"),
            "icon": lambda: self.icon(48), "app.info": self.app_info,
            "notifications.status": self.notifications_status,
            "notifications.request": self.notifications_request,
            "notifications.watch": lambda: self.notifications(True), "text.attach": lambda: self.text(True),
            "clipboard.watch": clipboard, "host.state": self.following, "location.set": self.location,
            "clock.set": self.clock,
            "capture.stop": lambda: self.call("capture.stop", display=display, session=self.token),
        }.items():
            self.check("locked." + op, group, "available without personal events", available, fn)

        self.accessibility(group, locked=True, confirmed=confirmed)
        self.check("locked.install", HUMAN, "install started behind keyguard", available,
                   self.locked_install)

    def locked_install(self):
        package = need(self.test_package, "no fixture install")
        print(f"Unlock Android and confirm the test update of {package}.", flush=True)
        self.guest.install(package, self.args.apk)
        return package
