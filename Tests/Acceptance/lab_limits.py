"""Measure the largest screens in one window and in fifteen, and press a link in a long text."""

from argparse import Namespace
from concurrent.futures import ThreadPoolExecutor, TimeoutError as WorkerTimeout
from contextlib import contextmanager, ExitStack, suppress
import queue
import re
import secrets
import socket
from statistics import median
import subprocess
import threading
import time
import uuid

from accessibility import session, watch
from device_suite import displays as by_port
from lab_burst import type_burst
from lab_cases import FIELDS, fields, launch_command, named
from lab_watch import Watch
from lab_window import applied, fixture_editor
from launch import adb
from protocol import Guest, require, send_json

GUEST = "org.local.emulatte.guest"
KINDS = ("freshRead", "cachedRead", "viewsRead", "nodesSent", "heapKB", "budgetWait", "readGap",
         "clickDrain", "clickDisplaced")
PROFILE_FIELDS = ("root", "child", "hint", "parcel", "tree", "json", "entryClear", "readClear")
WINDOWS = 15
SAMPLES = 10
TRACE = ("logcat", "-b", "main", "-v", "threadtime", "-s", "EmulatteLab:D", "EmulatteMeasure:I")
STAMP = r"[0-9]+-[0-9]+ [0-9:.]+\s+([0-9]+)\s+[0-9]+ "
PROFILE = r"([0-9]+) readProfileNs" + r" ([0-9]{1,19})" * len(PROFILE_FIELDS)
COUNTER = re.compile(STAMP + rf"D EmulatteLab: ([0-9]+ (?:{'|'.join(KINDS)}) [0-9]+|{PROFILE})")
MARK = re.compile(STAMP + r"I EmulatteMeasure: ([0-9a-f]{32})")


def open_trace(args):
    return subprocess.Popen(["adb", "-s", args.adb, *TRACE], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, text=True, errors="replace")


@contextmanager
def measurement(args):
    """Read live so a long run can outlast the log. Keep only this service's counters."""
    pid = adb(args, "shell", "pidof", GUEST)
    require(re.fullmatch(r"[1-9][0-9]*", pid), "Expected one guest service process")
    start, end = uuid.uuid4().hex, uuid.uuid4().hex
    seen = queue.SimpleQueue()
    rows = []

    def collect():
        active = False
        try:
            for line in stream.stdout:
                line = line.rstrip("\r\n")
                marker = MARK.fullmatch(line)
                if marker and marker[2] == (end if active else start):
                    seen.put(marker[2])
                    if active:
                        return
                    active = True
                elif active:
                    row = COUNTER.fullmatch(line)
                    if row and row[1] == pid:
                        rows.append(row[2])
        finally:
            seen.put(None)

    def mark(token):
        adb(args, "shell", "log", "-p", "i", "-t", "EmulatteMeasure", token)
        try:
            require(seen.get(timeout=args.timeout) == token, "Logcat closed before the measurement finished")
        except queue.Empty:
            raise TimeoutError("Missing measurement marker in logcat") from None

    stream = open_trace(args)
    reader = threading.Thread(target=collect)
    try:
        reader.start()
        mark(start)
        yield rows
        mark(end)
        require(adb(args, "shell", "pidof", GUEST) == pid, "The guest service restarted during measurement")
    finally:
        stream.terminate()
        stream.wait()
        if reader.ident is not None:
            reader.join()
        stream.stdout.close()


class Screen(Watch):
    """One of several watches that share a grant. Keeps no text from the screen."""

    def __init__(self, guest, args, grant, display):
        options = Namespace(**vars(args))
        # Fifteen large screens can take longer to read than one normal request.
        options.command, options.once, options.display = "watch", False, display
        options.timeout = max(60, args.timeout)
        super().__init__(guest, options, self.record)
        self.grant = grant
        self.snapshots = 0
        self.startup_empty = 0
        self.min_nodes = None
        self.cuts = []
        self.tick = self.tick_ns = 0
        self.observe_focus = None

    def record(self, event, **row):
        if getattr(self.args, "burst", None):
            require(event != "locked", "Android locked during the typing run")
            require(not row.get("truncated"), "Truncated snapshot during the typing run")
        if event != "snapshot":
            return
        if self.observe_focus is not None:
            self.observe_focus()
        count = len(row["nodes"])
        self.snapshots += 1
        if self.min_nodes is None and not count and not row["truncated"]:
            self.startup_empty += 1
        elif self.min_nodes is None or count < self.min_nodes:
            self.min_nodes = count
        if row["truncated"]:
            self.cuts.append(dict(display=self.args.display, seq=row["seq"], nodes=count))
        elif getattr(self.args, "case", None) == "mac-commit":
            for node in row["nodes"]:
                if node["role"] != "text":
                    continue
                match = re.fullmatch(r"Lab line ([0-9]+)", node.get("value", ""))
                if match:
                    tick = int(match[1])
                    if tick > self.tick:
                        self.tick, self.tick_ns = tick, self.snapshot_ns
                    break

    def connect(self, stack):
        return watch(stack, self.guest, self.args.display, self.grant)


