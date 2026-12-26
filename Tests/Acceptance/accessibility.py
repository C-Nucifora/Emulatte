"""Read display-local accessibility and editor events without logging their text."""

from contextlib import ExitStack
import socket
import time
import uuid

from device_common import RESTORE, SAFE, need
from protocol import receive, require, send_json


def accessibility_option(parser):
    parser.add_argument("--allow-accessibility", action="store_true",
                        help="confirm permission to read and control this test guest while "
                             "VoiceOver or Switch Control is active")


def event(stream, name):
    try:
        reply = receive(stream)
    except (TimeoutError, socket.timeout) as error:
        raise TimeoutError(f"Waiting for {name}, no complete event received") from error
    require(reply.get("event") == name, f"Expected {name}, got {reply.get('event')}")
    return reply


def session(stack, guest, grant, status):
    need(status["revoked"] is False, "Android accessibility sharing was turned off")
    sock, stream = stack.enter_context(guest.request(
        "a11y.connect", revision=status["revision"], grant=grant))
    # The preceding session can still be unbinding when the new one arrives.
    sock.settimeout(guest.timeout + 5 + 10)
    event(stream, "ready")
    sock.settimeout(guest.timeout)
    return "ready"


def watch(stack, guest, display, grant):
    pair = stack.enter_context(guest.request("a11y.watch", display=display, grant=grant))
    event(pair[1], "ready")
    return pair


def snapshot(pair, deadline, last=0):
    sock, stream = pair
    announcements = 0
    while True:
        left = deadline - time.monotonic()
        try:
            if left <= 0:
                raise TimeoutError
            sock.settimeout(left)
            reply = receive(stream)
        except (TimeoutError, socket.timeout) as error:
            raise TimeoutError(f"Waiting for snapshot after seq={last}, "
                               f"announcements={announcements}") from error
        if reply["event"] == "announce":
            announcements += 1
            require(reply["priority"] in ("low", "high"), "Unknown announcement priority")
            continue
        require(reply["event"] == "snapshot", f"Expected snapshot, got {reply['event']}")
        break
    return validate_snapshot(reply, last)


def validate_snapshot(reply, last):
    seq = reply["seq"]
    require(type(seq) is int and seq > last, "Snapshot sequence did not increase")
    require(type(reply["truncated"]) is bool and isinstance(reply["roots"], list)
            and isinstance(reply["nodes"], list), "Invalid tree")
    nodes = {}
    for node in reply["nodes"]:
        key = node["id"]
        require(type(key) is int and key > 0 and key not in nodes, "Invalid or duplicate node ID")
        require(isinstance(node["role"], str) and isinstance(node["children"], list)
                and len(node["bounds"]) == 4 and all(type(x) is int for x in node["bounds"]),
                f"Invalid role, bounds or children for node {key}")
        if node.get("password"):
            require(not node["children"] and not node.get("value", "").strip("•"),
                    "Password node exposed content")
        nodes[key] = node
    require(all(root in nodes and nodes[root]["role"] == "window" for root in reply["roots"]),
            "Expected window roots")
    require(all(child in nodes for node in nodes.values() for child in node["children"]),
            "Missing child node")
    require(reply["focus"] is None or reply["focus"] in nodes, "Missing focus node")
    return seq, nodes, reply["focus"], reply["truncated"]


def text_session(stack, guest, port, locked=False):
    sock, stream = stack.enter_context(guest.request("text.attach", port=port))
    event(stream, "ready")
    state = receive(stream)
    if state["event"] == "editor" and not locked:
        require(type(state["display"]) is int and isinstance(state["package"], str)
                and type(state["inputType"]) is int and type(state["imeOptions"]) is int
                and type(state["password"]) is bool and type(state["restart"]) is bool,
                "Malformed editor event")
    else:
        require(state["event"] == "idle", f"Expected idle, got {state['event']}")
    return sock, stream, state


def check_text(guest, port, locked):
    with ExitStack() as stack:
        sock, stream, state = text_session(stack, guest, port, locked)
        if state["event"] == "editor":
            return "ready, editor metadata verified"
        # Empty commits cannot insert content if a view takes focus mid-check.
        for seq in (1, 2):
            send_json(sock, "commit", seq=seq, text="")
            require(event(stream, "applied")["seq"] == seq, "Wrong applied sequence")
        return "ready, idle, applied 1 and 2"


