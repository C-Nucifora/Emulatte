"""Services that send Android's inside to the host. A release leaves them out.

Only Cuttlefish has them. No phone does. They come from device/google/cuttlefish
at 2258630a, shared/device.mk and guest/monitoring.
"""

import re
import stat
from zipfile import BadZipFile
from zlib import error as ZlibError

# Service: (init script, program that only this service uses). Paths follow the target-files archive.
REMOVED = {
    # Sends logcat -b all to /dev/hvc2, which the engine writes to the instance folder.
    "seriallogging": ("VENDOR/etc/init/seriallogging.rc", None),
    # Listens on vsock port 6520 for all callers and forwards to TCP port 5555, adb's.
    "socket_vsock_proxy": ("VENDOR/etc/init/init.cutf_cvm.rc", "VENDOR/bin/socket_vsock_proxy"),
    # Sends each crash dump, with memory of the app, to a vsock port of the host. It sleeps without one.
    "tombstone_transmit": ("PRODUCT/etc/init/init.rc", "PRODUCT/bin/tombstone_transmit"),
}
LAB_LOG_STREAM = "lab-log-stream"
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
# The 32-bit and no-zygote modes use the same self-test script on Cuttlefish.
SELF_TEST_LINKS = {"VENDOR/etc/boringssl_self_test.no_zygote.rc", "VENDOR/etc/boringssl_self_test.zygote32.rc"}
SELF_TEST = "boringssl_self_test.zygote64_32.rc"
SECTIONS = ("service", "on", "import")
LAUNCH = ("start", "enable", "restart", "exec_start")
# init/tokenizer.cpp at f27a8b52. A comment starts between words. Double
# quotes and backslash continuations can span physical lines within a word.
TOKEN = re.compile(r'#[^\n]*|[ \t\r]+|\n|(?:[^ \t\r\n"\\]+|"[^"]*"|\\(?:\r?\n[ \t]*|.))+|.')


def names(script):
    """The services an init script defines."""
    return {words[1] for _, words in statements(script) if words[:1] == ["service"]}


def in_image(fs, apex):
    """Read service declarations from the unpacked partitions and APEXes."""
    return {name for root in (fs, apex) for path in root.rglob("*.rc") if path.is_file()
            for name in names(path.read_text())}


def statements(script):
    """Read init commands, keeping the original text of each for strip()."""
    def unquote(match):
        # Inside quotes init copies even backslashes literally.
        if match[0].startswith('"'):
            return match[0][1:-1]
        char = match[1]
        return {"n": "\n", "r": "\r", "t": "\t"}.get(char, char or "")

    if "\0" in script:
        raise ValueError("NUL in init script")
    start, words = 0, []
    for match in TOKEN.finditer(script if script.endswith("\n") else script + "\n"):
        token = match[0]
        if token[0] in "# \t\r":
            continue
        if token == '"':
            raise ValueError("unterminated quote")
        if token != "\n":
            words.append(re.sub(r'"[^"]*"|\\\r?\n[ \t]*|\\(.)', unquote, token))
            continue
        if words[:1] == ["service"] and (len(words) < 3 or not words[1] or not words[2]):
            raise ValueError("expected a service name and program")
        if (words[:1] == ["import"] and len(words) != 2) or words == ["on"]:
            raise ValueError("malformed init section")
        if words[:1] == ["onrestart"] and (len(words) == 1 or words[1] in SECTIONS):
            raise ValueError("expected a command after onrestart")
        yield script[start:match.end()], words
        start, words = match.end(), []
    if start < len(script):
        raise ValueError("unfinished init command")


def launches(words):
    """Return the service named by an init command or an onrestart option."""
    if words[:1] == ["onrestart"]:
        words = words[1:]
    if words[:2] in (["restart", "--only-if-running"], ["setprop", "ctl.start"], ["setprop", "ctl.restart"]):
        arguments = words[2:]
    elif not words or words[0] not in LAUNCH:
        return None
    else:
        arguments = words[1:]
    if len(arguments) != 1:
        raise ValueError("malformed service command")
    return arguments[0]


