"""One foreground adb server and one private Unix connection to this VM's adbd."""

from contextlib import contextmanager, ExitStack
import os
import re
import select
import socket
import subprocess
import threading

from protocol import connect, require

APP = "org.local.emulatte.lab"
HOME = ("-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME")
ISOLATE = dict(ADB_USB="0", ADB_EMU="0", ADB_MDNS="0", ADB_MDNS_AUTO_CONNECT="0",
               ADB_LOCAL_TRANSPORT_MAX_PORT="0")


def address(path):
    return "localfilesystem:" + str(path)


def server_command(folder):
    return ["adb", "-L", address(folder / "server"), "--one-device", folder.name, "server", "nodaemon"]


def client_command(folder, *args):
    return ["adb", "-L", address(folder / "server"), *args]


def relay(listener, guest):
    # No TCP listener, adb discovery or unqualified device selection.
    try:
        client, _ = listener.accept()
        with client:
            client.settimeout(10)
            while True:
                ready, _, _ = select.select([client, guest], [], [])
                for src in ready:
                    data = src.recv(65536)
                    if not data:
                        return
                    (guest if src is client else client).sendall(data)
    except OSError:
        # The client reports a broken transport. Shutdown also breaks the relay.
        return


@contextmanager
def bridge(folder, runtime, timeout):
    with ExitStack() as stack:
        for port in (5555, 6520):
            guest = connect(stack, runtime / "vsock.sock", timeout)
            guest.sendall(f"CONNECT {port}\n".encode())
            try:
                with guest.makefile("rb", buffering=0) as reader:
                    if re.fullmatch(rb"OK [0-9]+\n", reader.readline(14)):
                        break
            except (ConnectionError, TimeoutError):
                pass
            guest.close()
        else:
            raise ConnectionError("Neither development adb port answered on this VM")
        listener = stack.enter_context(socket.socket(socket.AF_UNIX))
        listener.bind(str(folder / "device"))
        listener.listen()
        listener.settimeout(timeout)
        thread = threading.Thread(target=relay, args=(listener, guest))
        thread.start()
        try:
            yield port
        finally:
            try:
                guest.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            listener.close()
            thread.join()


@contextmanager
def private_adb(lab, folder, runtime, image):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ADB_", "ANDROID_"))}
    env.update(ISOLATE, HOME=str(folder), TMPDIR=str(folder), ANDROID_USER_HOME=str(folder / ".android"))
    version = lab.run(["adb", "version"], env)
    major = re.search(r"(?m)^Version (\d+)\.", version)
    require(major and int(major[1]) >= 37,
            "Use Android platform-tools 37 or newer for isolated adb discovery")
    serial = address(folder / "device")
    with bridge(folder, runtime, lab.timeout()) as port, (folder / "adb.log").open("wb") as log:
        server = subprocess.Popen(server_command(folder), env=env, stdin=subprocess.DEVNULL,
                                  stdout=log, stderr=log, start_new_session=True)

        def adb(*args):
            require(server.poll() is None and (folder / "server").is_socket(),
                    "Private adb server exited")
            return lab.run(client_command(folder, *args), env)

        def device(*args):
            return adb("-s", serial, *args)

        try:
            lab.until(lambda: (folder / "server").is_socket(), server, "private adb socket")
            reply = adb("connect", serial)
            require(reply == "connected to " + serial, f"Private adb connection failed: {reply}")
            require(device("get-state") == "device", "Development adb is offline")
            require(device("shell", "getprop", "ro.debuggable") == "1"
                    and device("shell", "getprop", "ro.build.fingerprint") == image["fingerprint"]
                    and device("shell", "am", "get-current-user") == "0",
                    "Expected user 0 on this debuggable image")
            lab.until(lambda: device("shell", "getprop", "sys.boot_completed") == "1",
                      server, "Android boot")
            yield device, port
        finally:
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()
                    raise RuntimeError("Private adb server failed to stop normally")


def foreground(device, package):
    activities = device("shell", "dumpsys", "activity", "activities")
    resumed = re.findall(r"(?im)^\s*(?:topResumedActivity|mResumedActivity|ResumedActivity)"
                         r"[:=].*?\bu0 ([-.\w]+)/", activities)
    return package in resumed and "mWakefulness=Awake" in device("shell", "dumpsys", "power")


def home(device):
    component = device("shell", "cmd", "package", "resolve-activity", "--brief", "--user", "0", *HOME)
    package, sep, _ = component.splitlines()[-1].partition("/") if component else ("", "", "")
    require(sep and package != "android", "No default home activity on the development image")
    device("shell", "am", "start", "-W", "--user", "0", *HOME)
    return package
