"""Check that Android waits for confirmation under a PIN lock on a disposable guest."""

from contextlib import ExitStack, contextmanager
import re
import select
import shutil
import socket
import subprocess

from activity_history import history_entries
from device_common import refused
from device_state import StateChecks
from lab_cases import PACKAGE
from lab_pin import Worker, temporary_pin
from launch import foreground
from protocol import Rejected, receive, require

PROBE = "org.local.emulatte.probe"
INSTALLER = "com.android.packageinstaller"


def installer_state(dump):
    """Report only installer and lock state, never the activity dump itself."""
    sections = re.split(r"(?m)^\s*Display #(\d+)\b", dump)
    displays = dict(zip(sections[1::2], sections[2::2]))
    require(displays.get("0"), "Could not read display 0 activities")
    prompts = [int(number) for number, body in displays.items()
               if any(INSTALLER + "/" in entry.partition("\n")[0] for entry in history_entries(body))]
    try:
        resumed = foreground(dump, 0, INSTALLER)
    except ValueError:
        # Android can omit the resumed record during unlock.
        resumed = None
    keyguard = re.search(r"\bmKeyguardShowing=(true|false)\b", dump)
    return dict(prompt_displays=prompts, resumed_on_0=resumed,
                keyguard_showing=keyguard[1] == "true" if keyguard else None)


def focused_installer(dump):
    """Keep only the focused installer component, never other window titles."""
    top = re.search(r"\bmTopFocusedDisplayId=(\d+)\b", dump)
    if top and top[1] != "0":
        return None
    sections = re.split(r"(?m)^\s*Display:\s*mDisplayId=(\d+)\b", dump)
    primary = dict(zip(sections[1::2], sections[2::2])).get("0", "")
    focus = re.search(r"(?m)^\s*mCurrentFocus=Window\{[^\n}]*?\bu0 (\S+?)\}", primary)
    if focus and focus[1].startswith(INSTALLER + "/"):
        return focus[1]
    return None


def connection_state(pair):
    # A frame may already be buffered after reading the prompt event. Never consume it.
    sock, stream = pair
    timeout = sock.gettimeout()
    try:
        readable = select.select([sock], [], [], 0)[0]
        sock.setblocking(False)
        if stream.peek(1):
            return "reply pending"
        return "closed" if readable else "quiet"
    except OSError:
        return "unreadable"
    finally:
        sock.settimeout(timeout)


