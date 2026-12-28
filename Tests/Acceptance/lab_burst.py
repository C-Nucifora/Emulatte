"""Time consecutive commits to the lab editor and its final accessibility value."""

from contextlib import ExitStack, suppress
import socket
import threading
import time

from device_common import OPERATIONS, check_shape
from lab_frames import TypingFrames
from lab_window import fixture_session
from protocol import receive, require, send_json

LETTERS = "abcdefghij"
GAP_MS = 100
EVENTS = OPERATIONS["text.attach"]["events"]


def check_event(row, editor, sent):
    kind = row.get("event")
    require(kind in ("editor", "applied", "caret", "busy", "moved"), "Unexpected typing event")
    check_shape(row, EVENTS[kind], kind)
    if kind == "editor":
        keys = ("display", "package", "password", "inputType", "imeOptions", "action")
        require(row["restart"] and all(row.get(k) == editor.get(k) for k in keys),
                "The lab editor changed during typing")
    elif kind == "caret" and ("rect" in row or "size" in row):
        require(len(row.get("rect", ())) == 4 and len(row.get("size", ())) == 2
                and min(row["size"]) > 0, "Malformed caret")
        left, top, right, bottom = row["rect"]
        require(left <= right and top <= bottom, "Inverted caret bounds")
    elif kind == "moved":
        require(0 <= row["seq"] <= sent, "Unexpected caret sequence")
    return kind


def type_burst(screen, field, role):
    sent, replies = [], []
    seen = 0
    final = None
    stopping = False

    def observe():
        # Check every decoded frame. Android can skip any number of intermediate values.
        nonlocal seen, final
        node = screen.nodes.get(field, {})
        require(not screen.locks and not screen.cut and type(screen.focus) is int and screen.focus == field
                and node.get("focused") is True and node.get("role") == role and "previousField" not in node
                and node.get("enabled", True) is True
                and node.get("password", False) is False and node.get("truncated", False) is False,
                "Lost the focused lab field during typing")
        if token is not None:
            require(node.get("bounds") == bounds, "The typing marker moved")
        value = node.get("value", "")
        require(isinstance(value, str) and LETTERS.startswith(value) and seen <= len(value) <= len(sent),
                "Unexpected lab field value during typing")
        seen = len(value)
        if seen == len(LETTERS) and final is None:
            require(screen.seq > before and screen.snapshot_ns > sent[-1], "Stale final snapshot")
            final = screen.snapshot_ns

    def read_replies():
        # Keep checking the editor until both the text and all replies have arrived.
        try:
            while True:
                row = receive(stream)
                received = time.monotonic_ns()
                with screen.changed:
                    if check_event(row, editor, len(sent)) == "applied":
                        index = len(replies)
                        require(row["seq"] == index + 1 and index < len(sent) and received >= sent[index],
                                "Wrong typing acknowledgement")
                        replies.append(received)
                        screen.changed.notify_all()
        except Exception as error:
            with screen.changed:
                if not screen.error and not (stopping and isinstance(error, OSError)):
                    screen.error = error
                    screen.changed.notify_all()

    def stop():
        nonlocal stopping
        stopping = True
        with suppress(OSError):
            sock.shutdown(socket.SHUT_RDWR)
        reader.join()

    def stop_observing():
        with screen.changed:
            screen.observe_focus = None

    with ExitStack() as stack:
        args = screen.args
        token = getattr(args, "typing_token", None)
        with screen.changed:
            if screen.error:
                raise screen.error
            bounds = screen.nodes.get(field, {}).get("bounds")
            observe()
            screen.observe_focus = observe
            stack.callback(stop_observing)
        try:
            sock, stream, editor = fixture_session(stack, screen.guest, args.port, args.display)
        except KeyError as error:
            raise ValueError("Malformed lab editor event") from error
        check_shape(editor, EVENTS["editor"], "editor")
        if token is not None:
            probe = stack.enter_context(TypingFrames(args, bounds, token))
        sock.settimeout(args.timeout + screen.guest.timeout)
        reader = threading.Thread(target=read_replies)
        reader.start()
        stack.callback(stop)
        for seq, letter in enumerate(LETTERS, 1):
            if sent:
                left = sent[-1] + GAP_MS * 1_000_000 - time.monotonic_ns()
                if left > 0:
                    time.sleep(left / 1_000_000_000)
            with screen.changed:
                if screen.error:
                    raise screen.error
                before = screen.seq
                sent.append(time.monotonic_ns())
                send_json(sock, "commit", seq=seq, text=letter)
        screen.wait_for(lambda: final is not None, "the final typing snapshot")
        with screen.changed:
            if not screen.changed.wait_for(lambda: screen.error or len(replies) == len(sent),
                                           screen.guest.timeout):
                raise TimeoutError(f"Waiting for applied {len(replies) + 1}")
        frames = probe.finish(sent) if token is not None else None
    if screen.error:
        raise screen.error
    gaps = [(b - a) / 1_000_000 for a, b in zip(sent, sent[1:])]
    applied = [(b - a) / 1_000_000 for a, b in zip(sent, replies)]
    return gaps, applied, (final - sent[-1]) / 1_000_000, frames
