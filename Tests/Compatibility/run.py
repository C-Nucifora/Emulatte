#!/usr/bin/env python3
"""Run pinned packages against a running Emulatte guest."""

import argparse
from collections import Counter
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from contextlib import closing, contextmanager, ExitStack
import json
import math
from pathlib import Path
import re
import socket
import subprocess
import sys
import threading
import time
import zipfile

import fetch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from emulatte_acceptance import dimensions, elapsed, field
from frames import save_png, Unavailable
from protocol import Engine, Guest, Rejected, require


OBSERVE = 20
FINAL_WINDOW = 2
DISPLAY_POLL = 0.15
ERRORS = (OSError, ValueError, Rejected, Unavailable, fetch.FetchError,
          zipfile.BadZipFile, subprocess.SubprocessError)


class RunGuest(Guest):
    """Keep track of prompts that otherwise have no deadline during shutdown."""

    def __init__(self, runtime, timeout):
        super().__init__(runtime, timeout)
        self.lock = threading.Lock()
        self.stopping = False
        self.prompts = set()

    @contextmanager
    def request(self, op, **fields):
        if op != "install":
            with super().request(op, **fields) as connection:
                yield connection
            return
        with super().request(op, **fields) as (sock, stream):
            with self.lock:
                require(not self.stopping, "Run interrupted")
                self.prompts.add(sock)
            try:
                yield sock, stream
            finally:
                with self.lock:
                    self.prompts.discard(sock)

    def cancel_installs(self):
        with self.lock:
            self.stopping = True
            for sock in self.prompts:
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass  # Android already closed the connection.


def install(guest, app, path):
    package = app["package_name"]
    if app["format"] == "apk":
        guest.install(package, path)
        return

    # The pinned App Manager archive names each config APK after its split.
    # Keep language and density splits, as PackageInspector does for this set.
    require(app["format"] == "apks", "Unsupported package format")
    with zipfile.ZipFile(path) as archive, ExitStack() as stack:
        entries = {item.filename: item for item in archive.infolist()}
        require(len(entries) == len(archive.infolist()), "Duplicate archive member")
        require("base.apk" in entries, "Missing base.apk")
        parts = []
        for name in sorted(entries):
            if not name.endswith(".apk"):
                continue
            if name in ("config.armeabi_v7a.apk", "config.x86.apk", "config.x86_64.apk"):
                continue
            require(name == "base.apk" or re.fullmatch(r"config\.[\w.-]+\.apk", name, re.ASCII),
                    f"Unexpected split {name}")
            part = name if name == "base.apk" else "split_" + name
            parts.append((part, entries[name].file_size, stack.enter_context(archive.open(name))))
        guest.install_parts(package, parts)


def launcher(guest, app):
    apps = field(guest.call("list"), "apps", list)
    activities = [field(a, "activity", str) for a in apps
                  if field(a, "package", str) == app["package_name"]]
    pinned = app["smoke_test"]["activity"]
    if pinned in activities:
        return pinned
    require(len(activities) == 1, f"Cannot choose a launcher from {activities}")
    return activities[0]


def displays(guest):
    result = {}
    for display in field(guest.call("displays"), "displays", list):
        port = field(display, "port", int)
        require(port not in result, f"Ambiguous display port {port}")
        result[port] = field(display, "id", int)
    return result


def resolve(guest, port, attached):
    deadline = time.monotonic() + guest.timeout
    while True:
        display = displays(guest).get(port)
        if attached and display is not None and display > 0:
            return display
        if not attached and display is None:
            return
        if time.monotonic() >= deadline:
            raise TimeoutError(f"Android did not {'add' if attached else 'remove'} port {port}")
        time.sleep(DISPLAY_POLL)


def baseline(engine):
    # Some displays only start publishing once Android launches an activity.
    while not engine.events.empty():
        engine.event(time.monotonic())
    return engine.ring.snapshot() if engine.ring else None


def blank(rgb):
    return rgb.count(rgb[:3]) == len(rgb) // 3


def observe(engine, start, before, row):
    end = start + OBSERVE
    last = layout = None
    changing = False
    while time.monotonic() < end:
        try:
            when, fields = engine.event(end)
        except TimeoutError:
            break
        if when >= end:
            break
        if fields[0] != "frame" or when < start or not engine.ring:
            continue
        rgb = engine.ring.snapshot(int(fields[2]), exact=True)
        if rgb is None:
            continue
        if row["first_change_ms"] is None and (
                rgb != before if before is not None else not blank(rgb)):
            row["first_change_ms"] = round((when - start) * 1000, 3)
        if when >= end - FINAL_WINDOW and last is not None and rgb != last:
            changing = True
        last, layout = rgb, engine.layout

    if last is not None:
        row["frames"] = "blank" if blank(last) else "changing" if changing else "static"
    return layout, last


def adb(args, *command):
    result = subprocess.run(["adb", "-s", args.adb, *command], capture_output=True,
                            timeout=args.timeout, text=True, errors="replace")
    require(result.returncode == 0, result.stderr.strip() or result.stdout.strip() or "adb failed")
    return result.stdout.strip()