def install_locked(cases):
    args, guest = cases.args, cases.lab.guest
    require(args.probe and args.probe.name == "EmulatteProbe.apk", "Specify --probe from the lab bundle")
    worker = Worker(guest, args)
    shell = worker.shell
    last = {}

    def stage(name, **fields):
        cases.emit(event="install-stage", case=args.case, stage=name, **fields)

    def installed():
        packages = shell("pm", "list", "packages", "-u", "--user", "0").splitlines()
        require("package:" + PACKAGE in packages, "Could not read the Android package list")
        return "package:" + PROBE in packages

    def active():
        dump = shell("dumpsys", "package", "installs")
        section = re.search(r"Active install sessions:(.*?)Finalized install sessions:", dump, re.S)
        require(section, "Could not read Android install sessions")
        return "appPackageName=" + PROBE in section[1].split()

    def activities():
        return installer_state(shell("dumpsys", "activity", "activities"))

    def prompt():
        # Force-stopping the installer would also close questions on other displays.
        return bool(activities()["prompt_displays"])

    def locked():
        try:
            guest.call("clipboard.get")
        except Rejected as error:
            return error.code == "locked"
        return False

    @contextmanager
    def waiting(name, *, socket_io=False):
        try:
            yield
        except (TimeoutError, socket.timeout, subprocess.TimeoutExpired) as error:
            if socket_io:
                # Snapshot before unwinding the PIN and install contexts. A timed-out
                # socket file can no longer be peeked, even if it had buffered data.
                try:
                    observe()
                except (OSError, ValueError, subprocess.TimeoutExpired):
                    pass
                last["connection"] = "timed out"
            stage("timeout", waiting_for=name, **last)
            raise TimeoutError(f"{name} timed out. Last observation {last}") from error

    def observe(pair=None):
        # Keep the previous sample if a query itself times out.
        state = dict(session_active=active(), **activities(), guest_locked=locked())
        if pair is not None:
            state["connection"] = connection_state(pair)
        last.clear()
        last.update(state)
        return state

    def wait(name, matches, pair=None):
        def check():
            state = observe(pair)
            return True if matches(state) else state

        with waiting(name):
            worker.wait(check, name, expected=(True,))

    def reply(pair, name):
        with waiting(name, socket_io=True):
            try:
                frame = receive(pair[1])
            except Rejected as error:
                stage("reply received", code=error.code)
                raise
            if "event" not in frame:
                stage("reply received", code="success")
        return frame

    require(not installed() and not active() and not prompt(),
            "Use a clean guest without the probe or a pending install")
    size = args.probe.stat().st_size
    require(size > 0, "Empty probe APK")
    parts = [dict(name="base.apk", size=size)]

    def lock(pair=None):
        shell("input", "keyevent", "KEYCODE_SLEEP")
        wait("Android lock", lambda s: s["guest_locked"], pair)
        shell("input", "keyevent", "KEYCODE_WAKEUP")
        refused(lambda: guest.call("clipboard.get"), "locked")
        stage("locked", **last)

    try:
        if args.case == "install-locked":
            with temporary_pin(args):
                lock()
                # No body should be needed for a refusal at the start.
                with guest.request("install", package=PROBE, parts=parts) as pair:
                    refused(lambda: reply(pair, "locked install refusal"), "locked")
                require(not active() and not prompt() and not installed(),
                        "A locked install created a session, prompt or package")
            cases.emit(event=args.case, installed=False, code="locked")
            return

        with ExitStack() as stack:
            with temporary_pin(args):
                pair = stack.enter_context(guest.request("install", package=PROBE, parts=parts,
                                                         installPrompt=True))
                with waiting("APK transfer", socket_io=True):
                    with args.probe.open("rb") as source, pair[0].makefile("wb") as stream:
                        shutil.copyfileobj(source, stream)
                stage("transfer done")
                require(reply(pair, "installPrompt event").get("event") == "installPrompt",
                        "Missing install prompt")
                wait("display 0 question", lambda s: s["session_active"] and 0 in s["prompt_displays"], pair)
                stage("question seen", **last)
                lock(pair)
                # Span a full one-second connection check in the guest.
                for _ in range(5):
                    StateChecks.quiet(pair)
                state = observe(pair)
                require(not installed() and state["session_active"] and 0 in state["prompt_displays"]
                        and state["guest_locked"], f"Install changed under the PIN lock. {state}")
                stage("question still present", **state)

            # PIN cleanup wakes Android. Keep one deadline for unlock and resume.
            unlocked = False

            def ready(state):
                nonlocal unlocked
                if not state["guest_locked"] and not unlocked:
                    unlocked = True
                    stage("unlocked", **state)
                if (state["guest_locked"] or state["keyguard_showing"] is not False
                        or not state["session_active"] or 0 not in state["prompt_displays"]
                        or not state["resumed_on_0"]):
                    return False
                # Resumed activities can still be behind the dismissing keyguard.
                last["focused_window"] = focused_installer(shell("dumpsys", "window", "displays"))
                return last["focused_window"] is not None

            wait("installer resume on display 0 after unlock", ready, pair)
            stage("installer resumed", **last)
            shell("input", "keyevent", "KEYCODE_BACK")
            stage("Back sent", focused_window=last["focused_window"], display=0)
            refused(lambda: reply(pair, "install reply after Back"), "aborted")
        wait("declined install cleanup", lambda s: not s["session_active"] and not s["prompt_displays"])
        require(not installed(), "Probe installed after refusal")
        cases.emit(event=args.case, display=0, installed=False, code="aborted")
    finally:
        try:
            wait("install session abandonment", lambda s: not s["session_active"])
        finally:
            if prompt():
                shell("am", "force-stop", "--user", "0", INSTALLER)
            if installed():
                shell("pm", "uninstall", PROBE)
                require(not installed(), "Could not remove the unexpected installation")
                raise ValueError("The probe was installed under the PIN lock")
