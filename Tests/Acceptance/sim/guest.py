"""Guest state and event sources for the socket simulator."""

import base64
import struct
import time
import zlib

SERVICE = "org.local.emulatte.guest"
PERSONAL = {"clipboard.get", "clipboard.set", "file.import", "file.export", "folder.attach",
            "obb.list", "obb.import", "obb.remove"}
MANAGE = {"uninstall", "app.info", "app.stop", "app.settings", "app.clear.request"}
DEFAULTS = dict(appearance="light", languages=["en-US"], hour24=False, fontScale=1.0)


def error(message, code=None):
    reply = dict(ok=False, error=message)
    if code:
        reply["code"] = code
    return reply


def icon(size):
    if not 48 <= size <= 1024:
        raise ValueError("Invalid size")

    def chunk(name, data):
        return (struct.pack(">I", len(data)) + name + data
                + struct.pack(">I", zlib.crc32(name + data)))

    header = struct.pack(">2I5B", size, size, 8, 0, 0, 0, 0)
    pixels = zlib.compress(bytes((size + 1) * size))
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", pixels) + chunk(b"IEND", b"")
    return dict(png=base64.b64encode(png).decode(), adaptive=False)


class Android:
    def __init__(self):
        self.watchers = {}
        self.notifications = True
        self.downloads = {}
        self.obb = {}
        self.clipboard = None
        self.sensitive = False
        self.settings = DEFAULTS.copy()
        self.last = {}
        self.held = set()
        self.location = False
        self.offset = 0
        self.cancel = False
        self.stopped = set()
        self.shutdown = None

    def deny(self, op, req):
        if self.locked:
            if op in PERSONAL:
                return error("Unlock Android")
            if op in {"content.offer", "settings.open"} | (MANAGE - {"app.info"}):
                return error("Unlock Android", "locked")
        if op in MANAGE or op.startswith("obb."):
            package = req["package"]
            if package not in self.installed and package not in (SERVICE, self.app["package"]):
                return error("No such package", "not_installed" if op in MANAGE else None)
            if (package == SERVICE and op in ("app.stop", "app.clear.request", "uninstall")
                    or op == "uninstall" and package not in self.installed):
                return error("Protected package", "refused")

    def displays(self):
        items = [s.describe() for s in self.screens.values()]
        if self.primary:
            items.append(dict(id=0, port=0, width=720, height=1280, rotation=0,
                              density=320, uniqueID="test:0"))
        return items

    def emit(self, op, **fields):
        for peer in list(self.watchers.get(op, ())):
            try:
                peer.reply(fields)
            except OSError:
                self.watchers[op].discard(peer)

    def display_event(self):
        self.emit("displays.watch", event="displays", displays=self.displays())

    def copy(self, text, sensitive=False):
        with self.lock:
            self.clipboard, self.sensitive = text, sensitive
            if (self.locked or not text or len(text.encode()) > 1 << 20
                    or sensitive and "echo" not in self.faults):
                return
            for peer in list(self.watchers.get("clipboard.watch", ())):
                peer.sequence += 1
                self.emit("clipboard.watch", event="changed", seq=peer.sequence, text=text)

    def watch(self, op, peer):
        peers = self.watchers.setdefault(op, set())
        if op == "notifications.watch" and not self.notifications:
            return error("Grant access")
        if peers and op in ("clipboard.watch", "folder.attach"):
            return error("Already connected", "busy" if op == "clipboard.watch" else None)
        peers.add(peer)
        peer.sequence = 0
        if op == "displays.watch":
            peer.reply(dict(event="displays", displays=self.displays()))
        elif op == "folder.attach":
            peer.reply({})
        else:
            peer.reply(dict(event="ready"))
            if op == "text.attach":
                peer.reply(dict(event="idle"))

    def host_state(self, fields):
        if (fields.get("appearance", "light") not in ("light", "dark")
                or not 0.85 <= fields.get("fontScale", 1) <= 2
                or not fields.get("languages", [True])
                or type(fields.get("hour24", True)) is not bool
                or not set(fields.get("resume", [])) <= DEFAULTS.keys()):
            raise ValueError("Bad setting")
        for key, current in self.settings.items():
            if key in fields.get("resume", []):
                self.held.discard(key)
                self.last[key] = current
            elif (key in self.last and self.last[key] != current
                  or key not in self.last and key in fields and current not in (DEFAULTS[key], fields[key])):
                self.held.add(key)
            if key in fields and key not in self.held:
                self.settings[key] = self.last[key] = fields[key]
        return dict(following=sorted(DEFAULTS.keys() - self.held))

    def apps(self):
        apps = [dict(package=p, activity=p + ".Main", label=p) for p in self.installed]
        return [dict(a, versionName="1", versionCode=1, category=-1) for a in [self.app, *apps]]

    def operation(self, op, req):
        package = req.get("package")
        if op == "image.info":
            return dict(image=dict(revision="test", payloadSHA256="", stockBuild="", fingerprint="",
                                   release="17", sdk="37", type="userdebug", securityPatch=""))
        if op == "icon":
            return icon(req.get("size", 192))
        if op == "app.info":
            activities = [dict(activity=a["activity"], label=a["label"])
                          for a in self.apps() if a["package"] == package]
            return dict(label=package, versionName="1", versionCode=1, installed=1, updated=1,
                        targetSdk=37, minSdk=26, system=package not in self.installed, enabled=True,
                        activities=activities, permissions=[])
        if op == "uninstall":
            if self.cancel:
                return error("Cancelled", "cancelled")
            del self.installed[package]
            self.stopped.discard(package)
        elif op == "app.stop":
            self.stopped.add(package)
        elif op in ("settings.open", "app.settings", "app.clear.request", "content.offer"):
            if req["display"] not in [d["id"] for d in self.displays()]:
                raise ValueError("No display")
            if op == "settings.open" and req["page"] not in (
                    "wifi", "apps", "notifications", "display", "languages",
                    "datetime", "storage", "accessibility", "about"):
                raise ValueError("No page")
            if op == "content.offer":
                if bool(req.get("files")) == bool(req.get("text")):
                    raise ValueError("Choose files or text")
                if any(name not in self.downloads for name in req.get("files", [])):
                    raise ValueError("Missing download")
                if package == SERVICE:
                    return error("No handler", "unsupported")
        elif op == "display.density":
            screen = self.screens.get(req["port"])
            if not screen or screen.display != req["display"] or not 72 <= req["density"] <= 640:
                raise ValueError("Invalid density or display")
            if "density" not in self.faults:
                screen.density = req["density"]
                self.display_event()
        elif op.startswith("obb."):
            files = self.obb.setdefault(package, {})
            if op == "obb.list":
                return dict(files=[dict(name=n, size=len(data)) for n, data in files.items()])
            name = req["name"]
            if not name.endswith(".obb") or "/" in name:
                raise ValueError("Bad OBB name")
            if op == "obb.import":
                files[name] = req["data"]
            elif op == "obb.remove":
                del files[name]
        elif op in ("notifications.status", "notifications.request"):
            return dict(allowed=self.notifications)
        elif op == "clipboard.set":
            self.copy(req["text"], sensitive=True)
        elif op == "clipboard.get":
            if self.sensitive or not self.clipboard:
                raise ValueError("Sensitive items cannot be exported.")
            return dict(text=self.clipboard)
        elif op == "clock.set":
            if not 1767225600000 <= req["millis"] < 4102444800000 or req.get("timezone") == "Invalid":
                raise ValueError("Bad clock")
            self.offset = req["millis"] / 1000 - time.time()
        elif op == "host.state":
            return self.host_state(req)
        elif op == "location.set":
            if type(req["enabled"]) is not bool:
                raise ValueError("Expected boolean")
            self.location = req["enabled"]
        elif op == "shutdown":
            self.shutdown = "guest"
        else:
            raise ValueError("Unknown operation")
        return {}
