"""Read smoke-test observations and track incomplete Accessibility scans."""

from collections import Counter
from contextlib import contextmanager
import json
import select
import subprocess


# Non-app buttons on the running library's Applications page. Subtract these
# from the whole list so an unexpected fifth tile still fails the check.
LIBRARY_BUTTONS = {
    "Running",              # Runtime status in the sidebar
    "Group by Category",    # Toolbar toggle when exposed as a button
    "Refresh",              # Reload the app list
    "Open Package",         # Choose an APK
    "Show Android System",  # Open the system display
    "Search",               # Search field's magnifying glass
    "Get F-Droid",          # Guide on the first, system-only boot
}


def app_names(tool, manager):
    return set(json.loads(tool("buttons", manager, "library"))) - LIBRARY_BUTTONS


class Unavailable(Exception):
    """The driver could not read the whole observation this time."""


class ReadLog:
    """Keep the last poll and count every failed driver call during a wait."""

    def __init__(self):
        self.last = {}
        self.errors = Counter()

    def report(self, description):
        if self.errors:
            print("Unavailable driver reads during wait", dict(self.errors))
        print("Last driver observations", description, self.last)


def invoke(driver, env, *args, reads=None, presence=False):
    try:
        value = subprocess.check_output([driver, *map(str, args)], env=env, text=True,
                                        timeout=30).strip()
    except subprocess.CalledProcessError as error:
        if error.returncode != 75:
            raise
        lines = error.output.rstrip("\n").split("\n") if error.output else []
        # A partial scan can show a named item or its frame, never absence.
        partial = None
        if lines and lines[-1].startswith("Partial "):
            partial = lines.pop()[len("Partial "):]
        if reads is not None:
            reasons = [line for line in lines if line] or ["No driver diagnostic"]
            reads.last[args] = reasons if partial is None else dict(errors=reasons, partial=partial)
            reads.errors.update((args, reason) for reason in reasons)
        if not presence or partial is None:
            raise Unavailable(args) from error
        return partial
    if reads is not None:
        reads.last[args] = value
    return value


@contextmanager
def pressed(tool, command, pid, *args):
    """Always use with. Entering the context dispatches the press once.

    The body must verify a transition specific to this press.
    """
    uncertain = None
    try:
        tool(command, pid, *args)
    except subprocess.CalledProcessError as error:
        # Only the driver's ambiguous AXPress reply can be recovered by observation.
        if error.returncode != 2 or not (error.output or "").startswith("AXPress "):
            raise
        uncertain = error.output.strip()
    try:
        yield uncertain is not None
    except Exception as error:
        if uncertain:
            raise RuntimeError(f"{uncertain}, effect unconfirmed: {error}") from error
        raise


def observe(wait, description, read, matches, *, before=None):
    """Use the walk's deadline. Only read here, never repeat the action.

    For a transition, pass the previous value or read only events after a
    saved cursor. When the expected value is unchanged, acknowledge delivery
    first. A successful observation can itself be false, zero or empty.
    """
    def sample():
        try:
            value = read()
        except Unavailable:
            return None
        if value is not None and value != before and matches(value):
            return (value,)
        return None

    return wait(description, sample)[0]


def windows(tool, *pids):
    rows = json.loads(tool("inspect", *pids))
    if [row["pid"] for row in rows] != list(pids):
        raise Unavailable(pids)
    for row in rows:
        if row["count"] and not {"corner", "frame", "title", "scale", "window"} <= row.keys():
            raise Unavailable(row)
    return rows


def command_state(tool, pid, menu, title):
    return tool("command-state", pid, menu, title)


def focus(tool, pid):
    """Role, subrole, identifier, title and description of the focused element."""
    return json.loads(tool("hid", "focus-info", pid) or "null")


def instance(tool, pid):
    return json.loads(tool("instance-state", pid))


def since(events, cursor, matches):
    return [event for event in events()[cursor:] if matches(event)]


def subscription(trace, port, cursor=0, *, active=True):
    """Check which accepted frame connections are still open on this port."""
    live = {}
    last_close = -1
    for index, event in enumerate(trace):
        if event.get("subscribed") == [port]:
            live[event["stream"]] = index
        elif event.get("unsubscribed") == [port] and event["stream"] in live:
            del live[event["stream"]]
            last_close = index
    if active:
        return any(start >= cursor for start in live.values())
    return not live and last_close >= cursor


def reopened_windows(trace):
    """Use only launches and live subscriptions from this reopening."""
    launches = [e for e in trace if "launched" in e]
    if len(launches) < 2:
        return None
    if (sorted(e["launched"] for e in launches) != ["Lime", "Plum"]
            or len({e["port"] for e in launches}) != 2 or len({e["id"] for e in launches}) != 2):
        raise RuntimeError(f"Expected Lime and Plum on separate displays, got {launches}")
    if all(subscription(trace, e["port"]) for e in launches):
        return {e["launched"]: e for e in launches}


def space_transition(trace, cursor, launches, displays, *, entering):
    """Match Plum's latest mode and first frame to its current display."""
    plum, lime = launches["Plum"], launches["Lime"]
    port = plum["port"]
    current = {d["port"]: d for d in displays}
    # The simulator replaces Plum's display on each mode change. Lime keeps its own.
    if (port not in current or current[port]["id"] == plum["id"]
            or current.get(lime["port"], {}).get("id") != lime["id"]):
        return False
    width, height = current[port]["width"], current[port]["height"]
    windowed = (width, height) == (plum["width"], plum["height"])
    if windowed == entering:
        return False

    # A request can still be pending or its ring can be empty. Stop at the
    # last command for this port, even if it switched the display off.
    prefix = f"display {port} "
    published = False
    for event in reversed(trace[cursor:]):
        if event.get("port") == port and event.get("firstFrame") == current[port]["id"]:
            published = True
        command = event.get("command", "")
        if command.startswith(prefix):
            # Both windows start on one hosted desktop. Lime releases its
            # stream in Plum's full-screen Space and opens a new one on return.
            return (published and command == f"{prefix}{width} {height} 60"
                    and subscription(trace, port)
                    and subscription(trace, lime["port"], cursor, active=not entering))
    return False


def delivered_tap(driver, pid, code, *flags):
    """Use the existing hid events pipe. The next AX read follows delivery."""
    line = (" ".join(map(str, ("tap", pid, code, *flags))) + "\n").encode()
    driver.stdin.write(line)
    driver.stdin.flush()
    if not select.select([driver.stdout], [], [], 30)[0]:
        raise TimeoutError(f"Delivering key {code} to {pid}")
    if driver.stdout.readline() != line:
        raise RuntimeError(f"No delivery acknowledgement for key {code} to {pid}")


def select_page(wait, tool, pid, page):
    wait(f"Library row for {page}", lambda: tool("row-state", pid, page))
    if not tool("select-row", pid, page):
        raise RuntimeError(f"Missing row for {page}")
    wait(f"Showing {page}", lambda: tool("row-state", pid, page) == "selected")


def status(tool, pid):
    return json.loads(tool("status-state", pid))
