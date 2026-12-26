"""Check that Android waits for confirmation under a PIN lock on a disposable guest."""

import re
import shutil

from device_common import refused
from device_state import StateChecks
from lab_cases import PACKAGE
from lab_pin import Worker, temporary_pin
from protocol import Rejected, require

PROBE = "org.local.emulatte.probe"
INSTALLER = "com.android.packageinstaller"


def install_locked(cases):
    args, guest = cases.args, cases.lab.guest
    require(args.probe and args.probe.name == "EmulatteProbe.apk", "Specify --probe from the lab bundle")
    worker = Worker(guest, args)
    shell = worker.shell

    def installed():
        packages = shell("pm", "list", "packages", "-u", "--user", "0").splitlines()
        require("package:" + PACKAGE in packages, "Could not read the Android package list")
        return "package:" + PROBE in packages

    def active():
        dump = shell("dumpsys", "package", "installs")
        section = re.search(r"Active install sessions:(.*?)Finalized install sessions:", dump, re.S)
        require(section, "Could not read Android install sessions")
        return "appPackageName=" + PROBE in section[1].split()

    def prompt():
        dump = shell("dumpsys", "activity", "activities")
        displays = re.split(r"(?m)^\s*Display #(\d+)\b", dump)
        primary = dict(zip(displays[1::2], displays[2::2])).get("0")
        require(primary, "Could not read display 0 activities")
        return any(INSTALLER + "/" in line for line in primary.splitlines() if "Hist #" in line)

    def locked():
        try:
            guest.call("clipboard.get")
        except Rejected as error:
            return error.code == "locked"
        return False

    require(not installed() and not active() and not prompt(),
            "Use a clean guest without the probe or a pending install")
    size = args.probe.stat().st_size
    require(size > 0, "Empty probe APK")
    with args.probe.open("rb") as source, temporary_pin(args):
        shell("input", "keyevent", "KEYCODE_SLEEP")
        worker.wait(locked, "Android did not lock")
        shell("input", "keyevent", "KEYCODE_WAKEUP")
        refused(lambda: guest.call("clipboard.get"), "locked")
        try:
            parts = [dict(name="base.apk", size=size)]
            with guest.request("install", package=PROBE, parts=parts) as pair:
                with pair[0].makefile("wb") as stream:
                    shutil.copyfileobj(source, stream)
                worker.wait(lambda: active() and prompt(), "No pending display 0 install confirmation")
                StateChecks.quiet(pair)
                require(not installed() and active(), "Install completed under the PIN lock")
                refused(lambda: guest.call("clipboard.get"), "locked")
        finally:
            # Closing the request makes Installer abandon this session. Never confirm it.
            try:
                worker.wait(lambda: not active(), "Android did not abandon the install session")
            finally:
                if prompt():
                    shell("am", "force-stop", "--user", "0", INSTALLER)
                if installed():
                    shell("pm", "uninstall", PROBE)
                    require(not installed(), "Could not remove the unexpected installation")
                    raise ValueError("The probe was installed under the PIN lock")
        worker.wait(lambda: not prompt(), "The install prompt remained after cancellation")
        require(not installed(), "Probe remained installed")
    cases.emit(event="install-locked", display=0, installed=False, abandoned=True)
