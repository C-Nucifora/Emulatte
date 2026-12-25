"""A simulated guest service and adb for the Gate 2 driver tests.

The guest listens on the engine's socket name and speaks the virtual window protocol.
Faults make one behaviour wrong so a test can check that the driver reports it.
"""

import json
from pathlib import Path
import shlex
import socket
import struct
import sys
import threading

SETTINGS = "com.android.settings"
PACKAGES = ("net.gsantner.markor", "org.cromite.cromite", SETTINGS)
SERVICE = "org.local.emulatte.guest"
ROLE = "android.app.role.COMPANION_DEVICE_NEARBY_DEVICE_STREAMING"
GRANTS = ("REQUEST_COMPANION_SELF_MANAGED", "REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING",
          "CREATE_VIRTUAL_DEVICE", "ADD_TRUSTED_DISPLAY", "CAPTURE_SECURE_VIDEO_OUTPUT")
NODE = "u:object_r:gpu_device:s0 /dev/dri/renderD128"
DENIAL = ("12-24 10:00:01.000 W binder:1_2: type=1400 audit(0.0:9): avc: denied { ioctl } "
          "scontext=u:r:player_guest_app:s0 tcontext=u:object_r:gpu_device:s0 tclass=chr_file")

FAKE_ADB = """#!{python} -B
import json, os, socket, sys
link = socket.socket(socket.AF_UNIX)
link.connect(os.environ["FAKE_ADB"])
link.sendall(json.dumps(sys.argv[1:]).encode() + b"\\n")
answer = json.loads(b"".join(iter(lambda: link.recv(65536), b"")))
sys.stdout.write(answer["out"])
sys.exit(answer["status"])
"""


def receive(stream):
    size, = struct.unpack(">I", stream.read(4))
    return json.loads(stream.read(size))


class Window:
    def __init__(self, command, generation):
        self.id, self.package, self.mode = command["window"], command["package"], command["mode"]
        self.width, self.height = command["width"], command["height"]
        self.generation, self.display = generation, 100 + generation
        # Version 0 is the empty display. Each later version is a new picture.
        self.version, self.backs, self.closed = 0, 0, False
        self.dragging = False


class Session:
    def __init__(self, name, connection, stream):
        self.id, self.connection, self.stream = name, connection, stream
        self.windows, self.tickets, self.alive = {}, {}, True
        self.writing = threading.Lock()

    def write(self, **fields):
        payload = json.dumps(dict(v=1, ok="error" not in fields, **fields)).encode()
        with self.writing:
            try:
                self.stream.write(struct.pack(">I", len(payload)) + payload)
                self.stream.flush()
            except (OSError, ValueError):
                pass