def foreground(dump, display, package):
    # The summary below the last display includes activities from every display.
    dump = re.split(r"(?m)^\s*Resumed activities in task display areas\b", dump, maxsplit=1)[0]
    sections = re.split(r"(?m)^\s*Display #(\d+)\b", dump)
    for number, body in zip(sections[1::2], sections[2::2]):
        if int(number) == display:
            records = re.findall(
                r"(?m)^[ \t]*(?:Resumed|(?:top|m)?ResumedActivity)[ \t]*[:=](.*)$", body)
            resumed = []
            for record in records:
                if record.strip() == "null":
                    continue
                component = re.search(r"\b([\w.]+)/", record)
                require(component, f"Unreadable resumed activity for display {display}")
                resumed.append(component[1])
            require(records, f"No resumed activity information for display {display}")
            return package in resumed
    raise ValueError(f"No activity dump for display {display}")


def crash_lines(args, since, package):
    output = adb(args, "logcat", "-b", "events", "-d", "-T", since, "-v", "brief",
                 "am_crash:I", "am_anr:I", "*:S")
    process = re.compile(r"\[\d+,\s*\d+,\s*" + re.escape(package) + r"(?::[^,]+)?,")
    return [line for line in output.splitlines() if process.search(line)]


def attempt(row, operation, action):
    try:
        return action()
    except ERRORS as error:
        row["errors"].append(f"{operation}: {error}")
        return None


def detach(args, engine, guest, acknowledged):
    command = f"display {engine.port} off"
    if acknowledged:
        engine.send(command)
    else:
        # The original connection may still have an unread attach reply.
        with closing(Engine(args.runtime, engine.port, args.timeout)) as recovery:
            recovery.send(command)
    resolve(guest, engine.port, False)
    return True


def remove(args, row, since):
    package = row["package"]
    if not args.adb:
        return "left_installed"
    if since:
        row["logcat"] = attempt(row, "logcat", lambda: crash_lines(args, since, package))
    attempt(row, "force-stop", lambda: adb(args, "shell", "am", "force-stop", package))
    result = attempt(row, "uninstall", lambda: adb(args, "uninstall", package))
    if result is None:
        return "failed"
    if "Success" not in result.splitlines():
        row["errors"].append(f"uninstall: {result or 'no reply'}")
        return "failed"
    return "removed"


def run_app(args, guest, port, app):
    package = app["package_name"]
    row = dict(id=app["id"], package=package, version=app["version"], sha256=app["sha256"], port=port,
               display=None, activity=None, install=None, install_ms=None, launch=None,
               launch_ms=None, first_change_ms=None, foreground=None, frames=None,
               png=None, logcat=None, closed=None, removal="not_attempted", errors=[])
    engine = since = None
    attaching = acknowledged = False
    stage = "cache"
    try:
        path = args.cache_dir / fetch.target_filename(app)
        fetch.verify_file(path, app["size"], app["sha256"])
        if args.adb:
            since = attempt(row, "log start", lambda: adb(args, "shell", "date", "+%s.%N"))
        stage = "install"
        print(f"{app['id']}  Confirm install on display 0", flush=True)
        start = time.monotonic()
        row["install"] = False
        try:
            install(guest, app, path)
            row["install"] = True
        finally:
            row["install_ms"] = elapsed(start)

        stage = "launch"
        row["activity"] = launcher(guest, app)
        engine = Engine(args.runtime, port, args.timeout)
        require(port not in displays(guest), f"Port {port} already in use")
        width, height = args.size
        attaching = True
        try:
            engine.send(f"display {port} {width} {height} {args.hz}")
            acknowledged = True
        except (ValueError, Unavailable):
            attaching = False  # The engine explicitly rejected the command.
            raise
        row["display"] = resolve(guest, port, True)
        before = baseline(engine)
        start = None

        def launch_started(when):
            nonlocal start
            start = when

        row["launch"] = False
        try:
            guest.launch(package=package, activity=row["activity"], display=row["display"],
                         on_start=launch_started)
            row["launch"] = True
        finally:
            if start is not None:
                row["launch_ms"] = elapsed(start)

        stage = "observation"
        layout, rgb = observe(engine, start, before, row)
        if args.adb:
            row["foreground"] = attempt(row, "foreground", lambda: foreground(
                adb(args, "shell", "dumpsys", "activity", "activities"), row["display"], package))
        if rgb is not None:
            image = Path("frames") / (row["id"] + ".png")
            target = args.output / image
            temporary = target.with_suffix(".png.tmp")
            try:
                save_png(temporary, layout, rgb)
                temporary.replace(target)
            finally:
                temporary.unlink(missing_ok=True)
            row["png"] = str(image)
        row["outcome"] = ("not_foreground" if row["foreground"] is False
                          else row["frames"] or "no_frame")
    except ERRORS as error:
        row["errors"].append(str(error))
        row["outcome"] = stage + "_failed"
    finally:
        if attaching:
            row["closed"] = bool(attempt(
                row, "close display", lambda: detach(args, engine, guest, acknowledged)))
        if engine:
            attempt(row, "close sockets", engine.close)
        if row["install"]:
            row["removal"] = remove(args, row, since)
    return row


