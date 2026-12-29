"""Run synthetic accessibility cases on an already verified development guest."""

from argparse import Namespace
from contextlib import ExitStack, contextmanager, suppress
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import subprocess
import threading
import time
import uuid

from accessibility import session, watch as open_watch
from device_common import SERVICE
from lab_timing import events, since
from lab_watch import Watch
from launch import adb
from protocol import require

PACKAGE = "org.local.emulatte.lab"
CASES = ("fields", "timing", "forms", "revealed", "lists", "nested", "lock")
FIELDS = ("textField", "textArea")


def fixture_trace(args, kind):
    # Read only the built-in fixture's fixed step names from this display.
    try:
        lines = adb(args, "logcat", "-d", "-v", "raw", "-s", "EmulatteLab:D")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return []
    trace = []
    for line in lines.splitlines():
        if trace and re.fullmatch(rf"{args.display} uncached [0-9]+", line):
            trace.append("uncached")
        match = re.fullmatch(r"(\d+) fixture (compose|nested|click|hidden|revealed|inner|outer)", line)
        if match and int(match[1]) == args.display:
            if match[2] in ("compose", "nested"):
                trace = [match[2]] if match[2] == kind else []
            elif trace:
                trace.append(match[2])
    return trace


def compose_trace(args):
    lines = adb(args, "logcat", "-d", "-v", "raw", "-s", "EmulatteLab:D")
    pattern = (rf"(?m)^{args.display} mask (\d+) (\d+) "
               r"(signal|saved|remembered|carried|overflow|none) "
               r"(exact|ambiguous|fallback|none) ([01])$")
    windows = [int(w) for w in re.findall(rf"(?m)^{args.display} window (\d+)$", lines)]
    masks = [dict(seq=int(seq), node=int(node), source=source, editor=editor, focused=focus == "1")
             for seq, node, source, editor, focus in re.findall(pattern, lines)]
    return windows, masks


def identities(args):
    lines = adb(args, "logcat", "-d", "-v", "raw", "-s", "EmulatteLab:D")
    pattern = rf"(?m)^{args.display} identity (\d+) (\d+) (\d+) (-?\d+) (-?\d+) (-?\d+)$"
    return [tuple(map(int, row)) for row in re.findall(pattern, lines)]


def identity(args, start, seq, target):
    rows = identities(args)
    require(rows[:len(start)] == start, "Restart trace rotated or was cleared")
    matches = [row[2:] for row in rows[len(start):] if row[:2] == (seq, target)]
    require(len(matches) == 1, "Missing or ambiguous restart numbers. Check the lab bundle.")
    return dict(zip(("pid", "task", "root", "view"), matches[0]))


class BrowserUnavailable(Exception):
    """The browser never fetched the page, for example during first-run setup."""


def named(nodes, title):
    """Return the clickable ancestor when Android splits a control and its text."""
    for node in nodes.values():
        if title in (node.get("label"), node.get("value")):
            current = node
            visited = set()
            while current and "click" not in current.get("actions", []):
                require(current["id"] not in visited, "Cycle in accessibility tree")
                visited.add(current["id"])
                current = next((n for n in nodes.values() if current["id"] in n["children"]), None)
            return (current or node)["id"]
    return None


def fields(nodes, browser=False):
    # A browser can also expose its address bar. Only count editors inside the page.
    if browser:
        pages = [n for n in nodes.values() if n["role"] == "web"]
        if not pages:
            return []
        inside = set()
        while pages:
            node = pages.pop()
            if node["id"] not in inside:
                inside.add(node["id"])
                pages.extend(nodes[i] for i in node["children"])
        nodes = {i: nodes[i] for i in inside}
    return [n["id"] for n in sorted(nodes.values(), key=lambda n: n["bounds"][1])
            if n["role"] in FIELDS]


