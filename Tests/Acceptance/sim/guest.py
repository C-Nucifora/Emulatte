"""Guest state and event sources for the socket simulator."""

import base64
import shutil
import socket
import struct
import time
import uuid
import zlib

SERVICE = "org.local.emulatte.guest"
PERSONAL = {"diagnostics.log", "clipboard.get", "clipboard.set", "file.import", "file.export",
            "folder.attach"}
MANAGE = {"uninstall", "app.info", "app.stop", "app.settings", "app.clear.request"}
DEFAULTS = dict(appearance="light", languages=["en-US"], hour24=False, fontScale=1.0,
                reduceMotion=False, increaseContrast=False)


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
        self.accessibility_instance = str(uuid.uuid4())
        self.accessibility_revision = str(uuid.uuid4())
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
        self.shift = False
        self.text_operations = []
        self.stopped = set()
        self.shutdown = None

    def deny(self, op, req):
        if self.locked:
            if (op == "install" or op in PERSONAL or op.startswith("obb.")
                    or op in {"content.offer", "settings.open"} | (MANAGE - {"app.info"})):
                return error("Unlock Android", "locked")
        if op in MANAGE or op.startswith("obb."):
            package = req["package"]
            if package not in self.installed and package not in (SERVICE, self.app["package"]):
                return error("No such package", "not_installed")
            if op.startswith("obb."):
                if "obb_refused" in self.faults:
                    return error("Install source denied", "refused")
                if "obb_unavailable" in self.faults:
                    return error("Restart Android", "unavailable")
                if "obb_legacy" in self.faults:
                    return error("Allow Emulatte Guest Service to install unknown apps "
                                 "in Android Settings, then restart Android for expansion file access.")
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

    def watch(self, req, peer):
        op = req["op"]
        peers = self.watchers.setdefault(op, set())
        if op == "a11y.connect":
            if "unavailable" in self.faults:
                return error("Bridge unavailable", "unavailable")
            if peers:
                return error("Already open", "busy")
            # Swift writes UUIDs in uppercase. Android compares the revision ignoring case.
            revision = req.get("revision")
            if not isinstance(revision, str) or revision.lower() != self.accessibility_revision.lower():
                return error("Sharing turned off", "revoked")
            peer.grant = req["grant"]
        if op == "a11y.watch":
            if not any(p.grant == req.get("grant") for p in self.watchers.get("a11y.connect", ())):
                return error("Bridge off", "disabled")
            peer.display = req["display"]
            if not any(d["id"] == peer.display for d in self.displays()):
                return error("Missing display")
        if op == "text.attach":
            peer.port = req["port"]
            if not 0 <= peer.port <= 15:
                return error("Invalid port")
        if op == "notifications.watch":
            if not self.notifications:
                return error("Grant access", "revoked")
            peer.posts = {}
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
            if op == "a11y.watch":
                self.tree(peer)
            elif op == "text.attach":
                screen = self.screens.get(peer.port)
                if screen and screen.editor and not self.locked:
                    peer.reply(dict(event="editor", display=screen.display, package=screen.package,
                                    inputType=1, imeOptions=0, password=False, restart=False))
                else:
                    peer.reply(dict(event="idle"))

    def refresh_trees(self):
        with self.lock:
            watches = self.watchers.get("a11y.watch", set())
            for peer in list(watches):
                try:
                    self.tree(peer)
                except OSError:
                    watches.discard(peer)

    @property
    def locked(self):
        return self._locked

    @locked.setter
    def locked(self, value):
        with self.lock:
            if getattr(self, "_locked", None) == value:
                return
            self._locked = value
            self.refresh_trees()
            if not value:
                return
            # Notification IDs belong to one watch and expire on lock.
            peers = self.watchers.get("notifications.watch", set())
            for peer in list(peers):
                posts, peer.posts = peer.posts, {}
                try:
                    for token in posts:
                        peer.reply(dict(event="removed", id=token))
                except OSError:
                    peers.discard(peer)

    def revoke_notifications(self):
        with self.lock:
            self.notifications = False
            self.emit("notifications.watch", event="disconnected", code="revoked")
            peers = self.watchers.get("notifications.watch", set())
            while peers:
                peer = peers.pop()
                try:
                    peer.connection.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass  # The client already closed the watch.

    def post_notification(self, ongoing=False):
        with self.lock:
            if self.locked or not self.notifications:
                return
            for peer in list(self.watchers.get("notifications.watch", ())):
                token = str(uuid.uuid4())
                peer.posts[token] = ongoing
                try:
                    peer.reply(dict(event="posted", id=token, package=self.app["package"],
                                    label=self.app["label"], title="Test", text="Public"))
                except OSError:
                    self.watchers["notifications.watch"].discard(peer)

    def notification_action(self, op, req):
        token = req.get("id")
        try:
            if not isinstance(token, str) or str(uuid.UUID(token)) != token:
                raise ValueError
        except ValueError:
            return error("Invalid notification id", "refused")
        if self.locked:
            return error("Unlock Android", "locked")
        for peer in self.watchers.get("notifications.watch", ()):
            if not self.notifications or token not in peer.posts:
                continue
            if op == "notifications.open":
                if (req["package"] != self.app["package"] or not req["activity"]
                        or req["display"] not in [d["id"] for d in self.displays()]):
                    return error("Invalid destination", "refused")
            elif peer.posts[token]:
                return error("Ongoing notification", "refused")
            if not peer.posts[token]:
                del peer.posts[token]
                peer.reply(dict(event="removed", id=token))
            return {}
        return error("Expired notification", "stale")

    def tree(self, peer):
        if self.locked:
            peer.reply(dict(event="locked"))
            return
        screen = next((s for s in self.screens.values() if s.display == peer.display), None)
        editor = screen and screen.editor
        bounds = [0, 0, screen.width, screen.height] if screen else [0, 0, 720, 1280]
        root = dict(id=1, role="window", bounds=bounds, children=[2])
        child = dict(id=2, role="textField" if editor else "button", bounds=bounds,
                     children=[], actions=["a11yFocus", "focus"])
        if editor:
            # This plain field keeps its ID. Only a link change can supply previousField.
            child.update(focused=True, value=screen.text)
        peer.sequence += 1
        peer.reply(dict(event="snapshot", seq=peer.sequence, roots=[1], focus=2 if editor else None,
                        truncated=False, nodes=[root, child]))

    def key(self, code, down):
        if code == 42:
            self.shift = down
            return
        if not down or self.locked or "ignore_keys" in self.faults:
            return
        from emulatte_acceptance import KEYS, SHIFT
        letter = next((char for char, key in KEYS.items() if key == code), "")
        if self.shift:
            letter = next((char for char, base in SHIFT.items() if base == letter), letter.upper())
        for screen in self.screens.values():
            if screen.editor:
                screen.text += letter
                for peer in list(self.watchers.get("a11y.watch", ())):
                    if peer.display == screen.display:
                        try:
                            self.tree(peer)
                        except OSError:
                            self.watchers["a11y.watch"].discard(peer)

    def type_operation(self, peer, req):
        if req["seq"] <= peer.sequence or req["op"] not in (
                "commit", "compose", "finish", "delete", "action", "key"):
            return False
        peer.sequence = req["seq"]
        screen = self.screens.get(peer.port)
        if screen and screen.editor and not self.locked and req["op"] == "commit":
            screen.text += req["text"]
        self.text_operations.append((peer.port, req["op"], peer.sequence))
        peer.reply(dict(event="applied", seq=peer.sequence))
        return True

    def host_state(self, fields):
        if (fields.get("appearance", "light") not in ("light", "dark")
                or not 0.85 <= fields.get("fontScale", 1) <= 2
                or not fields.get("languages", [True])
                or any(type(fields.get(key, True)) is not bool
                       for key in ("hour24", "reduceMotion", "increaseContrast"))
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
        return dict(following=sorted(DEFAULTS.keys() - self.held), held=sorted(self.held))

    def installed_activity(self, package):
        return self.vdm.launcher(package) if self.vdm else package + ".Main"

    def launcher_entries(self):
        apps = [dict(package=p, activity=self.installed_activity(p), label=p) for p in self.installed]
        return [dict(a, versionName="1", versionCode=1, category=-1, system=a is self.app)
                for a in [self.app, *apps]]

    def operation(self, op, req):
        package = req.get("package")
        if op == "a11y.status":
            if "status_unavailable" in self.faults:
                return error("Could not read accessibility settings", "unavailable")
            return dict(instance=self.accessibility_instance, revision=self.accessibility_revision,
                        revoked="revoked" in self.faults,
                        enabled=bool(self.watchers.get("a11y.connect")))
        if op == "a11y.action":
            if not any(p.grant == req.get("grant") for p in self.watchers.get("a11y.connect", ())):
                return error("Bridge off", "disabled")
            if self.locked:
                return error("Unlock Android", "locked")
            if req["node"] not in (1, 2) or not any(
                    peer.display == req["display"] for peer in self.watchers.get("a11y.watch", ())):
                return error("Element gone", "stale")
            if req["node"] == 1 or req["action"] not in ("focus", "a11yFocus"):
                return error("Action refused", "refused")
            return {}
        if op == "image.info":
            return dict(image=dict(revision="test", features=["vdm"] if self.vdm else [],
                                   payloadSHA256="", stockBuild="", fingerprint="lab",
                                   release="17", sdk="37", type="userdebug", securityPatch=""))
        if op == "icon":
            if not self.icons:
                return error("No icon available")
            return icon(req.get("size", 192))
        if op == "app.info":
            activities = [dict(activity=a["activity"], label=a["label"])
                          for a in self.launcher_entries() if a["package"] == package]
            return dict(label=package, versionName="1", versionCode=1, installed=1, updated=1,
                        targetSdk=37, minSdk=26, system=package not in self.installed, enabled=True,
                        activities=activities, permissions=[], languageSettings=package == self.app["package"])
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
            if op == "app.settings" and "page" in req and req["page"] != "language":
                raise ValueError("unknown app settings page")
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
                return dict(files=[dict(name=n, size=len(data)) for n, data in files.items()],
                            free=shutil.disk_usage(self.runtime).free)
            name = req["name"]
            if not name.endswith(".obb") or "/" in name:
                raise ValueError("name must be a single .obb file name of at most 255 UTF-8 bytes")
            if op == "obb.import":
                files[name] = req["data"]
            elif op == "obb.remove":
                if name not in files:
                    raise ValueError("No such expansion file.")
                del files[name]
        elif op in ("notifications.status", "notifications.request"):
            return dict(allowed=self.notifications)
        elif op in ("notifications.open", "notifications.dismiss"):
            return self.notification_action(op, req)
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
