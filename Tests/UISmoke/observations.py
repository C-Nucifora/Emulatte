"""Read a complete smoke-test observation before deciding what it means."""

import json
import select
import subprocess


# Non-app buttons on the running library's Applications page. Subtract these
# from the whole list so an unexpected fifth tile still fails the check.
LIBRARY_BUTTONS = {
    "Running",              # Runtime status in the sidebar
    "Refresh",              # Reload the app list
    "Open Package",         # Choose an APK
    "Show Android System",  # Open the system display
    "Search",               # Search field's magnifying glass
    "Clear text",           # Clear a nonempty search
    "Get F-Droid",          # Guide on the first, system-only boot
}


def app_names(tool, manager):
    return set(json.loads(tool("buttons", manager))) - LIBRARY_BUTTONS


class Unavailable(Exception):
    """The driver could not read the whole observation this time."""


def invoke(driver, env, *args, reads=None):
    try:
        value = subprocess.check_output([driver, *map(str, args)], env=env, text=True,
                                        timeout=30).strip()
    except subprocess.CalledProcessError as error:
        if error.returncode == 75:
            if reads is not None:
                reads[args] = error.output.strip() if error.output else "unavailable"
            raise Unavailable(args) from error
        raise
    if reads is not None:
        reads[args] = value
    return value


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