@contextmanager
def browser_page(args):
    page = (Path(__file__).resolve().parents[1] / "Lab/src/main/assets/lab.html").read_bytes()
    path = "/" + uuid.uuid4().hex
    loaded = threading.Event()

    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != path:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(page)))
            self.end_headers()
            self.wfile.write(page)
            loaded.set()

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Page) as server:
        port = adb(args, "reverse", "tcp:0", f"tcp:{server.server_port}")
        require(port.isdigit(), "adb reverse did not allocate a port")
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            url = f"http://127.0.0.1:{port}{path}"
            handlers = adb(args, "shell", "cmd", "package", "query-activities", "--brief",
                           "--components", "-a", "android.intent.action.VIEW", "-d", url)
            packages = {line.split("/")[0] for line in handlers.splitlines() if "/" in line}
            browser = next((p for p in ("com.android.chrome", "org.chromium.chrome",
                           "org.chromium.webview_shell", "com.android.webview.shell",
                           "com.android.browser") if p in packages), None)
            yield browser, url, loaded
        finally:
            server.shutdown()
            worker.join()
            adb(args, "reverse", "--remove", "tcp:" + port)


def launch_command(display, kind, revealed=False, animated=False, signup=False, form=0, page=None,
                   *, layout=None, typing_token=None):
    command = ["shell", "am", "start", "-W", "--display", str(display),
               "-f", "0x10008000"]
    if kind in ("restart", "views"):
        # Isolate each collision from marks in earlier tasks, and give each display its own.
        command[-1] = "0x18000000"
    if kind == "fresh":
        command[-1] = "0x10000000"  # A normal launch after removal from recent apps.
    if kind == "browser":
        browser, url = page
        flags = f"form-{revealed}-{animated}-{signup}-{form}".lower()
        command += ["-a", "android.intent.action.VIEW", "-p", browser, "-d", url + "#" + flags]
    else:
        command += ["-n", PACKAGE + "/.LabActivity", "--es", "case", kind,
                    "--ez", "revealed", str(revealed).lower(), "--ez", "animated",
                    str(animated).lower(), "--ez", "signup", str(signup).lower(),
                    "--ei", "form", str(form)]
        if typing_token is not None:
            command += ["--ei", "typingToken", str(typing_token)]
        if layout:
            extra = {"grouped": "grouped", "mixed": "mixedViews", "nested": "nestedViews"}[layout]
            command += ["--ez", extra, "true"]
    return command


def form_cases():
    for number in range(1, 51):
        yield number, ("native", "compose", "web")[(number - 1) % 3], number > 25