def verify_typing(guest, port, display, package, expected, send_keys):
    with ExitStack() as stack:
        grant = str(uuid.uuid4())
        session(stack, guest, grant, guest.call("a11y.status"))
        _, _, editor = text_session(stack, guest, port)
        need(editor["event"] == "editor" and editor["display"] == display
             and editor["package"] == package and not editor["password"],
             "Focus a non-password editor in the tested app")
        pair = watch(stack, guest, display, grant)
        seq, nodes, focus, cut = snapshot(pair, time.monotonic() + guest.timeout)
        node = nodes.get(focus, {})
        need(not cut and node.get("role") in ("textField", "textArea")
             and not node.get("password") and not node.get("value"),
             "Focus an empty field in a complete snapshot")
        send_keys()
        deadline = time.monotonic() + guest.timeout
        while True:
            seq, nodes, current, cut = snapshot(pair, deadline, seq)
            require(not cut and current == focus and not nodes[focus].get("password"),
                    "Field changed or snapshot was truncated")
            if nodes[focus].get("value") == expected:
                return "Focused field exactly matched the requested text"


class AccessibilityChecks:
    def bridge_settings(self):
        services = self.setting("secure", "enabled_accessibility_services")
        enabled = self.setting("secure", "accessibility_enabled")
        return enabled, sorted(services.split(":")) if services not in ("", "null") else []

    def accessibility(self, group=RESTORE, locked=False, confirmed=True):
        prefix = "locked." if locked else ""
        display = self.display["id"] if self.display else 0
        grant = str(uuid.uuid4())
        args = dict(display=display, node=1, action="focus", grant=grant)
        status = {}

        def read_status():
            need(self.sim is not None or self.args.allow_accessibility, "requires --allow-accessibility")
            need(confirmed, "lock not confirmed")
            status.update(self.guest.call("a11y.status"))
            uuid.UUID(status["instance"])
            uuid.UUID(status["revision"])
            require(type(status["revoked"]) is bool, "Missing revocation state")
            return "permission state received"

        checked = self.check(prefix + "a11y.status", group, "permission state", read_status)
        original = None
        if checked and not locked and not status["revoked"]:
            for op in ("a11y.watch", "a11y.action"):
                self.check(op + ".disabled", SAFE, "disabled", self.reject, op, "disabled", **args)
            if self.args.adb:
                original = self.check("a11y.settings.before", SAFE, "original settings",
                                      self.bridge_settings)

        with ExitStack() as stack:
            def start():
                need(confirmed, "lock not confirmed")
                need(self.display or locked, "no test display")
                need(checked, "no permission state")
                return session(stack, self.guest, grant, status)

            opened = self.check(prefix + "a11y.connect", group, "ready", start)

            def tree():
                need(opened, "no accessibility session")
                pair = watch(stack, self.guest, display, grant)
                if locked:
                    event(pair[1], "locked")
                    return self.quiet(pair)
                deadline = time.monotonic() + self.args.timeout
                seq = 0
                while True:
                    seq, views, _, cut = snapshot(pair, deadline, seq)
                    if any(view["role"] != "window" for view in views.values()):
                        nodes.update(views)
                        return dict(seq=seq, nodes=len(nodes), truncated=cut)

            def act(code=None):
                need(opened, "no accessibility session")
                if locked:
                    return self.reject("a11y.action", "locked", **args)
                need(nodes, "no snapshot")
                if code == "stale":
                    node = max(nodes) + 1
                elif code == "refused":
                    node = next(key for key, view in nodes.items() if view["role"] == "window")
                else:
                    node = need(next((key for key, view in nodes.items()
                                      if "a11yFocus" in view.get("actions", [])), None),
                                "no view offers a11yFocus")
                if code:
                    return self.reject("a11y.action", code, display=display, node=node,
                                       action="focus", grant=grant)
                self.call("a11y.action", display=display, node=node, action="a11yFocus", grant=grant)
                return dict(display=display, node=node, action="a11yFocus")

            def second_session():
                need(opened, "no accessibility session")
                return self.reject("a11y.connect", "busy", revision=str(uuid.uuid4()),
                                   grant=str(uuid.uuid4()))

            def stale_grant(op):
                need(opened, "no accessibility session")
                return self.reject(op, "disabled", **dict(args, grant=str(uuid.uuid4())))

            nodes = {}
            for op in ("a11y.watch", "a11y.action"):
                self.check(prefix + op + ".oldGrant", group, "disabled", stale_grant, op)
            if not locked:
                self.check("a11y.connect.busy", group, "busy", second_session)
            self.check(prefix + "a11y.watch", group, "locked and quiet" if locked else "tree", tree)
            self.check(prefix + "a11y.action", group, "locked" if locked else "show a view", act)
            if not locked:
                for code in ("refused", "stale"):
                    self.check("a11y.action." + code, group, code, act, code)
        if original is not None:
            self.check("a11y.settings.restore", RESTORE, "previous services and enabled flag",
                       self.wait_for, self.bridge_settings, lambda value: value == original)
