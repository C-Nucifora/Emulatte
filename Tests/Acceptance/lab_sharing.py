"""Explicit probes for Android Settings and a nonsecure keyguard on a disposable guest."""

from contextlib import ExitStack
import re
import time
import uuid

from accessibility import event, session, validate_snapshot, watch
from device_common import SERVICE, refused
from launch import adb
from protocol import receive, require

SERVICES = "enabled_accessibility_services"
BRIDGE = SERVICE + "/" + SERVICE + ".A11yBridge"


def service_off(cases):
    args, guest = cases.args, cases.lab.guest

    def services():
        return adb(args, "shell", "settings", "get", "secure", SERVICES)

    initial = guest.call("a11y.status")
    require(initial.get("enabled") is False and not initial["revoked"], "Expected an idle bridge")
    require(services() in ("", "null"), "Start with no Android accessibility services")
    grant = str(uuid.uuid4())
    with guest.request("a11y.connect", grant=grant, revision=initial["revision"]) as (_, stream):
        event(stream, "ready")
        require(guest.call("a11y.status")["enabled"] is True, "Android switch not reported on")
        require(services() in (BRIDGE, SERVICE + "/.A11yBridge"), "Unexpected accessibility services")
        # Android Settings takes this component out of the list. Never restore a revoked grant.
        adb(args, "shell", "settings", "delete", "secure", SERVICES)
        off = guest.call("a11y.status")
        require(off["enabled"] is False and off["revoked"] is True
                and off["instance"] == initial["instance"] and off["revision"] != initial["revision"],
                "Android switch did not revoke this revision")
        event(stream, "revoked")
    refused(lambda: guest.call("a11y.watch", grant=grant, display=args.display), "disabled")
    refused(lambda: guest.call("a11y.connect", grant=str(uuid.uuid4()),
                               revision=initial["revision"]), "revoked")
    require(services() in ("", "null") and guest.call("a11y.status") == off,
            "The old revision changed Android's switch")
    cases.emit(event="service-off", enabled=False, revoked=True, stale_refused=True)


def swipe_command(apk, action):
    return ("shell", "CLASSPATH=" + apk, "app_process", "/", SERVICE + ".SwipeLock", action)


SWIPE_DEFAULT = ("cmd", "overlay", "lookup", "--user", "0", "android",
                 "android:bool/config_disableLockscreenByDefault")
SWIPE_POLICY = ("locksettings", "get-disabled", "--user", "0")


def swipe(cases):
    args, guest = cases.args, cases.lab.guest
    default = adb(args, "shell", *SWIPE_DEFAULT)
    disabled = adb(args, "shell", *SWIPE_POLICY)
    require(default in ("true", "false") and disabled in ("true", "false"),
            "Expected boolean framework and effective lock screen policies")
    policy = dict(disabled_by_default=default == "true", disabled=disabled == "true")
    cases.emit(event="swipe-policy", **policy)
    path = adb(args, "shell", "pm", "path", SERVICE)
    match = re.fullmatch(r"package:(/[a-zA-Z0-9_./=+~-]+[.]apk)", path)
    require(match, "Expected a single installed development guest APK")

    def helper(action):
        return adb(args, *swipe_command(match[1], action))

    shown = False

    def wait_for(expected):
        deadline = time.monotonic() + args.timeout
        while (last := helper("state")) != expected:
            require(last in ("hidden", "swipe"), "Unknown keyguard state")
            if time.monotonic() >= deadline:
                if expected == "swipe" and default == disabled == "true":
                    return False
                raise TimeoutError(f"Waiting for keyguard {expected}, last={last} "
                                   f"show={shown} disabled={disabled} default={default}")
            time.sleep(0.1)
        return True

    cases.launch("blank")
    grant = str(uuid.uuid4())
    with ExitStack() as stack:
        session(stack, guest, grant, guest.call("a11y.status"))
        wait_for("hidden")
        try:
            helper("show")
            shown = True
            if not wait_for("swipe"):
                cases.emit(event="swipe", last="hidden", **policy,
                           verdict="swipe lock screen unreachable on this image: "
                                   "lock screen disabled by default")
                return
            # Open a fresh watch after the transition to exclude buffered pre-lock snapshots.
            pair = watch(stack, guest, args.display, grant)
            frame = receive(pair[1])
            paused = frame["event"] == "locked"
            if not paused:
                require(frame["event"] == "snapshot", "Expected a lock or a snapshot")
                validate_snapshot(frame, 0)
            # An unknown node cannot change anything. A lock must be checked before lookup.
            refused(lambda: guest.call("a11y.action", display=args.display, grant=grant,
                                       node=0, action="focus"), "locked" if paused else "stale")
            require(helper("state") == "swipe", "Nonsecure keyguard disappeared during the check")
            cases.emit(event="swipe", **policy, sharing="paused" if paused else "allowed")
        finally:
            adb(args, "shell", "wm", "dismiss-keyguard")
            wait_for("hidden")
        if paused:
            validate_snapshot(event(pair[1], "snapshot"), 0)