class Cases:
    def __init__(self, lab, args, emit):
        self.lab, self.args, self.emit = lab, args, emit
        self.browser = None
        self.context = {}
        self.totals = {"one-second": [0, 0], "end": [0, 0]}

    def record(self, **row):
        # Never save unrelated app text, notification bodies or editor dumps.
        event = row["event"]
        if event == "snapshot":
            if row["seq"] == 1:
                self.emit(**self.context, event="first-snapshot", focus=row["focus"],
                          fields=[dict(id=n["id"], masked=bool(n.get("password")))
                                  for n in row["nodes"] if n["role"] in FIELDS],
                          focused=[n["id"] for n in row["nodes"] if n.get("focused")])
            if "LabOnly729" in json.dumps(row):
                exposed = [n["id"] for n in row["nodes"] if "LabOnly729" in json.dumps(n)]
                self.emit(**self.context, event="clear-text", seq=row["seq"], nodes=exposed)
            return
        if event == "timeout" and self.context.get("fixture") in ("compose", "nested"):
            row["fixture_steps"] = fixture_trace(self.args, self.context["fixture"])
        if event == "sample":
            node = row.pop("node")
            row.update(node=node["id"], masked=bool(node.get("password")),
                       exposed="LabOnly729" in json.dumps(node))
        if event == "form":
            total = self.totals[row["phase"]]
            total[0] += row["masked"]
            total[1] += row["fields"]
        if event != "action":
            self.emit(**self.context, **row)

    @contextmanager
    def live(self):
        options = Namespace(**vars(self.args))
        options.command, options.once = "field", False
        options.fixture = True
        watch = Watch(self.lab.guest, options, self.record)
        try:
            with ExitStack() as stack:
                trace = self.context.get("fixture") == "compose" and self.context.get("revealed")
                if trace:
                    before, prior_masks = compose_trace(options)
                with watch.live(stack):
                    if trace:
                        windows, _ = compose_trace(options)
                        require(windows[:len(before)] == before, "Window trace rotated or was cleared")
                        self.record(event="registration", windows=windows[len(before):])
                    yield watch
                if trace:
                    _, rows = compose_trace(options)
                    require(rows[:len(prior_masks)] == prior_masks, "Mask trace rotated or was cleared")
                    for row in rows[len(prior_masks):]:
                        self.record(event="mask", **row)
        except BaseException:
            # A dead guest can also fail the cleanup query. Keep the case error.
            with suppress(Exception):
                watch.wait_closed()
            raise
        else:
            watch.wait_closed()

    def launch(self, kind, revealed=False, animated=False, signup=False, form=0):
        self.context = dict(fixture=kind, revealed=revealed, animated=animated, form=form)
        if kind == "browser":
            loaded = self.browser[2]
            loaded.clear()
        command = launch_command(self.args.display, kind, revealed, animated, signup, form,
                                 self.browser[:2] if kind == "browser" else None)
        output = adb(self.args, *command)
        require("Status: ok" in output, f"Could not start {kind} on the test display")
        if kind == "browser" and not loaded.wait(self.args.timeout):
            raise BrowserUnavailable("Browser launch succeeded but no lab page request completed")
        if revealed:
            # Give the newly launched app a chance to focus its already revealed editor.
            time.sleep(0.5)

    def form(self, watch, count=2, title=None):
        browser = self.context["fixture"] == "browser"
        watch.wait_for(lambda: len(fields(watch.nodes, browser)) == count
                       and (not title or named(watch.nodes, title)),
                       f"{count} fields in {title or self.context['fixture']}")
        with watch.changed:
            return fields(watch.nodes, browser)

    def toggle(self, watch, title):
        watch.wait_for(lambda: named(watch.nodes, title), f"{title} button before click")
        with watch.changed:
            target = named(watch.nodes, title)
            self.record(event="toggle", title=title, node=target, seq=watch.seq)
        watch.command(dict(node=target, action="click"))
        expected = "Reveal" if title == "Hide" else "Hide"
        watch.wait_for(lambda: named(watch.nodes, expected), f"{expected} after {title}")

    def inspect(self, kind, revealed=False, animated=False):
        self.launch(kind, revealed, animated)
        reconnect = kind == "nested" or (kind == "compose" and revealed)
        if reconnect:
            self.context["watch"] = "initial"
        with self.live() as watch:
            password, ordinary = self.form(watch)
            self.record(event="initial", focus=watch.focus, password=password,
                        focused=[i for i, n in watch.nodes.items() if n.get("focused")])
            if not revealed:
                watch.timing.focus(password)
                watch.sample("hidden-focused", password, ordinary)
                watch.timing.focus(ordinary)
                watch.sample("hidden-unfocused", password, ordinary)
                self.toggle(watch, "Reveal")
                password, ordinary = self.form(watch)
            self.check_revealed(watch, password, ordinary, hide=not reconnect)
        if reconnect:
            self.context["watch"] = "reconnect"
            with self.live() as fresh:
                password, ordinary = self.form(fresh)
                with fresh.changed:
                    self.record(event="reconnect", seq=fresh.seq, focus=fresh.focus,
                                masked=bool(fresh.nodes[password].get("password")),
                                ordinary_masked=bool(fresh.nodes[ordinary].get("password")))
                if kind == "compose":
                    fresh.sample("revealed-unfocused", password, ordinary)
                self.check_revealed(fresh, password, ordinary, hide=kind != "nested")

    def check_revealed(self, watch, password, ordinary, hide):
        watch.timing.focus(password)
        watch.sample("revealed-focused", password, ordinary)
        watch.timing.focus(ordinary)
        watch.sample("revealed-unfocused", password, ordinary)
        if hide:
            self.toggle(watch, "Hide")
            password, ordinary = self.form(watch)
            watch.sample("hidden-again", password, ordinary)

    def restart(self, reconnect):
        # Start with a fresh view counter. Compare Android numbers, never wire IDs across watches.
        adb(self.args, "shell", "am", "force-stop", PACKAGE)
        self.launch("restart")
        self.context["reconnect"] = reconnect
        start = identities(self.args)
        with self.live() as watch:
            watch.wait_for(lambda: named(watch.nodes, "Sign in")
                           and any(n.get("password") for n in watch.nodes.values()),
                           "synthetic sign-in password")
            with watch.changed:
                password, = [n["id"] for n in watch.nodes.values() if n.get("password")]
                seq = watch.seq
                sign_in = named(watch.nodes, "Sign in")
            before = identity(self.args, start, seq, password)
            watch.command(dict(node=sign_in, action="click"))
            watch.wait_for(lambda: named(watch.nodes, "Reopen"), "cover in another process")
            # am kill affects background processes only. The old activity may still be stopping.
            deadline = time.monotonic() + self.args.timeout
            while True:
                adb(self.args, "shell", "am", "kill", "--user", "0", PACKAGE)
                if not adb(self.args, "shell", "pidof", PACKAGE, "||", "true"):
                    break
                if time.monotonic() >= deadline:
                    raise TimeoutError("Waiting for sign-in process to stop, last still running")
                time.sleep(0.1)
            if not reconnect:
                self.reopen(watch, before, reconnect)
                return
        with self.live() as watch:
            watch.wait_for(lambda: named(watch.nodes, "Reopen"), "cover after reconnect")
            self.reopen(watch, before, reconnect)

    def reopen(self, watch, before, reconnect):
        start = identities(self.args)
        watch.command(dict(node=named(watch.nodes, "Reopen"), action="click"))
        after, masked, readable = self.restored(watch, start, before, "process-restart")
        require(before["pid"] != after["pid"], "Sign-in process did not change")
        require(before["task"] == after["task"] and before["task"] >= 0,
                "numbers differ, nothing proven")
        if reconnect:
            require(masked and not readable, "No stale mark to test after reconnect")
        else:
            require(not masked and readable, "Reopened task lost an ordinary label")
        watch.command(dict(node=named(watch.nodes, "Restored"), action="click"))
        watch.wait_for(lambda: not named(watch.nodes, "Restored"), "removal from recent apps")
        if not reconnect:
            return
        # Reset the view counter so that only the task number distinguishes the new label.
        adb(self.args, "shell", "am", "force-stop", PACKAGE)
        start = identities(self.args)
        self.launch("fresh")
        fresh, masked, readable = self.restored(watch, start, after, "fresh-task")
        require(fresh["task"] >= 0 and fresh["task"] != after["task"], "Reopened in the same task")
        require(not masked and readable, "Fresh task did not recover the label")

    def restored(self, watch, start, before, event):
        watch.wait_for(lambda: named(watch.nodes, "Restored"), "restored fixture")
        with watch.changed:
            seq = watch.seq
            masked = [n["id"] for n in watch.nodes.values() if n.get("password")]
            target = named(watch.nodes, "Send")
            readable = bool(target)
            if not readable:
                require(len(masked) == 1, "Expected Send or one masked control")
                target, = masked
        after = identity(self.args, start, seq, target)
        self.record(event=event, before=before, after=after, masked=masked, readable=readable)
        require(before["root"] == after["root"] and before["view"] == after["view"],
                "numbers differ, nothing proven")
        return after, masked, readable

    def timing(self):
        self.launch("native")
        with self.live() as watch:
            password, ordinary = self.form(watch)
            watch.command(dict(measure="focus", password=password, next=ordinary,
                               button=named(watch.nodes, "Continue")))
            watch.timing.focus(ordinary)
            watch.command(dict(measure="begin"))
            adb(self.args, "shell", "input", "-d", str(self.args.display), "text", "abcdefghij")
            time.sleep(0.5)
            watch.command(dict(measure="end", keys=10))

    def forms(self):
        self.launch("blank")
        with self.live() as watch:
            for number, kind, signup in form_cases():
                self.launch(kind, signup=signup, form=number)
                password, *ordinary = self.form(watch, 3 if signup else 2, f"Lab {kind} {number}")
                watch.command(dict(measure="form", password=password, next=ordinary[0],
                                   ordinary=ordinary))
                self.toggle(watch, "Reveal")
                self.toggle(watch, "Hide")
                if signup:
                    watch.timing.focus(ordinary[-1])
                watch.command(dict(measure="form-end"))
        for phase, (masked, total) in self.totals.items():
            self.emit(event="forms", phase=phase, masked=masked, fields=total, forms=50)

    def panel_fields(self, watch):
        self.context = dict(fixture="native")
        password, ordinary = self.form(watch, title="Lab native 0")

        def sample(target=None):
            with watch.changed:
                if watch.error:
                    raise watch.error
                nodes = watch.nodes
                require(not watch.cut and not watch.locks and fields(nodes) == [password, ordinary]
                        and named(nodes, "Lab native 0") and named(nodes, "Reveal"),
                        "Expected the same complete native form")
                secret, plain = nodes[password], nodes[ordinary]
                require(not secret.get("truncated") and not plain.get("truncated")
                        and secret["bounds"][1] < plain["bounds"][1], "Ambiguous fixture fields")
                if target is not None:
                    focused = [n["id"] for n in (secret, plain) if n.get("focused")]
                    require(watch.focus == target and focused == [target], "Ambiguous field focus")
                # validate_snapshot already rejects non-bullets on a password node.
                require(secret.get("password") is True and secret.get("value"),
                        "Synthetic password lost its mask")
                masked = bool(plain.get("password"))
                readable = plain.get("value") == "user0@example.test"
                require(masked or readable, "Expected the fixture's ordinary field")
                return dict(seq=watch.seq, focus=watch.focus, password_masked=True,
                            ordinary_masked=masked, ordinary_readable=readable)

        initial = sample()
        watch.timing.focus(password)
        sample(password)
        watch.timing.focus(ordinary, settle=1)
        return dict(password=password, ordinary=ordinary,
                    initial_ordinary_masked=initial["ordinary_masked"], **sample(ordinary))

    def lists(self):
        for kind in ("compose-list", "web-list"):
            self.launch("blank")
            with self.live() as watch:
                watch.wait_for(lambda: named(watch.nodes, "Lab ready"), "blank fixture")
                self.context = dict(fixture=kind)
                watch.command(dict(measure="marks"))
                self.launch(kind)
                for first in range(1, 1001, 5):
                    watch.wait_for(lambda: named(watch.nodes, f"Lab rows {first}")
                                   and len(fields(watch.nodes)) >= 5, f"five rows starting at {first}")
                    if first < 996:
                        watch.command(dict(node=named(watch.nodes, "Next rows"), action="click"))
                time.sleep(0.5)
                watch.command(dict(measure="marks"))

    def run(self, selected):
        if selected == "fields":
            for kind in ("native", "compose", "web"):
                self.inspect(kind)
        elif selected == "revealed":
            for kind in ("native", "compose", "web"):
                if kind == "compose":
                    adb(self.args, "shell", "setprop", "log.tag.EmulatteLab", "VERBOSE")
                try:
                    for animated in (False, True):
                        self.inspect(kind, True, animated)
                finally:
                    if kind == "compose":
                        adb(self.args, "shell", "setprop", "log.tag.EmulatteLab", "DEBUG")
            self.restart(False)
            self.restart(True)
            self.run("browser")
        elif selected == "browser":
            with browser_page(self.args) as self.browser:
                self.emit(event="browser", package=self.browser[0])
                if self.browser[0]:
                    try:
                        self.inspect("browser")
                        for animated in (False, True):
                            self.inspect("browser", True, animated)
                    except BrowserUnavailable as error:
                        self.emit(event="unavailable", fixture="browser", reason=str(error))
                else:
                    self.emit(event="unavailable", fixture="browser", reason="no supported browser")
        elif selected == "nested":
            self.inspect("nested")
        elif selected == "forms":
            self.forms()
        elif selected == "timing":
            self.timing()
        elif selected == "lists":
            self.lists()


