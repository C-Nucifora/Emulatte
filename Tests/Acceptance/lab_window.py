"""Exercise the restricted guest listener through a developer engine's named socket."""

from argparse import Namespace

from device_common import checked_reply
from device_suite import displays
from protocol import Guest, Rejected, receive, require


def preview(case):
    print("# Check image.info on 5701 for window-port. Use the developer engine's direct CONNECT 5702.")
    if case == "window-port":
        print("# Send byte 255. Check manager and leased operations are refused, then list apps and panels.")
    else:
        print("# Create a temporary app panel. Send its physical port before each request.")
        print("# Check the display list and watch, refuse cross-display requests, then remove the panel.")


def denied(window, op, **fields):
    try:
        window.call(op, **fields)
    except Rejected as error:
        require(error.code is None and str(error) == "unknown operation",
                f"{op} reached its handler or returned a different error")
        return
    raise ValueError(f"Window accepted {op} outside its scope")


def run(lab, args, emit):
    require("window-port" in lab.image.get("features", []), "Guest lacks window-port")
    panels = lab.screens()
    if args.case == "window-port":
        early = Guest(args.runtime, args.timeout, window_port=255)
        denied(early, "image.info")
        denied(early, "a11y.connect")
        denied(early, "displays.watch")
        checked_reply("list", early.call("list"))
        require(displays(early.call("displays")) == panels, "Incomplete pre-lease display list")
        emit(event="window-port", manager_refused=True, discovery=True)
    else:
        require(0 in panels, "Expected the system display")
        port = next((p for p in range(1, 16) if p not in panels), None)
        require(port, "No available app panel")
        screen = lab.change(Namespace(command="create", port=port, width=720, height=1280,
                                      hz=60, timeout=args.timeout))
        try:
            window = Guest(args.runtime, args.timeout, window_port=port)
            denied(window, "image.info")
            denied(window, "a11y.connect")
            # No payload capable of launching, changing density or acting on a real node.
            other = panels[0]["id"]
            for op in ("launch", "content.offer", "a11y.watch", "a11y.action"):
                denied(window, op, display=other)
            denied(window, "text.attach", port=0)
            denied(window, "display.density", port=port, display=other)
            denied(window, "display.density", port=0, display=screen["id"])
            expected = {port: screen}
            require(displays(window.call("displays")) == expected, "Window display list was not scoped")
            with window.request("displays.watch") as (_, stream):
                event = receive(stream)
                require(event.get("event") == "displays" and displays(event) == expected,
                        "Window display watch was not scoped")
            emit(event="window-display", port=port, display=screen["id"], other_refused=True)
        finally:
            lab.change(Namespace(command="remove", port=port, display=screen["id"], timeout=args.timeout))
    emit(event="complete", case=args.case)