def spread(values):
    return dict(count=len(values), median=median(values), largest=max(values)) if values else None


def reads(log, displays):
    """The guest's own times, from the lab trace, for these displays only."""
    rows = re.findall(rf"(?m)^(\d+) ({'|'.join(KINDS)}) (\d+)$", log)
    return {kind: spread([int(value) for display, name, value in rows
                          if name == kind and int(display) in displays]) for kind in KINDS}


def read_profiles(log, displays):
    """Group complete profiles by display. Each phase time is a nonnegative Java long."""
    samples = {str(display): [] for display in displays}
    for display, *times in re.findall(rf"(?m)^{PROFILE}$", log):
        values = tuple(map(int, times))
        if display in samples and max(values) < 2**63:
            samples[display].append(values)
    reports = []
    for display, rows in samples.items():
        if rows:
            report = dict(display=int(display), count=len(rows))
            for name, values in zip(PROFILE_FIELDS, zip(*rows)):
                report[name] = dict(median=median(values), largest=max(values))
            reports.append(report)
    return reports


def heap_in_use(dump):
    """Dalvik heap in KB. The last three numbers are its size, what is in use and what is free."""
    row = re.search(r"(?m)^\s*Dalvik Heap((?:\s+\d+)+)\s*$", dump)
    require(row and len(row[1].split()) >= 3, "No Dalvik heap in dumpsys meminfo")
    return int(row[1].split()[-2])


def wait_ms(screen, act, predicate, expected):
    start = time.monotonic()
    act()
    screen.wait_for(predicate, expected)
    return round((time.monotonic() - start) * 1000)


def focus_ms(screen, field, n):
    """Ask for keyboard focus even if Android already shows it on this display."""
    observed = None
    burst = getattr(screen.args, "burst", None)

    def focused():
        nonlocal observed
        require(not screen.locks, "Android locked during focus")
        node = screen.nodes.get(field, {})
        if (node.get("role") != role or node.get("password") or node.get("truncated")
                or node.get("value", "") != "a" * (n - 1) or (screen.args.case == "mac-commit" and screen.cut)):
            require(not burst, "The lab field changed during focus")
            return False
        if screen.focus != field or not node.get("focused"):
            require(not burst or (not already and observed is None), "The lab field lost focus")
            return False
        if already:
            return True  # The guest can suppress an unchanged frame.
        if screen.seq <= before or screen.snapshot_ns <= start:
            return False
        if observed is None:
            observed = screen.snapshot_ns
        return True

    with screen.changed:
        node = screen.nodes.get(field, {})
        role = node.get("role")
        require(role in FIELDS and not node.get("password") and not node.get("truncated")
                and node.get("value", "") == "a" * (n - 1) and not screen.locks,
                "Unexpected lab field before focus")
        already = screen.focus == field and node.get("focused")
        before = screen.seq
        start = time.monotonic_ns()
        # The action reply can lag behind several animation frames.
        screen.observe_focus = focused
    try:
        screen.command(dict(node=field, action="focus"))
        with screen.changed:
            screen.wait_for(focused, "focus after click")
            if observed is not None:
                return round((observed - start) / 1_000_000)
    finally:
        with screen.changed:
            screen.observe_focus = None