class PanelWatch(Watch):
    """Only the manager owns the accessibility session. Each panel gets its own reader."""

    def __init__(self, cases, grant):
        options = Namespace(command="watch", once=False, timeout=cases.args.timeout)
        super().__init__(cases.lab.guest, options, cases.record)
        self.grant = grant

    def connect(self, stack):
        return open_watch(stack, self.guest, self.args.display, self.grant)


def panel_reopen(lab, args, emit, port):
    def check(event, **row):
        # Cases.record checks every snapshot, including frames before the form settles.
        require(event != "clear-text", "Synthetic password reached the accessibility stream")
        require(event != "locked", "Android locked during the panel check")

    cases = Cases(lab, args, check)
    previous = processes = None
    masked = False
    grant = str(uuid.uuid4())
    with ExitStack() as cleanup, ExitStack() as manager:
        session(manager, lab.guest, grant, lab.guest.call("a11y.status"))
        for reopened in (False, True):
            watch = PanelWatch(cases, grant)
            if not reopened:
                cleanup.callback(watch.wait_closed)
            with ExitStack() as panel:
                display = lab.panel(panel, port, report=False)
                require(display > 0 and display != previous, "Invalid or reused app display ID")
                previous = display
                watch.args.display = display
                # The normal launcher opens the native form. The fixture launch flags clear the task.
                lab.guest.launch(display=display, package=PACKAGE, activity=PACKAGE + ".LabActivity")
                with watch.live(panel):
                    observed = cases.panel_fields(watch)
                app = adb(args, "shell", "pidof", PACKAGE, "||", "true")
                guest = adb(args, "shell", "pidof", SERVICE)
                require(all(re.fullmatch(r"[1-9][0-9]*", pid) for pid in (app, guest)),
                        "Expected one fixture process and one guest service process")
                require(not reopened or processes == (app, guest), "A process changed across panel removal")
                processes = app, guest
                emit(event="panel-fields", port=port, display=display, reopened=reopened,
                     app_pid=int(app), guest_pid=int(guest), **observed)
                masked |= observed["ordinary_masked"]
    # Always measure both sides so a failure on the first panel can show recovery.
    require(not masked, "An ordinary field stayed masked after focus moved")
    emit(event="complete", case=args.case)


