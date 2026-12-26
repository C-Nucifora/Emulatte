"""Exercise the restricted guest listener through a developer engine's named socket."""

from argparse import Namespace
from contextlib import ExitStack
import time

from accessibility import event, text_session
from device_suite import displays
from protocol import Guest, Rejected, require, send_json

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
        print("# Open display and idle typing streams. Resize, check the ID and send an empty commit.")
        print("# Remove and re-create the panel. Both original connections must end.")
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


def replug(lab, window, screen, create, remove, emit):
    port, old = screen["port"], screen["id"]
    with ExitStack() as stack:
        sock, stream = stack.enter_context(window.request("displays.watch"))
        require(displays(event(stream, "displays")) == {port: screen}, "Wrong original display")
        keyboard, typing, state = text_session(stack, window, port)
        require(state["event"] == "idle", "Expected an empty test panel")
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
        send_json(keyboard, "commit", seq=1, text="")
        require(event(typing, "applied")["seq"] == 1, "Typing did not survive resize")
        emit(event="resized", port=port, display=old, width=last["width"], applied=True)
        remove()
        replacement = create()
        require(replacement["id"] != old, "Android reused the removed display ID")
        ended(stream, "displays.watch", old)
        ended(typing, "text.attach", old)
        require(displays(window.call("displays")) == {port: replacement}, "Wrong replacement display")
        return dict(replacement=replacement["id"], same_unique_id=screen["uniqueID"] == replacement["uniqueID"],
                    display_closed=True, text_closed=True)


def run(lab, args, emit):
    require("window-port" in lab.image.get("features", []), "Guest lacks window-port")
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