def commit_ms(screen, field, n):
    """Time the verified text and the matching reply from the same send."""
    def value():
        node = screen.nodes.get(field, {})
        require(screen.focus == field and node.get("focused") and node.get("role") in FIELDS
                and not node.get("password") and not node.get("truncated") and not screen.locks,
                "Lost the focused lab field")
        return node.get("value", "")

    def read_reply():
        start = sent.get()
        if start is None:  # The send failed.
            return
        # Read in parallel but leave the full reply timeout after the screen wait.
        applied(sock, stream, n, args.display, args.timeout + screen.guest.timeout, same_editor=True)
        return round((time.monotonic_ns() - start) / 1_000_000)

    def stop_reader():
        if not reply.done():
            with suppress(OSError):
                sock.shutdown(socket.SHUT_RDWR)

    # Each click can change the editor. Check the current one before starting the clock.
    with ExitStack() as stack:
        args = screen.args
        sock, stream = fixture_editor(stack, screen.guest, args.port, args.display)
        worker = stack.enter_context(ThreadPoolExecutor())
        sent = queue.SimpleQueue()
        stack.callback(sent.put, None)
        with screen.changed:
            if screen.error:
                raise screen.error
            require(not screen.cut and value() == "a" * (n - 1), "Unexpected field before commit")
            reply = worker.submit(read_reply)
            stack.callback(stop_reader)
            before = screen.seq
            start = time.monotonic_ns()
            send_json(sock, "commit", seq=n, text="a")
            sent.put(start)
            # Android also acknowledges dropped operations. Require the text independently.
            screen.wait_for(lambda: screen.seq > before and screen.snapshot_ns > start
                            and not screen.cut and value() == "a" * n, f"commit {n}")
            elapsed = round((time.monotonic_ns() - start) / 1_000_000)
        try:
            return elapsed, reply.result(timeout=screen.guest.timeout)
        except WorkerTimeout as error:
            raise TimeoutError(f"Waiting for applied {n}") from error


def long_link(cases):
    cases.launch("long-text")
    with cases.live() as live:
        def text():
            return next((n for n in live.nodes.values() if n.get("links")), None)

        live.wait_for(text, "a link in the long text")
        with live.changed:
            node = text()
            link, = node["links"]
            label = node["value"].encode("utf-16-le")[link["start"] * 2:link["end"] * 2]
        require(label.decode("utf-16-le") == "Terms", "The link moved to other words")
        cases.emit(event="long-link", length=len(node["value"]), start=link["start"], end=link["end"])
        live.command(dict(node=node["id"], action=dict(id=link["action"])))
        live.wait_for(lambda: any(n.get("value") == "Opened terms" for n in live.nodes.values()),
                      "the opened link")
        cases.emit(event="long-link-opened")


@contextmanager
def live_screens(args, guest, displays):
    grant = str(uuid.uuid4())
    screens = [Screen(guest, args, grant, display) for display in displays]
    if args.burst:
        ports = {d["id"]: port for port, d in by_port(guest.call("displays")).items() if port}
        require(set(displays) == ports.keys() and ports[args.display] == args.port,
                "The lab panels changed before typing")
        if args.burst == "window":
            for screen in screens:
                port = ports[screen.args.display]
                screen.guest = Guest(args.runtime, args.timeout, window_port=port)
    try:
        with ExitStack() as stack:
            session(stack, guest, grant, guest.call("a11y.status"))
            for screen in screens:
                stack.enter_context(screen.live(stack))
            yield screens
    except BaseException:
        with suppress(Exception):
            screens[0].wait_closed()
        raise
    else:
        screens[0].wait_closed()


