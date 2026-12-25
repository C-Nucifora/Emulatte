"""Services that send Android's inside to the host. A release leaves them out.

Only Cuttlefish has them. No phone does. They come from device/google/cuttlefish
at 2258630a, shared/device.mk and guest/monitoring.
"""

import re

# Service: (init script, program that only this service uses). Paths follow the target-files archive.
REMOVED = {
    # Sends logcat -b all to /dev/hvc2, which the engine writes to the instance folder. It stays until
    # both sides change, see WAITING.
    "seriallogging": ("VENDOR/etc/init/seriallogging.rc", None),
    # Listens on vsock port 6520 for all callers and forwards to TCP port 5555, adb's.
    "socket_vsock_proxy": ("VENDOR/etc/init/init.cutf_cvm.rc", "VENDOR/bin/socket_vsock_proxy"),
    # Sends each crash dump, with memory of the app, to a vsock port of the host. It sleeps without one.
    "tombstone_transmit": ("PRODUCT/etc/init/init.rc", "PRODUCT/bin/tombstone_transmit"),
}
# The engine takes the first byte of that log as the sign that Android is up. Without it the engine never
# raises the rollback indexes, and SIGTERM ends it at once. Empty this when init writes marker lines to
# /dev/kmsg, which reach the engine through hvc0, and the engine no longer needs this log. release.py --drop-log-stream does it for one build.
WAITING = ("seriallogging",)
# A user build of a phone runs these too. All but the last are in AOSP's
# base_system.mk for every variant. They stay, and the facts file names them.
KEPT = {
    "traced": "collects traces that somebody asks for",
    "traced_probes": "reads kernel and system counters for traced",
    "perfetto_upload_after_reboot": "runs once after boot and hands over a trace that a reboot cut short",
    "profcollectctl_set_property": "runs once after boot and copies settings for the profile collector, which is off",
    "incidentd": "collects the state of system services for incident reports",
    "vendor.dumpstate-default": "adds the vendor's part to a bug report. A phone has its maker's own",
}
WATCHED = (*REMOVED, *KEPT)
SECTION = re.compile(r"(service|on|import)\s")


def names(script):
    """The services an init script defines."""
    return set(re.findall(r"^service\s+(\S+)", script, re.M))


def strip(script, name):
    """Take a service and the commands that start it out of an init script."""
    kept, inside = [], False
    for line in script.splitlines(keepends=True):
        if SECTION.match(line):
            inside = line.split()[:2] == ["service", name]
        if not inside and not re.fullmatch(rf"\s+(start|enable|restart|exec_start)\s+{re.escape(name)}\s*", line):
            kept.append(line)
    text = "".join(kept)
    if name in names(text) or name not in names(script):
        raise ValueError(f"expected one service {name}")
    return text


def remove(tree, keep=()):
    """Edit the target-files tree. Delete a script that has nothing left to do."""
    for name, (script, program) in REMOVED.items():
        if name in keep:
            continue
        path = tree / script
        text = strip(path.read_text(), name)
        if any(SECTION.match(line) for line in text.splitlines()):
            path.write_text(text)
        else:
            path.unlink()
        if program:
            (tree / program).unlink()
