"""Observe installer access on first boot, before installing any lab APK."""

import re
import shlex
import subprocess
import time

from protocol import require

PACKAGE = "org.local.emulatte.guest"
OP = "REQUEST_INSTALL_PACKAGES"
GET = ("cmd", "appops", "get", "--user", "0", PACKAGE, OP)
STATE = ("cmd", "activity", "get-started-user-state", "0")
USER = ("cmd", "activity", "get-current-user")
CE = ("getprop", "sys.user.0.ce_available")
BOOT = ("getprop", "sys.boot_completed")
SCRIPT = "/system_ext/etc/emulatte/obb-access.sh"
# Filter on Android. No full device logs, clearing, elevation or persistent tracing.
FILTER = ("obb-access[.]sh|init[.]emulatte[.]rc|sys[.]user[.]0[.]ce_available"
          "|emulatte-milestone: (boot|unlock)|avc: *denied.*(u:r:shell:s0|comm=\"(sh|cmd)\")"
          "|(AppOps|appops).*org[.]local[.]emulatte[.]guest")
# The monotonic prefix has no colon. Reject other tags quoting the guest.
RECOVERY = ("^([^:]* )?EmulatteGuestService: "
            "(restarting for|could not check) expansion file access$")
LOGS = {"logcat": (f"set -o pipefail; logcat -b all -d -v monotonic | sed -nE '/{FILTER}|{RECOVERY}/p'",),
        "kernel": (f"set -o pipefail; dmesg | sed -nE '/{FILTER}/p'",)}
INFO = (("getprop", "ro.debuggable"), ("getprop", "ro.build.type"),
        ("getprop", "ro.build.fingerprint"))


def preview(args):
    prefix = ["adb", "-s", args.adb or "<serial>"]
    print("# Read only. Start before first boot. No lab installation or engine needed.")
    print(shlex.join(prefix + ["wait-for-device"]))
    for command in (*INFO, BOOT, CE, STATE, GET):
        print(shlex.join([*prefix, "shell", *command]))
    print("# Repeat the boot, storage, user and app-op reads through boot and user 0 unlock.")
    for command in (USER, ("ls", "-lZ", SCRIPT), *LOGS.values(), GET):
        print(shlex.join([*prefix, "shell", *command]))
    print("# A grant can arrive later. Run this case again on the same boot before the first install.")


def read(args, *command):
    result = subprocess.run(["adb", "-s", args.adb, "shell", *command], capture_output=True,
                            timeout=args.timeout, text=True, errors="replace")
    return result.returncode, result.stdout.rstrip("\n"), result.stderr.strip()


def mode(raw):
    # Keep the exact output too. An unfamiliar format can explain a successful no-op.
    if raw == "No operations.\nDefault mode: default":
        return "default", "grant"
    if raw.startswith("Uid mode: "):
        entry = re.match("Uid mode: " + OP + r": (\w+)", raw)
        return (entry[1] if entry else "unknown"), "preserve-uid"
    match = re.fullmatch(OP + r": (\w+)(; .*)?", raw)
    if match:
        value = match[1]
        return value, "grant" if value == "default" else "preserve"
    return "unknown", "unmatched"


def sample(args):
    boot_status, boot, boot_error = read(args, *BOOT)
    require(boot_status == 0, boot_error or "Could not read the boot property")
    ce = read(args, *CE)[1]
    state = read(args, *STATE)[1]
    code, raw, error = read(args, *GET)
    value, guard = ("unknown", "read-failed") if code else mode(raw)
    return dict(boot_completed=boot, ce_available=ce, user_state=state, mode=value,
                guard=guard, appops=raw, status=code, error=error)