def markdown(records):
    totals = Counter(row["outcome"] for row in records)
    lines = ["# Compatibility results", "", "Outcome | Apps", "--- | ---:"]
    lines.extend(f"{key} | {totals[key]}" for key in sorted(totals))
    lines.append(f"Total apps | {len(records)}")
    lines.extend(["", "Outcome | App | Install ms | Launch ms | First change ms | Foreground | "
                  "Frames | Last frame | Removal | Errors",
                  "--- | --- | ---: | ---: | ---: | --- | --- | --- | --- | ---:"])
    for row in sorted(records, key=lambda r: (r["outcome"], r["id"])):
        png = f"[PNG]({row['png']})" if row["png"] else None
        values = [row[key] for key in ("outcome", "id", "install_ms", "launch_ms",
                                       "first_change_ms", "foreground", "frames")]
        values.extend([png, row["removal"], len(row["errors"])])
        lines.append(" | ".join("-" if v is None else str(v) for v in values))
    return "\n".join(lines) + "\n"


def save(output, results):
    records = [results[key] for key in sorted(results)]
    data = json.dumps(dict(schema_version=1, results=records), indent=2) + "\n"
    for name, content in (("results.json", data), ("results.md", markdown(records))):
        temporary = output / (name + ".tmp")
        temporary.write_text(content, encoding="utf-8")
        temporary.replace(output / name)


def run(args):
    apps = fetch.select_apps(fetch.load_manifest(), ids=args.apps, select_all=args.all)
    report = args.output / "results.json"
    results = {}
    if report.exists():
        data = json.loads(report.read_text(encoding="utf-8"))
        require(field(data, "schema_version", int) == 1, "Unknown results schema")
        records = field(data, "results", list)
        results = {field(row, "id", str): row for row in records}
        require(len(results) == len(records), "Duplicate app in results")
    if not args.redo:
        for app in apps:
            old = results.get(app["id"])
            if old is not None:
                require(old.get("package") == app["package_name"]
                        and old.get("version") == app["version"]
                        and old.get("sha256") == app["sha256"],
                        f"Cannot verify the recorded build for {app['id']}. "
                        "Use --redo for this app or choose a new output folder.")
    pending = [app for app in apps if args.redo or app["id"] not in results]
    args.output.mkdir(mode=0o700, parents=True, exist_ok=True)
    (args.output / "frames").mkdir(exist_ok=True)
    if not pending:
        save(args.output, results)
        return
    guest = RunGuest(args.runtime, args.timeout)
    taken = displays(guest)
    ports = [p for p in range(1, 16) if p not in taken]
    workers = min(args.parallel, len(pending))
    require(len(ports) >= workers, f"Need {workers} free app ports, found {len(ports)}")

    if args.redo:
        # Retire the old rows before any worker can replace a picture. A normal
        # resume can now distinguish unfinished apps from completed ones.
        for app in pending:
            results.pop(app["id"], None)
        save(args.output, results)
        for app in pending:
            (args.output / "frames" / (app["id"] + ".png")).unlink(missing_ok=True)

    def record(row):
        results[row["id"]] = row
        save(args.output, results)
        print(f"{row['id']}  {row['outcome']}  {row['removal']}", flush=True)

    if workers == 1:
        for app in pending:
            record(run_app(args, guest, ports[0], app))
        return

    with ThreadPoolExecutor(max_workers=workers) as pool, ExitStack() as cleanup:
        # On Ctrl-C or a report error, close unanswered prompts before joining.
        cleanup.callback(guest.cancel_installs)
        remaining = iter(pending)
        active = {pool.submit(run_app, args, guest, port, next(remaining)): port
                  for port in ports[:workers]}
        while active:
            completed, _ = wait(active, return_when=FIRST_COMPLETED)
            for done in completed:
                port = active.pop(done)
                record(done.result())
                app = next(remaining, None)
                if app:
                    active[pool.submit(run_app, args, guest, port, app)] = port


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("runtime", "cache-dir", "output"):
        parser.add_argument("--" + name, required=True, type=Path)
    selection = parser.add_mutually_exclusive_group(required=True)
    selection.add_argument("--apps", type=lambda s: [x.strip() for x in s.split(",")])
    selection.add_argument("--all", action="store_true")
    parser.add_argument("--redo", action="store_true")
    parser.add_argument("--parallel", type=int, default=1)
    parser.add_argument("--adb", metavar="SERIAL")
    parser.add_argument("--size", type=dimensions, default="720x1280")
    parser.add_argument("--hz", type=int, default=60)
    parser.add_argument("--timeout", type=float, default=10)
    args = parser.parse_args(argv)
    if args.parallel < 1 or not 24 <= args.hz <= 240:
        parser.error("Use positive parallelism and 24 to 240 Hz")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Use a positive finite timeout")
    try:
        run(args)
    except ERRORS as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