def exercise(args, guest, displays):
    heap, clicks, focuses, typing = [], [], [], []
    with live_screens(args, guest, displays) as screens:
        first = screens[0]
        for screen in screens:
            screen.wait_for(lambda: named(screen.nodes, "Count 0") and fields(screen.nodes), "the views")
        mac = args.case == "mac-commit"
        if mac:
            with first.changed:
                selected, = fields(first.nodes)
                role = first.nodes[selected]["role"]
            replies = []
            since = time.monotonic_ns()
        trials = 1 if args.burst else SAMPLES
        for n in range(1, trials + 1):
            button = named(first.nodes, f"Count {n - 1}")
            clicks.append(wait_ms(first, lambda: first.command(dict(node=button, action="click")),
                                  lambda: named(first.nodes, f"Count {n}"), f"click {n}"))
            field, = fields(first.nodes)
            if mac:
                require(field == selected, "The lab field changed after the click")
            focus = focus_ms(first, field, n)
            if focus is not None:
                focuses.append(focus)
            if args.burst:
                gaps, replies, final, frames = type_burst(first, field, role)
            elif mac:
                elapsed, received = commit_ms(first, field, n)
                typing.append(elapsed)
                replies.append(received)
            else:
                typing.append(wait_ms(
                    first, lambda: adb(args, "shell", "input", "-d", str(first.args.display), "text", "a"),
                    lambda: first.nodes.get(field, {}).get("value") == "a" * n, f"key {n}"))
            heap.append(heap_in_use(adb(args, "shell", "dumpsys", "meminfo", GUEST)))
            if args.burst:
                # A short burst can fit in the fixture's one-second pause.
                for screen in screens:
                    screen.wait_for(lambda: screen.tick_ns > since, "animation progress")
            elif n == SAMPLES or (mac and n == SAMPLES // 2):
                # Check each half of the run independently of unchanged reads.
                for screen in screens:
                    with screen.changed:
                        if screen.error:
                            raise screen.error
                        if mac:
                            require(screen.tick_ns > since,
                                    f"No animation progress on display {screen.args.display} by sample {n}")
                since = time.monotonic_ns()
    timings = dict(click_ms=spread(clicks), focus_ms=spread(focuses),
                   already_focused=len(clicks) - len(focuses))
    if args.burst:
        timings.update(listener=5702 if first.guest.window_port is not None else 5701, port=args.port,
                       send_gap_ms=spread(gaps), first_applied_ms=replies[0],
                       subsequent_applied_ms=spread(replies[1:]), final_snapshot_ms=final)
        if frames is not None:
            timings["frameTimes"] = frames
    elif mac:
        timings.update(commit_ms=spread(typing), applied_ms=spread(replies))
    else:
        timings["typing_ms"] = spread(typing)
    return screens, heap, timings


def measure(cases, displays):
    args = Namespace(**vars(cases.args))
    mac = args.case == "mac-commit"
    layout = args.view_layout
    args.typing_token = 1 + secrets.randbelow(0xffffff) if args.frame_times else None
    # Launch the typing panel last so Android directs the input method to it.
    for display in reversed(displays) if mac else displays:
        token = args.typing_token if display == args.display else None
        output = adb(args, *launch_command(display, "views", animated=True, layout=layout, typing_token=token))
        require("Status: ok" in output, f"Could not start the views on display {display}")
    with measurement(args) as counters:
        screens, heap, timings = exercise(args, cases.lab.guest, displays)
    # All readers have joined. "cut" counts truncated final screens.
    # "cuts" lists every truncated frame, even if the next one was complete.
    sizes = [len(screen.nodes) for screen in screens]
    cut = sum(screen.cut for screen in screens)
    log = "\n".join(counters)
    summary = reads(log, displays)
    if layout:
        # An older lab APK silently ignores the intent extra. Verify every display.
        def on_each_display(counter, value):
            seen = re.findall(rf"(?m)^(\d+) {counter} {value}$", log)
            return set(map(int, seen)).issuperset(displays)

        count = {"grouped": 2455, "mixed": 2453, "nested": 2155}[layout]
        require(on_each_display("viewsRead", count),
                f"Expected {count:,} views on each display with --{layout}-views")
        if layout == "nested":
            require(on_each_display("nodesSent", 1604),
                    "Expected 1,604 snapshot nodes on each display with --nested-views")
        summary[layout + "Views"] = True
    active = reads(log, displays[:1])
    profiles = read_profiles(log, displays)
    if profiles:
        summary["readProfileNs"] = profiles
    if summary["heapKB"]:
        heap.append(summary["heapKB"]["largest"])
    cases.emit(event=cases.args.case, windows=len(displays), nodes=sizes, cut=cut,
               active=dict(display=displays[0], budgetWait=active["budgetWait"], readGap=active["readGap"]),
               snapshots=[screen.snapshots for screen in screens],
               startup_empty=[screen.startup_empty for screen in screens],
               min_nodes=[screen.min_nodes for screen in screens],
               cuts=[item for screen in screens for item in screen.cuts],
               heap_kb=max(heap), **timings, **summary)


def limits(cases):
    lab, args = cases.lab, cases.args
    if args.case == "limits":
        long_link(cases)
    displays = [args.display]
    measure(cases, displays)
    with ExitStack() as stack:
        used = lab.screens()
        for port in [n for n in range(1, WINDOWS + 1) if n not in used]:
            displays.append(lab.panel(stack, port))
        require(len(displays) == WINDOWS, "Close all app windows first")
        measure(cases, displays)
