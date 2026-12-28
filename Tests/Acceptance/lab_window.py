"""Exercise the restricted guest listener through a developer engine's named socket."""

from argparse import Namespace
from contextlib import ExitStack
import socket
import time
from time import sleep as idle
import uuid

from accessibility import event, session, snapshot, text_session, watch
from device_suite import displays
from lab_cases import PACKAGE, named
from launch import adb
from protocol import Guest, Rejected, receive, require, send_json

CASES = ("window-port", "window-display", "window-density", "window-replug")


def preview(case):
    print("# Check image.info on 5701 for window-port. Use the developer engine's direct CONNECT 5702.")
    if case == "window-port":
        print("# Refuse discovery with bytes 0, 16 and 255.")
        return
    print("# Create a temporary app panel. Send its physical port before each request.")
    if case == "window-density":
        print("# Change the panel's density, verify it and restore the original density.")
    elif case == "window-replug":
        print("# Start WindowActivity via adb with accessibility allowed and an empty clipboard.")
        print("# Check its synthetic clip through 5702. Idle for six seconds, resize and verify typed text.")
        print("# Remove and re-create the panel. Both original connections must end.")
        print("# Refuse the old Android ID and force-stop the lab app.")
    else:
        print("# Check scoped display replies. Refuse manager and cross-display requests.")
    print("# Remove the temporary panel.")


def denied(window, op, **fields):
    try:
        window.call(op, **fields)
    except Rejected as error:
        require(error.code is None and str(error) == "unknown operation",
                f"{op} reached its handler or returned a different error")
        return
    raise ValueError(f"Window accepted {op} outside its scope")


def scoped(window, screen, other):
    for op in ("image.info", "a11y.connect", "list", "file.import"):
        denied(window, op)
    # Omit payloads capable of launching, changing density or acting on a real node.
    for op in ("launch", "content.offer"):
        denied(window, op, display=screen["id"])
    for op in ("a11y.watch", "a11y.action"):
        denied(window, op, display=other)
    port = screen["port"]
    denied(window, "text.attach", port=0)
    denied(window, "display.density", port=port, display=other)
    denied(window, "display.density", port=0, display=screen["id"])
    expected = {port: screen}
    require(displays(window.call("displays")) == expected, "Window display list was not scoped")
    with window.request("displays.watch") as (_, stream):
        require(displays(event(stream, "displays")) == expected, "Window display watch was not scoped")


def density(window, screen):
    original = screen["density"]
    changed = 300 if original == 320 else 320
    port = screen["port"]

    def set_and_check(value):
        window.call("display.density", display=screen["id"], port=port, density=value)
        deadline = time.monotonic() + window.timeout
        while True:
            last = displays(window.call("displays"))
            if set(last) == {port} and last[port]["id"] == screen["id"] and last[port]["density"] == value:
                return
            if time.monotonic() >= deadline:
                raise TimeoutError(f"Waiting for density {value}, last displays={last}")
            time.sleep(0.1)

    try:
        set_and_check(changed)
    finally:
        set_and_check(original)
    return dict(density=changed, restored=original)


def ended(stream, name, display):
    try:
        data = stream.read(1)
    except ConnectionResetError:
        return
    except TimeoutError as error:
        raise TimeoutError(f"{name} stayed open after removing display {display}") from error
    require(not data, f"{name} sent more data after removing display {display}")


def fixture(stack, lab, window, display):
    args = lab.args
    stack.callback(adb, args, "shell", "am", "force-stop", PACKAGE)
    result = adb(args, "shell", "am", "start", "-W", "--display", str(display),
                 "-f", "0x10008000", "-n", PACKAGE + "/.WindowActivity")
    require("Status: ok" in result, "Install the lab APK with WindowActivity first")
    grant = str(uuid.uuid4())
    session(stack, lab.guest, grant, lab.guest.call("a11y.status"))
    pair = watch(stack, window, display, grant)
    seq = 0

    def wait_for(expected, predicate):
        nonlocal seq
        deadline = time.monotonic() + window.timeout
        try:
            while True:
                seq, nodes, focus, cut = snapshot(pair, deadline, seq)
                if not cut and predicate(nodes, focus):
                    return nodes
        except (TimeoutError, socket.timeout) as error:
            raise TimeoutError(f"Waiting for {expected} on display {display}, last seq={seq}") from error

    def click(nodes, title):
        window.call("a11y.action", display=display, grant=grant, action="click", node=named(nodes, title))

    start = wait_for("copy button", lambda nodes, _: named(nodes, "Copy sample"))
    click(start, "Copy sample")
    copied = wait_for("sample clip", lambda nodes, _: named(nodes, "Clear sample")
                      or named(nodes, "Clipboard occupied"))
    require(named(copied, "Clear sample"), "Use an empty clipboard on the disposable guest")
    try:
        require(window.call("clipboard.get")["text"] == "Window sample", "Wrong window clipboard")
    finally:
        click(copied, "Clear sample")
    ready = wait_for("cleared clipboard", lambda nodes, _: named(nodes, "Sample cleared"))
    field, = [n["id"] for n in ready.values() if n["role"] == "textField" and not n.get("password")]
    window.call("a11y.action", display=display, grant=grant, action="focus", node=field)
    return wait_for


