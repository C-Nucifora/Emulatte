"""Check that Android waits for confirmation under a PIN lock on a disposable guest."""

from contextlib import ExitStack
import re
import shutil

from activity_history import history_entries
from device_common import refused
from device_state import StateChecks
from lab_cases import PACKAGE
from lab_pin import Worker, temporary_pin
from launch import foreground
from protocol import Rejected, receive, require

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

    def prompt(*, resumed=False):
        dump = shell("dumpsys", "activity", "activities")
        displays = re.split(r"(?m)^\s*Display #(\d+)\b", dump)
        primary = dict(zip(displays[1::2], displays[2::2])).get("0")
        require(primary, "Could not read display 0 activities")
        present = any(INSTALLER + "/" in entry.partition("\n")[0] for entry in history_entries(primary))
        if not present or not resumed:
            return present
        try:
            return foreground(dump, 0, INSTALLER)
        except ValueError:
            # The activity dump can lack a resumed record during unlock.
            return False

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
    parts = [dict(name="base.apk", size=size)]

    def lock():
        shell("input", "keyevent", "KEYCODE_SLEEP")
        worker.wait(locked, "Android did not lock")
        shell("input", "keyevent", "KEYCODE_WAKEUP")
        refused(lambda: guest.call("clipboard.get"), "locked")

    try:
        if args.case == "install-locked":
            with temporary_pin(args):
                lock()
                # No body should be needed for a refusal at the start.
                refused(lambda: guest.call("install", package=PROBE, parts=parts), "locked")
                require(not active() and not prompt() and not installed(),
                        "A locked install created a session, prompt or package")
            cases.emit(event=args.case, installed=False, code="locked")
            return

        with ExitStack() as stack:
            with temporary_pin(args):
                pair = stack.enter_context(guest.request("install", package=PROBE, parts=parts,
                                                         installPrompt=True))
                with args.probe.open("rb") as source, pair[0].makefile("wb") as stream:
                    shutil.copyfileobj(source, stream)
                require(receive(pair[1]).get("event") == "installPrompt", "Missing install prompt")
                worker.wait(lambda: active() and prompt(), "No pending display 0 install confirmation")
                lock()
                # Span a full one-second connection check in the guest.
                for _ in range(5):
                    StateChecks.quiet(pair)
                require(not installed() and active() and prompt(), "Install changed under the PIN lock")
                refused(lambda: guest.call("clipboard.get"), "locked")
            # PIN cleanup wakes and unlocks Android. Decline the original question.
            worker.wait(lambda: not locked() and active() and prompt(resumed=True),
                        "Installer did not resume on display 0 after unlocking")
            shell("input", "keyevent", "KEYCODE_BACK")
            refused(lambda: receive(pair[1]), "aborted")
        worker.wait(lambda: not active() and not prompt(), "The declined install remained open")
        require(not installed(), "Probe installed after refusal")
        cases.emit(event=args.case, display=0, installed=False, code="aborted")
    finally:
        try:
            worker.wait(lambda: not active(), "Android did not abandon the install session")
        finally:
            if prompt():
                shell("am", "force-stop", "--user", "0", INSTALLER)
            if installed():
                shell("pm", "uninstall", PROBE)
                require(not installed(), "Could not remove the unexpected installation")
                raise ValueError("The probe was installed under the PIN lock")
