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

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from sim.vdm import PACKAGES, SETTINGS, Session, VirtualWindows, receive

SERVICE = "org.local.emulatte.guest"
ROLE = "android.app.role.COMPANION_DEVICE_NEARBY_DEVICE_STREAMING"
GRANTS = ("REQUEST_COMPANION_SELF_MANAGED", "REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING",
          "CREATE_VIRTUAL_DEVICE", "ADD_TRUSTED_DISPLAY", "SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE")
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


class Guest(VirtualWindows):
    def __init__(self, folder, **faults):
        super().__init__(**faults)
        self.folder, self.asleep, self.commands = Path(folder), False, []
        # What the setup script changes: the installed APK digest and the association.
        self.installed, self.update = "stock", "update"
        self.associated = not faults.get("first_use")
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
            peer.write(error="locked", code="locked")
        else:
            self.serve(peer, request)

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