def run_cases(lab, args, emit):
    require(args.adb and args.allow_accessibility,
            "Use --adb SERIAL and confirm with --allow-accessibility")
    if args.burst == "window":
        require("window-port" in lab.image.get("features", []), "Guest lacks window-port")
    require(args.case not in ("all", "lock") or args.allow_notifications,
            "The lock fixture needs --allow-notifications")
    require(adb(args, "shell", "pm", "path", PACKAGE).startswith("package:"),
            "Install the standalone EmulatteLab APK first")
    require(lab.guest.call("a11y.status")["revoked"] is False, "Sharing was revoked")
    require(adb(args, "shell", "am", "get-current-user") == "0", "Use Android user 0")
    if args.case in ("all", "lock", "install-locked", "install-lock-pending"):
        require(args.allow_temporary_pin, "The lock fixture needs --allow-temporary-pin")
    if args.case in ("all", "lock", "swipe", "install-locked", "install-lock-pending"):
        require(adb(args, "shell", "locksettings", "verify", "--user", "0")
                == "Lock credential verified successfully", "Start with no lock credential")
    if args.case != "panel-reopen":
        adb(args, "shell", "input", "keyevent", "KEYCODE_WAKEUP")
        adb(args, "shell", "wm", "dismiss-keyguard")
    panels = lab.screens()
    if args.burst:
        require(set(panels) <= {0}, "Close all app windows first")
    port = next((n for n in range(1, 16) if n not in panels), None)
    require(port, "No available app panel")
    if args.case == "panel-reopen":
        return panel_reopen(lab, args, emit, port)
    with ExitStack() as stack:
        args.port, args.display = port, lab.panel(stack, port)
        previous = adb(args, "shell", "getprop", "log.tag.EmulatteLab")
        require(re.fullmatch(r"[A-Za-z0-9]*", previous), "Unexpected existing trace tag")
        adb(args, "shell", "setprop", "log.tag.EmulatteLab", "DEBUG")
        stack.callback(adb, args, "shell", "setprop", "log.tag.EmulatteLab", previous or "''")
        stack.callback(adb, args, "shell", "am", "force-stop", PACKAGE)
        cases = Cases(lab, args, emit)
        for name in CASES if args.case == "all" else (args.case,):
            emit(event="case", case=name)
            if name == "lock":
                from lab_pin import pin_case
                pin_case(cases)
            elif name == "tree":
                from lab_tree import tree
                tree(cases)
            elif name in ("limits", "mac-commit"):
                from lab_limits import limits
                limits(cases)
            elif name in ("install-locked", "install-lock-pending"):
                from lab_install import install_locked
                install_locked(cases)
            elif name in ("swipe", "service-off"):
                from lab_sharing import service_off, swipe
                if name == "swipe":
                    swipe(cases)
                else:
                    service_off(cases)
            else:
                before = events(args) if name in ("fields", "revealed") else None
                cases.run(name)
                if before is not None:
                    reports = [v for k, v in since(args, before) if k == "passwordDisplay"]
                    emit(event="unknown-display", case=name, reports=len(reports), unknown=sum(reports))
                    require(reports, "No password editor reports. Check the lab guest, trace and keyboard.")
            emit(event="complete", case=name)
