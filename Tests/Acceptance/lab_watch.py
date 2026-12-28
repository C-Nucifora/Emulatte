"""A single grant owns the reader, the displayed node IDs and every action."""

from contextlib import contextmanager
from copy import copy
import json
import re
import socket
import subprocess
import threading
import time
import uuid

from accessibility import session, validate_snapshot, watch
from lab_timing import Timing
from launch import adb
from protocol import receive, require


def input_type(dump):
    # Android 17 InputMethodService.dump. Ignore past editors in the manager's history.
    state = re.search(r"(?m)^\s*mInputStarted=(true|false)\b", dump)
    require(state, "No keyboard state in dumpsys input_method")
    if state[1] == "false":
        return None
    current = re.search(r"(?m)^\s*mInputEditorInfo:\s*\n\s*inputType=(0x[\da-fA-F]+)\b",
                        dump[state.end():])
    require(current, "No current keyboard input type")
    return current[1]


class Watch:
    def __init__(self, guest, args, emit):
        self.guest, self.args, self.emit = guest, args, emit
        self.manager = guest  # The grant belongs to the manager even on a window watch.
        self.grant = str(uuid.uuid4())
        self.changed = threading.Condition()
        self.error = None
        self.seq = 0
        self.nodes = {}
        self.cut = False
        self.focus = None
        self.first_field = None
        self.first_snapshot_ns = None
        self.snapshot_ns = None
        self.locks = 0
        self.timing = Timing(self)

    def connect(self, stack):
        status = self.guest.call("a11y.status")
        session(stack, self.guest, self.grant, status)
        return watch(stack, self.guest, self.args.display, self.grant)

    def wait_closed(self):
        # Closing our socket can race Android's poll for EOF. A new connect in
        # that interval sees an active grant, before cleanup has even started.
        deadline = time.monotonic() + self.args.timeout
        while True:
            status = self.manager.call("a11y.status")
            require(not status["revoked"], "Accessibility sharing was revoked during cleanup")
            if not status.get("enabled"):
                return
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Waiting for accessibility cleanup, last enabled=true")
            time.sleep(min(0.1, remaining))

    def run(self, stack, commands):
        if not self.args.interactive:
            sock, stream = self.connect(stack)
            if not self.args.once:
                sock.settimeout(None)
            self.read(stream)
            return

        with self.live(stack):
            for line in commands:
                if line.strip():
                    self.command(json.loads(line))

    @contextmanager
    def live(self, stack):
        # Continue draining the watch while the operator types or an action waits for focus.
        sock, stream = self.connect(stack)
        sock.settimeout(None)
        reader = threading.Thread(target=self.listen, args=(stream,))
        reader.start()
        try:
            self.wait_for(lambda: self.seq > 0, "first snapshot")
            yield self
        finally:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            reader.join()

    def observation(self):
        # Never include app text, descriptions, action labels or editor dumps.
        fields = [dict(id=n["id"], bounds=n["bounds"], password=bool(n.get("password")))
                  for n in self.nodes.values() if n["role"] in ("textField", "textArea")]
        controls = {title: n["id"] for n in self.nodes.values() for title in ("Reveal", "Hide")
                    if title in (n.get("label"), n.get("value"))}
        return dict(seq=self.seq, focus=self.focus, locks=self.locks, truncated=self.cut,
                    nodes=len(self.nodes), windows=sum(n["role"] == "window" for n in self.nodes.values()),
                    focused=[n["id"] for n in self.nodes.values() if n.get("focused")],
                    fields=fields, controls=controls)

    def wait_for(self, predicate, expected):
        with self.changed:
            ready = self.changed.wait_for(lambda: self.error or predicate(), self.args.timeout)
            if self.error:
                raise self.error
            if not ready:
                last = self.observation()
                self.emit(event="timeout", expected=expected, last=last)
                raise TimeoutError(f"Waiting for {expected}. Last snapshot {json.dumps(last)}")

    def listen(self, stream):
        try:
            self.read(stream)
        except Exception as error:
            with self.changed:
                self.error = error
                self.changed.notify_all()

    def read(self, stream):
        while True:
            reply = receive(stream)
            observed = time.monotonic_ns()
            received = time.time_ns()
            event = reply["event"]
            if event == "announce":
                continue
            with self.changed:
                if event == "locked":
                    self.locks += 1
                    self.timing.observe({}, observed)
                    self.nodes, self.focus = {}, None
                    self.emit(event=event, received_ns=received)
                    self.changed.notify_all()
                    continue
                require(event == "snapshot", "Accessibility watch ended")
                self.seq, self.nodes, self.focus, self.cut = validate_snapshot(reply, self.seq)
                # A decoded frame can wait for an action to release the condition.
                self.snapshot_ns = observed
                if self.first_snapshot_ns is None:
                    self.first_snapshot_ns = observed
                if self.args.command == "field" and not getattr(self.args, "fixture", False):
                    # Show enough structure to select a field without recording other text.
                    keys = ("id", "role", "bounds", "focused", "password")
                    reply = dict(reply, nodes=[{k: n[k] for k in keys if k in n}
                                               for n in self.nodes.values()])
                self.emit(received_ns=received, **reply)
                self.timing.observe(self.nodes, observed)
                self.changed.notify_all()
                if self.args.once:
                    return

    def command(self, request):
        require(isinstance(request, dict), "Expected one JSON object per line")
        if "measure" in request:
            with self.changed:
                if self.error:
                    raise self.error
                require(self.nodes, "No current snapshot")
            self.timing.command(request)
            return
        node = request.get("node")
        with self.changed:
            if self.error:
                raise self.error
            require(type(node) is int and node in self.nodes, "Missing or stale node")
        if "phase" in request:
            self.sample(request["phase"], node)
            return
        require("action" in request and request.keys() <= {"node", "action", "selection", "text"},
                "Expected an action for a node on this watch")
        self.guest.call("a11y.action", display=self.args.display, grant=self.grant, **request)
        self.emit(event="action", node=node)

    def sample(self, phase, node, ordinary=None):
        require(self.args.command == "field", "Use field mode to record samples")
        require(phase in ("hidden-focused", "hidden-unfocused", "revealed-focused",
                          "revealed-unfocused", "hidden-again"), "Unknown field phase")

        def progress(count):
            unit = "attempt" if count == 1 else "attempts"
            return f"after {count} {unit}, seq={self.seq} focus={self.focus}"

        attempts = 3 if getattr(self.args, "fixture", False) else 1
        options = copy(self.args)
        if attempts > 1:
            deadline = time.monotonic() + options.timeout
        with self.changed:
            locks = self.locks
        for attempt in range(1, attempts + 1):
            with self.changed:
                if self.error:
                    raise self.error
                require(self.locks == locks, "Android locked during sampling")
                require(node in self.nodes, f"Missing field {node} at seq={self.seq}")
                original = self.nodes[node], self.focus
                if attempts > 1:
                    options.timeout = deadline - time.monotonic()
                    if options.timeout <= 0:
                        raise TimeoutError(f"Sampling {phase} timed out {progress(attempt - 1)}")
            try:
                kind = input_type(adb(options, "shell", "dumpsys", "input_method"))
            except subprocess.TimeoutExpired as error:
                with self.changed:
                    raise TimeoutError(f"Sampling {phase} timed out {progress(attempt)}") from error
            with self.changed:
                if self.error:
                    raise self.error
                require(self.locks == locks, "Android locked during sampling")
                if original == (self.nodes.get(node), self.focus):
                    self.record_sample(phase, node, ordinary, kind)
                    return
                require(attempt < attempts, f"Field or focus changed during dumpsys {progress(attempt)}")
                self.emit(event="sample-retry", phase=phase, attempt=attempt, seq=self.seq)

    def record_sample(self, phase, node, ordinary, kind):
        field = self.nodes[node]
        require(field["role"] in ("textField", "textArea"), "Select a field")
        if phase != "hidden-again":
            require((node == self.focus) == phase.endswith("-focused"), "Unexpected focus")
        if self.first_field is None:
            self.first_field = node
        other = self.nodes.get(ordinary)
        masked = bool(other.get("password")) if other and other["role"] in (
            "textField", "textArea") else None
        elapsed = (time.monotonic_ns() - self.first_snapshot_ns) / 1_000_000
        self.emit(event="sample", phase=phase, seq=self.seq, node=field, focus=self.focus,
                  same_id=node == self.first_field, inputType=kind, truncated=self.cut,
                  ordinary_masked=masked, since_first_snapshot_ms=elapsed)