class Guest:
    def __init__(self, folder, **faults):
        self.folder, self.faults = Path(folder), faults
        self.changed = threading.Condition()
        self.session, self.sessions, self.generation, self.asleep = None, 0, 0, False
        self.commands, self.drags = [], []
        # What the setup script changes: the installed APK digest and the association.
        self.installed, self.update, self.associated = "stock", "update", True
        self.adb = self.folder / "adb"
        self.adb.write_text(FAKE_ADB.format(python=sys.executable))
        self.adb.chmod(0o755)
        self.listeners = []
        for name, handler in (("vsock.sock", self.engine), ("adb.sock", self.shell)):
            listener = socket.socket(socket.AF_UNIX)
            listener.bind(str(self.folder / name))
            listener.listen()
            self.listeners.append(listener)
            threading.Thread(target=self.accept, args=(listener, handler), daemon=True).start()

    def close(self):
        for listener in self.listeners:
            listener.close()

    def accept(self, listener, handler):
        while True:
            try:
                connection, _ = listener.accept()
            except OSError:
                return
            threading.Thread(target=self.guard, args=(handler, connection), daemon=True).start()

    @staticmethod
    def guard(handler, connection):
        with connection, connection.makefile("rwb") as stream:
            try:
                handler(connection, stream)
            except (OSError, ValueError, struct.error):
                pass

    # The engine socket

    def engine(self, connection, stream):
        if stream.readline() != b"CONNECT 5701\n":
            return
        stream.write(b"OK 101\n")
        stream.flush()
        request = receive(stream)
        peer = Session(None, connection, stream)
        if request["op"] == "list":
            peer.write(apps=[dict(package=p, activity=p + ".Main") for p in PACKAGES
                             if p != SETTINGS or not self.faults.get("no_settings")])
        elif self.faults.get("old"):
            peer.write(error="unknown operation")
        elif self.asleep and not self.faults.get("no_lock"):
            peer.write(error="locked")
        elif request["op"] == "vdm.frames":
            self.frames(peer, request)
        elif request["op"] == "vdm.session":
            self.control(peer)

    def control(self, peer):
        with self.changed:
            if self.session and self.session.alive:
                return peer.write(error="VDM session already active")
            self.sessions += 1
            peer.id = f"session-{self.sessions}"
            self.session = session = peer
        try:
            if self.faults.get("denied"):
                return session.write(error="SecurityException",
                                     detail="Requires CREATE_VIRTUAL_DEVICE permission")
            session.write(event="ready", session=session.id, association=12,
                          device=self.sessions)
            while True:
                try:
                    command = receive(session.stream)
                except (OSError, ValueError, struct.error):
                    return
                with self.changed:
                    self.apply(session, command)
                    self.changed.notify_all()
        finally:
            with self.changed:
                session.alive = False
                self.changed.notify_all()

    def apply(self, session, command):
        op, request = command["op"], command["request"]
        if op == "vdm.open":
            self.generation += 1
            window = session.windows[command["window"]] = Window(command, self.generation)
        elif op == "vdm.dismiss":
            return session.write(request=request)
        else:
            window = session.windows.get(command["window"])
            if not window or window.generation != command["generation"]:
                return session.write(request=request, error="IllegalArgumentException")
        events = []
        if op in ("vdm.launch", "vdm.replay"):
            if op == "vdm.replay" and session.tickets.pop(command["ticket"], None) != window.package:
                return session.write(request=request, error="IllegalArgumentException")
            events.append(dict(event="top", package=window.package,
                               activity=window.package + ".Main"))
            window.version += 1
        elif op == "vdm.touch":
            if command["action"] == "move":
                window.dragging = True
            elif command["action"] == "up":
                if window.dragging:
                    self.drags.append((window.id, window.package))
                    if window.package == SETTINGS and not self.faults.get("no_scroll"):
                        window.version += 1
                else:
                    window.version += 1
                window.dragging = False
        elif op == "vdm.key" and command["action"] == "up":
            window.backs += command["keyCode"] == 4
            # The first Back only clears the address bar. The second one leaves the app.
            if window.backs >= 2 and not self.faults.get("stuck"):
                events.append(dict(event="empty"))
            elif command["keyCode"] != 4:
                window.version += 1
        elif op == "vdm.ime":
            window.version += 1
        elif op == "vdm.resize":
            self.generation += 1
            window.generation, window.version = self.generation, window.version + 1
            window.width, window.height = command["width"], command["height"]
        elif op == "vdm.close":
            window.closed = True
            del session.windows[window.id]
        header = dict(window=window.id, generation=window.generation, display=window.display)
        session.write(request=request, **header)
        for event in events:
            session.write(**event, **header)

    def frames(self, peer, request):
        with self.changed:
            session = self.session
            if not session or not session.alive or session.id != request["session"]:
                return peer.write(error="no matching session")
            window = session.windows.get(request["window"])
            if not window or window.generation != request["generation"]:
                return peer.write(error="stale or busy frame stream")
            generation = window.generation
        identity = dict(window=window.id, generation=generation)
        peer.write(event="ready", **identity)
        sent, sequence = -1, 0
        while True:
            with self.changed:
                self.changed.wait_for(lambda: window.version != sent or window.closed
                                      or window.generation != generation or not session.alive)
                if window.closed or window.generation != generation or not session.alive:
                    return
                sent, size = window.version, (window.width, window.height)
            sequence += 1
            header = dict(event="FRAME", sequence=sequence, width=size[0], height=size[1],
                          format="RGBA8888", **identity)
            if window.mode == "gpu":
                if self.faults.get("gpu_fail"):
                    return peer.write(error="frame acquisition failed", code=-4, **identity)
                peer.write(resource=7000 + sequence, bytes=0, **header)
            else:
                pixels = self.picture(sent, *size)
                peer.write(resource=0, bytes=len(pixels), **header)
                peer.stream.write(pixels)
                peer.stream.flush()
            release = receive(peer.stream)
            if release != dict(v=1, op="vdm.release", sequence=sequence, **identity):
                raise ValueError("unexpected release")

    def picture(self, version, width, height):
        if version == 0 or self.faults.get("blank"):
            return bytes(width * height * 4)
        row = b"".join(bytes(((x + version * 40) & 255, (version * 90) & 255, (x * 2) & 255, 255))
                       for x in range(width))
        return row * height

    def setup(self, command):
        """Answer the commands of gate2.sh. Returns None for anything else."""
        if command == ["getprop", "ro.build.type"]:
            return 0, self.faults.get("build", "userdebug") + "\r\n"
        if command == ["getenforce"]:
            return 0, "Enforcing\n"
        if command == ["am", "get-current-user"]:
            return 0, "0\n"
        if command == ["pm", "path", SERVICE]:
            return 0, "package:/data/app/guest/base.apk\n"
        if command[0] == "sha256sum":
            return 0, f"{self.installed}  {command[1]}\n"
        if command[:2] == ["pm", "install"]:
            if self.faults.get("install_failed"):
                return 1, "Failure\n"
            self.installed = self.update
            return 0, "Success\n"
        if command[:3] == ["cmd", "role", "get-role-holders"]:
            return 0, f"com.example.other;{SERVICE}\n"
        if command[:4] == ["cmd", "companiondevice", "list", "0"]:
            return 0, "Max ID: 1\n" + (f"Association{{mId=1, mUserId=0, mPackageName='{SERVICE}', "
                                       f"mDeviceMacAddress=null, mDeviceProfile='{ROLE}', "
                                       "mSelfManaged=true, mRevoked=false}\n") * self.associated
        if command[:3] == ["cmd", "companiondevice", "associate"]:
            options = command[5] == "--profile"
            if self.faults.get("positional") and options:
                return 255, ("Exception occurred while executing 'associate':\n"
                             "java.lang.IllegalArgumentException: Invalid MacAddress: --profile\n")
            # The wrong grammar on an option build stores an association without a profile.
            self.associated = options or bool(self.faults.get("positional"))
            return 0, ""
        if command[:2] == ["dumpsys", "package"]:
            return 0, "".join(f"      android.permission.{g}: granted=true\n" for g in GRANTS)
        return (0, "") if command[0] == "cmd" else None

    # The adb socket

    def shell(self, connection, stream):
        arguments = json.loads(stream.readline())
        with self.changed:
            self.commands.append(arguments)
            status, out = self.answer(arguments)
            self.changed.notify_all()
        stream.write(json.dumps(dict(status=status, out=out)).encode())
        stream.flush()

    def answer(self, arguments):
        windows = self.session.windows.values() if self.session and self.session.alive else ()
        if arguments == ["reboot"]:
            if self.faults.get("reboot_failed"):
                return 1, "reboot failed"
            self.faults["old"] = self.installed != self.update
            return 0, ""
        if arguments[0] == "logcat":
            lines = ["12-24 10:00:00.500 I EmulatteVDM: session ready"]
            return 0, "\n".join(lines + [DENIAL] * bool(self.faults.get("denial"))) + "\n"
        # adb joins its arguments with spaces and the guest shell splits them again.
        command = shlex.split(" ".join(a for a in arguments[1:] if a != "-T"))
        if command[0] in ("getprop", "getenforce", "am", "pm", "sha256sum", "cmd") \
                or command[:2] == ["dumpsys", "package"]:
            setup = self.setup(command)
            if setup:
                return setup
        if command == ["dumpsys", "display"]:
            return 0, "".join(f'  DisplayDeviceInfo{{"Emulatte {w.id}": uniqueId="virtual:'
                              f'org.local.emulatte.guest,10123,Emulatte {w.id},0"}}\n'
                              for w in windows) + "  mDefaultDisplayId=0\n"
        if command == ["dumpsys", "input"]:
            return 0, "".join(f"  {w.display}: Emulatte {w.id} {kind} {w.display}\n"
                              for w in windows for kind in ("touch", "keys"))
        if command == ["dumpsys", "power"]:
            return 0, f"  mWakefulness={'Asleep' if self.asleep else 'Awake'}\n"
        if command[:3] == ["am", "start", "--display"]:
            package = command[command.index("-p") + 1]
            for window in windows:
                if window.display == int(command[3]) and window.package != package:
                    ticket = f"ticket-{len(self.commands)}"
                    self.session.tickets[ticket] = package
                    self.session.write(event="blocked", window=window.id,
                                       generation=window.generation, display=window.display,
                                       package=package, activity="Dispatcher", ticket=ticket)
            return 0, "Starting: Intent { act=android.intent.action.VIEW }\n"
        if command == ["input", "keyevent", "223"]:
            self.asleep = True
            if self.session and self.session.alive and not self.faults.get("no_lock"):
                self.session.connection.shutdown(socket.SHUT_RDWR)
        elif command == ["input", "keyevent", "224"]:
            self.asleep = False
        elif command[:2] == ["ls", "-Z"]:
            return 0, NODE + "\n"
        elif command[0] == "date":
            return 0, "12-24 10:00:00.000\n"
        return 0, ""