def strip(script, name):
    """Take one service and the commands that start it out of an init script."""
    kept, count = [], 0
    section, inside = None, False
    for raw, words in statements(script):
        if words and words[0] in SECTIONS:
            section = words[0]
            inside = words[:2] == ["service", name]
            if inside:
                count += 1
        elif words and section in (None, "import"):
            raise ValueError("init command outside an action or service")
        if raw.lstrip().startswith("#") or (not inside and launches(words) != name):
            kept.append(raw)
    if count != 1:
        raise ValueError(f"expected one service {name}")
    return "".join(kept)


def has_sections(script):
    return any(words and words[0] in SECTIONS for _, words in statements(script))


def program_used(words):
    """An init service or exec command can also run a program under another name."""
    if words[:1] == ["service"]:
        return words[2]
    if words[:1] == ["onrestart"]:
        words = words[1:]
    if words and words[0] in ("exec", "exec_background"):
        index = words.index("--") + 1 if "--" in words else 1
        if index >= len(words):
            raise ValueError("missing exec program")
        return words[index]
    return None


def inspect_source(archive, files, blockers):
    """Preview the release cleanup in a source target-files ZIP. Only read init scripts."""
    def regular(path):
        if path not in files:
            return False
        entry = archive.getinfo(path)
        return entry.file_size > 0 and stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFREG)

    plan, scripts, programs = {}, {}, {}
    for name, (path, program) in REMOVED.items():
        scripts[path] = name
        plan[name] = dict(script=path, declarations=[], scriptAction=None,
                          program=program or "SYSTEM/bin/logcat", programAction="delete" if program else "keep")
        if program:
            programs["/" + program.lower()] = program
        binary = plan[name]["program"]
        if not regular(binary):
            blockers.append(f"missing, empty or non-regular program for {name}: {binary}")
            plan[name]["programAction"] = None

    for path in sorted(p for p in archive.namelist() if p.endswith(".rc")):
        if not regular(path):
            entry = archive.getinfo(path)
            # Check the byte string in the ZIP. Never follow a link on the host.
            # The destination is a regular member scanned in this same loop.
            if (path in SELF_TEST_LINKS and stat.S_ISLNK(entry.external_attr >> 16)
                    and regular("VENDOR/etc/" + SELF_TEST) and archive.read(entry) == SELF_TEST.encode()):
                continue
            if path in scripts or entry.file_size or stat.S_ISLNK(entry.external_attr >> 16):
                blockers.append(f"empty or non-regular init script: {path}")
            continue
        try:
            text = archive.read(path).decode()
            lines = list(statements(text))
            for _, words in lines:
                if words[:1] == ["service"] and words[1] in plan:
                    name = words[1]
                    plan[name]["declarations"].append(path)
                    if words[2] != "/" + plan[name]["program"].lower():
                        blockers.append(f"unexpected program for {name} in {path}")
            # Check commands in the text that would survive the edit, including
            # commands in other partitions and ramdisks that remove() never opens.
            if path in scripts:
                name = scripts[path]
                if plan[name]["declarations"].count(path) == 1:
                    kept = strip(text, name)
                    plan[name]["scriptAction"] = "edit" if has_sections(kept) else "delete"
                    lines = statements(kept)
            for _, words in lines:
                service = launches(words)
                if service in plan:
                    blockers.append(f"{path} would still start {service}")
                program = program_used(words)
                if program in programs:
                    blockers.append(f"{path} would still run {programs[program]}")
        except (BadZipFile, EOFError, OSError, RuntimeError, ValueError, ZlibError):
            blockers.append(f"malformed init script: {path}")

    for name, review in plan.items():
        path = review["script"]
        if review["declarations"] != [path]:
            blockers.append(f"expected one service {name} in {path}, found {review['declarations']}")
            review["scriptAction"] = None
    return plan


def remove(tree, keep=()):
    """Edit the target-files tree. Delete a script that has nothing left to do."""
    for name, (script, program) in REMOVED.items():
        if name in keep:
            continue
        path = tree / script
        text = strip(path.read_text(), name)
        if has_sections(text):
            path.write_text(text)
        else:
            path.unlink()
        if program:
            (tree / program).unlink()