def evidence(args):
    lines, recovery, failures = [], [], {}
    for source, command in LOGS.items():
        status, raw, error = read(args, *command)
        if status:
            failures[source] = error or f"exit {status}"
        for line in raw.splitlines():
            if source == "logcat" and re.match(RECOVERY, line):
                recovery.append(line)
            else:
                lines.append(line)
    lines = list(dict.fromkeys(lines))
    init = [line for line in lines if "avc:" not in line and
            any(tag in line for tag in ("obb-access.sh", "init.emulatte.rc", "sys.user.0.ce_available",
                                       "emulatte-milestone: boot", "emulatte-milestone: unlock"))]
    exits = [int(match[1]) for line in init
             if (match := re.search(r"obb-access\.sh.*exited with status (\d+)", line))]
    pids = {m[1] for line in init if "obb-access.sh" in line
            if (m := re.search(r"\bpid[ =]+(\d+)", line))}
    denials, candidates = [], []
    for line in lines:
        if not re.search(r"avc:\s*denied", line):
            continue
        pid = re.search(r"\bpid=(\d+)", line)
        if "obb-access.sh" in line or (pid and pid[1] in pids):
            denials.append(line)
        elif re.search(r'\bcomm="(?:cmd|sh)"|appops_service|shell_exec', line):
            candidates.append(line)
    return dict(init=init, exit_status=exits[-1] if exits else None, denials=denials,
                possible_denials=candidates, log_errors=failures,
                guest_recovery=list(dict.fromkeys(recovery)),
                appops_log=[line for line in lines if PACKAGE in line and "avc:" not in line])


def matches(samples, current_user, logs):
    last = samples[-1]
    findings = []
    if samples[0]["user_state"] == "RUNNING_UNLOCKED" or samples[0]["ce_available"] == "true":
        findings.append("early-window-missed")
    if current_user != "0":
        findings.append("other-user" if current_user.isdigit() else "user-unknown")
    if last["ce_available"] != "true":
        findings.append("storage-trigger-not-observed")
    if logs["denials"]:
        findings.append("selinux-denial")
    if logs["possible_denials"]:
        findings.append("check-unattributed-denials")
    if any("obb-access.sh" in line and " received " in line for line in logs["init"]):
        findings.append("init-command-signalled")
    if logs["exit_status"] is None:
        findings.append("init-exit-not-observed")
    elif logs["exit_status"] != 0:
        findings.append("init-command-failed")
    if any(row["status"] for row in samples[:-1]):
        findings.append("early-read-failed")
    if any(row["mode"] == "allow" for row in samples[:-1]) and last["mode"] not in ("allow", "unknown"):
        findings.append("allow-no-longer-observed")
    if any("No UID for" in row["error"] + row["appops"] for row in samples):
        findings.append("package-unresolved")
    if any("Unknown operation" in row["error"] + row["appops"] for row in samples):
        findings.append("op-name-rejected")
    if last["guard"] == "preserve-uid":
        findings.append("uid-override")
    elif last["guard"] in ("unmatched", "read-failed"):
        findings.append(last["guard"])
    elif last["mode"] == "allow":
        findings.append("source-allowed")
    elif last["mode"] == "default":
        findings.append("still-default")
    else:
        findings.append("nondefault-preserved")
    return findings


def run(args, emit):
    require(args.adb, "Specify --adb SERIAL for the fresh development guest")
    wait = subprocess.run(["adb", "-s", args.adb, "wait-for-device"])
    require(wait.returncode == 0, "Could not wait for the selected guest")
    debug, build, fingerprint = [read(args, *cmd)[1] for cmd in INFO]
    require(debug == "1" and build in ("userdebug", "eng"), "Expected a development guest")
    emit(event="installer-appop", fingerprint=fingerprint)
    samples = []

    def record(phase):
        row = sample(args)
        if not samples or row != samples[-1] or phase == "final":
            samples.append(row)
            emit(event="appop", phase=phase, **row)
        return row

    row = record("adb-online")
    while row["boot_completed"] != "1" or row["user_state"] != "RUNNING_UNLOCKED":
        if row["boot_completed"] == "1":
            require(row["user_state"] in ("BOOTING", "RUNNING_LOCKED", "RUNNING_UNLOCKING"),
                    "Could not establish Android user 0 state after boot")
        time.sleep(1)
        row = record("boot-or-unlock")
    user = read(args, *USER)[1]
    code, file, error = read(args, "ls", "-lZ", SCRIPT)
    logs = evidence(args)
    record("final")
    emit(event="installer-evidence", current_user=user, script=file if not code else error,
         matches=matches(samples, user, logs), **logs)
    emit(event="complete", case="installer-appop")