def fixture_session(stack, guest, port, display):
    sock, stream, state = text_session(stack, guest, port)
    if state["event"] == "idle":
        state = event(stream, "editor")
    require(state["display"] == display and state["package"] == PACKAGE and state["password"] is False,
            "Expected the lab editor on this panel")
    return sock, stream, state


def fixture_editor(stack, guest, port, display):
    return fixture_session(stack, guest, port, display)[:2]


def applied(sock, stream, seq, display, timeout, *, same_editor=False):
    deadline = time.monotonic() + timeout
    last = None
    try:
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError
            sock.settimeout(left)
            row = receive(stream)
            last = row["event"]
            if last == "applied":
                require(row["seq"] == seq, "Wrong typing acknowledgement")
                return
            if same_editor and last in ("idle", "editor"):
                require(last == "editor" and row.get("restart") is True,
                        "The lab editor changed during commit")
            if last == "editor":
                require(row["display"] == display and row["package"] == PACKAGE
                        and not row["password"], "Typing moved away from the fixture")
            else:
                require(last in ("busy", "caret", "moved", "idle"), "Unexpected typing event")
    except (TimeoutError, socket.timeout) as error:
        raise TimeoutError(f"Waiting for applied {seq}, last event={last}") from error
    finally:
        sock.settimeout(timeout)


def replug(lab, window, screen, create, remove, emit):
    port, old = screen["port"], screen["id"]
    with ExitStack() as stack:
        wait_for = fixture(stack, lab, window, old)
        sock, stream = stack.enter_context(window.request("displays.watch"))
        require(displays(event(stream, "displays")) == {port: screen}, "Wrong original display")
        keyboard, typing = fixture_editor(stack, window, port, old)
        idle(6)  # Longer than the 5702 first-frame deadline.
        lab.send(f"display {port} 800 1280 60")
        deadline = time.monotonic() + window.timeout
        last = screen
        while last["width"] != 800:
            try:
                left = deadline - time.monotonic()
                if left <= 0:
                    raise TimeoutError
                sock.settimeout(left)
                rows = displays(event(stream, "displays"))
                require(set(rows) == {port}, "Display watch escaped the panel")
                last = rows[port]
            except (ConnectionError, TimeoutError) as error:
                raise ValueError(f"Resize lost watch, last={last}, manager={lab.screens().get(port)}") from error
            require(last["id"] == old, f"Resize replaced display {old} with {last}")
        sock.settimeout(window.timeout)
        sample = "Panel sample"
        send_json(keyboard, "commit", seq=1, text=sample)
        applied(keyboard, typing, 1, old, window.timeout)
        wait_for("committed text", lambda nodes, focus: nodes.get(focus, {}).get("value") == sample)
        # Drain editor and caret events from the first commit before testing removal.
        send_json(keyboard, "commit", seq=2, text="")
        applied(keyboard, typing, 2, old, window.timeout)
        emit(event="resized", port=port, display=old, width=last["width"], applied=True)
        remove()
        replacement = create()
        require(replacement["id"] != old, "Android reused the removed display ID")
        ended(stream, "displays.watch", old)
        ended(typing, "text.attach", old)
        require(displays(window.call("displays")) == {port: replacement}, "Wrong replacement display")
        denied(window, "display.density", display=old, port=port)
        return dict(typed=True, clipboard=True, accessibility=True, stale_refused=True,
                    replacement=replacement["id"], same_unique_id=screen["uniqueID"] == replacement["uniqueID"],
                    display_closed=True, text_closed=True)


def run(lab, args, emit):
    require("window-port" in lab.image.get("features", []), "Guest lacks window-port")
    if args.case == "window-replug":
        require(args.adb and args.allow_accessibility, "Use --adb SERIAL and --allow-accessibility")
    if args.case == "window-port":
        for byte in (0, 16, 255):
            denied(Guest(args.runtime, args.timeout, window_port=byte), "displays")
        emit(event="window-port", invalid_refused=True)
    else:
        panels = lab.screens()
        require(0 in panels, "Expected the system display")
        port = next((p for p in range(1, 16) if p not in panels), None)
        require(port, "No available app panel")
        current = None

        def create():
            nonlocal current
            current = lab.change(Namespace(command="create", port=port, width=720, height=1280,
                                           hz=60, timeout=args.timeout))
            return current

        def remove():
            nonlocal current
            if current is not None:
                # Do not remove a different panel even if the port and mode match.
                panel = lab.screens().get(port)
                if panel is None or panel["id"] != current["id"]:
                    emit(event="cleanup-skipped", port=port, expected=current["id"], actual=panel)
                    return
                lab.change(Namespace(command="remove", port=port, display=current["id"],
                                     timeout=args.timeout))
                current = None

        window = Guest(args.runtime, args.timeout, window_port=port)
        try:
            screen = create()
            if args.case == "window-replug":
                result = replug(lab, window, screen, create, remove, emit)
            elif args.case == "window-density":
                result = density(window, screen)
            else:
                scoped(window, screen, panels[0]["id"])
                result = dict(other_refused=True)
            emit(event=args.case, port=port, display=screen["id"], **result)
        finally:
            remove()
    emit(event="complete", case=args.case)
