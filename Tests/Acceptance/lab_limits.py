"""Measure the largest screens in one window and in fifteen, and press a link in a long text."""

from argparse import Namespace
from contextlib import contextmanager, ExitStack
import queue
import re
from statistics import median
import subprocess
import threading
import time
import uuid

from accessibility import session, watch
from lab_cases import fields, launch_command, named
from lab_watch import Watch
from launch import adb
from protocol import require

GUEST = "org.local.emulatte.guest"
KINDS = ("freshRead", "cachedRead", "viewsRead", "nodesSent", "heapKB", "budgetWait", "readGap")
WINDOWS = 15
SAMPLES = 10
TRACE = ("logcat", "-b", "main", "-v", "threadtime", "-s", "EmulatteLab:D", "EmulatteMeasure:I")
STAMP = r"[0-9]+-[0-9]+ [0-9:.]+\s+([0-9]+)\s+[0-9]+ "
COUNTER = re.compile(STAMP + rf"D EmulatteLab: ([0-9]+ (?:{'|'.join(KINDS)}) [0-9]+)")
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

    def record(self, event, **row):
        if event != "snapshot":
            return
        count = len(row["nodes"])
        self.snapshots += 1
        if self.min_nodes is None and not count and not row["truncated"]:
            self.startup_empty += 1
        elif self.min_nodes is None or count < self.min_nodes:
            self.min_nodes = count
        if row["truncated"]:
            self.cuts.append(dict(display=self.args.display, seq=row["seq"], nodes=count))

    def connect(self, stack):
        return watch(stack, self.guest, self.args.display, self.grant)


def spread(values):
    return dict(count=len(values), median=median(values), largest=max(values)) if values else None


def reads(log, displays):
    """The guest's own times, from the lab trace, for these displays only."""
    rows = re.findall(rf"(?m)^(\d+) ({'|'.join(KINDS)}) (\d+)$", log)
    return {kind: spread([int(value) for display, name, value in rows
                          if name == kind and int(display) in displays]) for kind in KINDS}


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


def exercise(args, guest, displays):
    heap, clicks, typing = [], [], []
    grant = str(uuid.uuid4())
    with ExitStack() as stack:
        session(stack, guest, grant, guest.call("a11y.status"))
        screens = [Screen(guest, args, grant, display) for display in displays]
        for screen in screens:
            stack.enter_context(screen.live(stack))
        first = screens[0]
        for screen in screens:
            screen.wait_for(lambda: named(screen.nodes, "Count 0") and fields(screen.nodes), "the views")
        for n in range(1, SAMPLES + 1):
            button = named(first.nodes, f"Count {n - 1}")
            clicks.append(wait_ms(first, lambda: first.command(dict(node=button, action="click")),
                                  lambda: named(first.nodes, f"Count {n}"), f"click {n}"))
            field, = fields(first.nodes)
            first.command(dict(node=field, action="focus"))
            first.wait_for(lambda: first.nodes.get(field, {}).get("focused"), "focus after click")
            typing.append(wait_ms(
                first, lambda: adb(args, "shell", "input", "-d", str(first.args.display), "text", "a"),
                lambda: first.nodes.get(field, {}).get("value") == "a" * n, f"key {n}"))
            heap.append(heap_in_use(adb(args, "shell", "dumpsys", "meminfo", GUEST)))
        for screen in screens:
            with screen.changed:
                if screen.error:
                    raise screen.error
    screens[0].wait_closed()
    return screens, heap, clicks, typing


def measure(cases, displays):
    for display in displays:
        output = adb(cases.args, *launch_command(display, "views", animated=True))
        require("Status: ok" in output, f"Could not start the views on display {display}")
    with measurement(cases.args) as counters:
        screens, heap, clicks, typing = exercise(cases.args, cases.lab.guest, displays)
    # All readers have joined. "cut" counts truncated final screens.
    # "cuts" lists every truncated frame, even if the next one was complete.
    sizes = [len(screen.nodes) for screen in screens]
    cut = sum(screen.cut for screen in screens)
    log = "\n".join(counters)
    summary = reads(log, displays)
    active = reads(log, displays[:1])
    if summary["heapKB"]:
        heap.append(summary["heapKB"]["largest"])
    cases.emit(event="limits", windows=len(displays), nodes=sizes, cut=cut,
               active=dict(display=displays[0], budgetWait=active["budgetWait"], readGap=active["readGap"]),
               snapshots=[screen.snapshots for screen in screens],
               startup_empty=[screen.startup_empty for screen in screens],
               min_nodes=[screen.min_nodes for screen in screens],
               cuts=[item for screen in screens for item in screen.cuts],
               heap_kb=max(heap), click_ms=spread(clicks), typing_ms=spread(typing),
               **summary)


def limits(cases):
    lab, args = cases.lab, cases.args
    long_link(cases)
    displays = [args.display]
    measure(cases, displays)
    with ExitStack() as stack:
        used = lab.screens()
        for port in [n for n in range(1, WINDOWS + 1) if n not in used]:
            displays.append(lab.panel(stack, port))
        require(len(displays) == WINDOWS, "Close all app windows first")
        measure(cases, displays)
