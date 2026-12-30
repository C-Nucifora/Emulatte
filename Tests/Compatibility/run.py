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
from inspect_apk import LANDSCAPE_ORIENTATIONS, PORTRAIT_ORIENTATIONS

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from emulatte_acceptance import dimensions, elapsed, field
from frames import Unavailable
from launch import LaunchLog, activity_state, adb, baseline, observe as observe_frames, oriented_size
from protocol import Engine, Guest, Rejected, receive, require


OBSERVE = 20
FINAL_WINDOW = 2
DISPLAY_POLL = 0.15
OBB_CHUNK_SIZE = 1 << 20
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


def install_obb(guest, app, obb_path):
    """Install a companion OBB file using Emulatte's obb.list + obb.import protocol."""
    obb = app["obb"]
    package = app["package_name"]
    name = fetch.target_obb_filename(app)
    size = int(obb["size"])
    listing = guest.call("obb.list", package=package)
    free = listing.get("free")
    if isinstance(free, int) and not isinstance(free, bool):
        require(size <= free, f"Not enough space on Android for {name} ({size} bytes needed, {free} bytes free)")
    with guest.request("obb.import", package=package, name=name, size=size) as (sock, stream):
        sent = 0
        with obb_path.open("rb") as handle:
            while True:
                chunk = handle.read(OBB_CHUNK_SIZE)
                if not chunk:
                    break
                sock.sendall(chunk)
                sent += len(chunk)
        require(sent == size, f"Short OBB read for {name}: expected {size} bytes, sent {sent}")
        receive(stream)


def launcher(guest, app):
    apps = field(guest.call("list"), "apps", list)
    activities = [field(a, "activity", str) for a in apps
                  if field(a, "package", str) == app["package_name"]]
    pinned = app["smoke_test"]["activity"]
    if pinned in activities:
        return pinned
    require(len(activities) == 1, f"Cannot choose a launcher from {activities}")
    return activities[0]


def check_orientation(app):
    orientation = app.get("orientation")
    if orientation is None:
        return
    tags = app.get("exercises", [])
    landscape_tag, portrait_tag = "landscape_only" in tags, "portrait_only" in tags
    landscape_ori = orientation in LANDSCAPE_ORIENTATIONS
    portrait_ori = orientation in PORTRAIT_ORIENTATIONS
    orient_tags = sorted(t for t in tags if t in ("landscape_only", "portrait_only"))
    require(landscape_tag == landscape_ori and portrait_tag == portrait_ori,
            f"Orientation mismatch for {app['package_name']}: "
            f"orientation={orientation}, exercises={orient_tags}")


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


def observe(engine, start, before, row):
    layout, _ = observe_frames(engine, start, before, row, row["observe_s"], size=row.get("size"),
                               final_window=FINAL_WINDOW)
    return layout is not None


def crash_lines(args, since, package):
    # Filter the third field before brief gives each line of a crash message its own prefix.
    process = r"\[\s*\d+\s*,\s*\d+\s*,\s*" + re.escape(package) + r"(?::[^,\s]+)?\s*,"
    output = adb(args, "logcat", "-b", "events", "-d", "-T", since, "-v", "brief",
                 "-e", "^" + process, "am_crash:I", "am_anr:I", "*:S")
    event = re.compile(r"I/am_(?:crash|anr)\s*\(\s*\d+\):\s*" + process)
    return [line for line in output.splitlines() if event.match(line)]


def error_message(error):
    return str(error) or type(error).__name__


def attempt(row, operation, action):
    try:
        return action()
    except ERRORS as error:
        row["errors"].append(f"{operation}: {error_message(error)}")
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
               launch_ms=None, first_rgb_change_ms=None, first_change_ms=None, frame_draw_ms=None,
               displayed_ms=None, permission_prompt=None, observe_s=args.observe, visible_since_ms=None,
               draw_ms=None, size=None, foreground=None, frames=None,
               png=None, logcat=None, closed=None, removal="not_attempted", errors=[])
    engine = since = None
    attaching = acknowledged = installed_apk = False
    obb_path = None
    stage = "cache"
    try:
        path = args.cache_dir / fetch.target_filename(app)
        fetch.verify_file(path, app["size"], app["sha256"])
        obb_name = fetch.target_obb_filename(app)
        if obb_name is not None:
            obb = app["obb"]
            obb_path = args.cache_dir / obb_name
            fetch.verify_file(obb_path, int(obb["size"]), str(obb["sha256"]).lower())
        if args.adb:
            since = attempt(row, "log start", lambda: adb(args, "shell", "date", "+%s.%N"))
        stage = "install"
        print(f"{app['id']}  Confirm install on display 0", flush=True)
        start = time.monotonic()
        row["install"] = False
        try:
            install(guest, app, path)
            installed_apk = True
            if obb_path is not None:
                install_obb(guest, app, obb_path)
            row["install"] = True
        finally:
            row["install_ms"] = elapsed(start)

        stage = "launch"
        row["activity"] = launcher(guest, app)
        engine = Engine(args.runtime, port, args.timeout)
        require(port not in displays(guest), f"Port {port} already in use")
        check_orientation(app)
        width, height = oriented_size(args.size, package, app)
        row["size"] = (width, height)
        attaching = True
        try:
            engine.send(f"display {port} {width} {height} {args.hz}")
            acknowledged = True
        except (ValueError, Unavailable):
            attaching = False  # The engine explicitly rejected the command.
            raise
        row["display"] = resolve(guest, port, True)
        log = LaunchLog(args)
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
        # Android does not guarantee redaction on these displays. Keep only measurements.
        saw_frame = observe(engine, start, before, row)
        log.finish(package, row)
        if log.error:
            row["errors"].append("Displayed: " + log.error)
        if args.adb:
            state = attempt(row, "foreground", lambda: activity_state(
                adb(args, "shell", "dumpsys", "activity", "activities"), row["display"], package))
            if state is not None:
                row["permission_prompt"] = state == "permission_prompt"
                row["foreground"] = state != "other"
        if saw_frame:
            require(engine.layout is not None, f"Engine reported frames-off for port {port}")
        row["outcome"] = ("permission_prompt" if row["permission_prompt"]
                          else "not_foreground" if row["foreground"] is False
                          else "healthy_stable" if row["foreground"] and row["frames"] == "stable"
                          else row["frames"] or "no_frame")
    except ERRORS as error:
        row["errors"].append(error_message(error))
        row["outcome"] = stage + "_failed"
    finally:
        if attaching:
            row["closed"] = bool(attempt(
                row, "close display", lambda: detach(args, engine, guest, acknowledged)))
        if engine:
            attempt(row, "close sockets", engine.close)
        if installed_apk:
            row["removal"] = remove(args, row, since)
    if row["logcat"] and row["outcome"] in (
            "healthy_stable", "permission_prompt", "stable", "changing"):
        row["outcome"] = "crash_or_anr"
    return row


def markdown(records):
    totals = Counter(row["outcome"] for row in records)
    lines = ["# Compatibility results", "", "Outcome | Apps", "--- | ---:"]
    lines.extend(f"{key} | {totals[key]}" for key in sorted(totals))
    lines.append(f"Total apps | {len(records)}")
    timings = (("observe_s", "Observe s"), ("install_ms", "Install ms"), ("launch_ms", "Launch ms"),
               ("first_rgb_change_ms", "First RGB change ms"), ("frame_draw_ms", "Frame draw ms"),
               ("visible_since_ms", "Visible since ms"), ("displayed_ms", "Displayed ms"), ("draw_ms", "Draw ms"))
    header = ["Outcome", "App", "Size", *(name for _, name in timings),
              "Foreground", "Frames", "Last frame", "Removal", "Crashes or ANRs", "Errors"]
    align = ["---"] * 3 + ["---:"] * len(timings) + ["---"] * 4 + ["---:"] * 2
    lines.extend(["", " | ".join(header), " | ".join(align)])
    for row in sorted(records, key=lambda r: (r["outcome"], r["id"])):
        png = f"[PNG]({row['png']})" if row["png"] else None
        size = "x".join(map(str, row["size"])) if row.get("size") else None
        values = [row["outcome"], row["id"], size]
        values.extend(row.get(key) for key, _ in timings)
        events = row.get("logcat")
        values.extend([row.get("foreground"), row.get("frames"), png, row["removal"],
                       len(events) if events is not None else None, len(row["errors"])])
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
        for row in records:
            # Older reports counted the raw transition as first_change_ms.
            if "first_rgb_change_ms" not in row:
                row["first_rgb_change_ms"] = row.get("first_change_ms")
                row["first_change_ms"] = row.get("frame_draw_ms")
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
    if not pending:
        save(args.output, results)
        return
    guest = RunGuest(args.runtime, args.timeout)
    taken = displays(guest)
    ports = [p for p in range(1, 16) if p not in taken]
    workers = min(args.parallel, len(pending))
    require(len(ports) >= workers, f"Need {workers} free app ports, found {len(ports)}")

    if args.redo:
        # Remove old rows first so a normal resume retries interrupted apps.
        for app in pending:
            results.pop(app["id"], None)
        save(args.output, results)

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
    parser.add_argument("--observe", type=float, default=OBSERVE, metavar="SECONDS",
                        help="watch each launch for this long (default %(default)s seconds)")
    args = parser.parse_args(argv)
    if args.parallel < 1 or not 24 <= args.hz <= 240:
        parser.error("Use positive parallelism and 24 to 240 Hz")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Use a positive finite timeout")
    if not FINAL_WINDOW <= args.observe <= threading.TIMEOUT_MAX:
        parser.error(f"Use an observation period of {FINAL_WINDOW} to {int(threading.TIMEOUT_MAX)} seconds")
    try:
        run(args)
    except ERRORS as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
