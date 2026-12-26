"""Measure Android callbacks on the guest's uptime clock, independent of socket latency."""

import re
import time

from launch import adb
from protocol import require


def events(args):
    lines = adb(args, "logcat", "-d", "-v", "raw", "-s", "EmulatteLab:D")
    matches = re.findall(r"(?m)^(\d+) (focus|start|restart|finish|passwordDisplay|marks|window|uncached|withLabels|withoutLabels) (\d+)$", lines)
    return [(kind, int(uptime)) for display, kind, uptime in matches
            if int(display) == args.display]


def since(args, before):
    after = events(args)
    require(after[:len(before)] == before, "Lab trace rotated or was cleared. Repeat this run.")
    return after[len(before):]


def latency(trace):
    # Events can arrive out of order. Do not manufacture a zero for a non-editor button.
    focus = [t for kind, t in trace if kind == "focus"]
    starts = [t for kind, t in trace if kind in ("start", "restart")]
    finishes = [t for kind, t in trace if kind == "finish"]
    require(len(focus) == 1, "Expected one focus event. Check the trace patch and the form.")
    return dict(start_ms=min(starts) - focus[0] if starts else None,
                finish_ms=min(finishes) - focus[0] if finishes else None,
                starts=len(starts), restarts=sum(kind == "restart" for kind, _ in trace))


class Timing:
    def __init__(self, watch):
        self.watch = watch
        self.args = watch.args
        self.typing = None
        self.ordinary = None
        self.mark_start = None
        self.page_start = None

    def observe(self, nodes, now):
        # Receipt times only. A transition coalesced on the guest is unobservable here.
        fields = [n["id"] for n in nodes.values()
                  if n.get("focused") and n["role"] in ("textArea", "textField")]
        pages = [n["id"] for n in nodes.values() if n.get("focused") and n["role"] == "web"]
        if fields and self.page_start is not None:
            self.watch.emit(event="page-focus", fields=fields,
                            observed_ms=(now - self.page_start) / 1_000_000)
        if fields or not pages:
            self.page_start = None
        elif self.page_start is None:
            self.page_start = now

    def command(self, request):
        mode = request["measure"]
        if mode == "form":
            self.form(request)
            return
        if mode == "form-end":
            self.masked("end")
            self.ordinary = None
            return
        require(self.args.adb, "Timing needs --adb SERIAL and the development trace")
        if mode == "marks":
            counts = [value for kind, value in events(self.args) if kind == "marks"]
            require(counts, "No mark counter. Check the development patches.")
            with self.watch.changed:
                require(self.watch.nodes and not self.watch.error, "No current snapshot")
                if self.mark_start is None:
                    self.mark_start = counts[-1]
                require(counts[-1] >= self.mark_start, "Guest counter reset")
                self.watch.emit(event="marks", total=counts[-1], new=counts[-1] - self.mark_start)
        elif mode == "focus":
            self.moves(request)
        elif mode == "begin":
            self.typing = events(self.args)
            require(self.typing, "Focus an editor with the development trace enabled first")
            self.watch.emit(event="typing")
        elif mode == "end":
            require(self.typing is not None, "Begin a typing interval first")
            keys = request.get("keys")
            require(type(keys) is int and keys > 0, "Supply the number of keys typed")
            trace = since(self.args, self.typing)
            self.typing = None
            restarts = sum(kind == "restart" for kind, _ in trace)
            self.watch.emit(event="typing-end", keys=keys, restarts=restarts,
                            starts=sum(kind == "start" for kind, _ in trace),
                            restarts_per_key=restarts / keys)
        else:
            raise ValueError("Unknown measurement")

    def form(self, request):
        ordinary, target = request.get("ordinary"), request.get("next")
        require(isinstance(ordinary, list) and ordinary and all(type(n) is int for n in ordinary)
                and type(target) is int and target in ordinary and len(set(ordinary)) == len(ordinary),
                "Select distinct ordinary fields including the next field")
        require(self.ordinary is None, "Finish the previous form first")
        password = request.get("password")
        with self.watch.changed:
            require(type(password) is int and password not in ordinary
                    and self.watch.nodes.get(password, {}).get("role") in ("textField", "textArea"),
                    "Choose a password field separate from the ordinary fields")
        self.focus(password)
        with self.watch.changed:
            self.ordinary = ordinary
            self.locks = self.watch.locks
        self.focus(target, settle=1)
        self.masked("one-second")

    def masked(self, phase):
        with self.watch.changed:
            require(self.ordinary and not self.watch.error and self.locks == self.watch.locks,
                    "Start an uninterrupted form measurement first")
            nodes = self.watch.nodes
            require(all(n in nodes and nodes[n]["role"] in ("textArea", "textField")
                        for n in self.ordinary), "An ordinary field disappeared or changed role")
            masked = [n for n in self.ordinary if nodes[n].get("password")]
            self.watch.emit(event="form", phase=phase, seq=self.watch.seq,
                            fields=len(self.ordinary), masked=len(masked), ids=masked)

    def focus(self, node, settle=0.5):
        if self.watch.focus != node:
            self.watch.command({"node": node, "action": "focus"})
        self.watch.wait_for(lambda: self.watch.focus == node, f"focus on node {node}")
        # Let the uncached reread happen and give a button time to finish the previous editor.
        time.sleep(settle)
        with self.watch.changed:
            require(self.watch.focus == node and not self.watch.error, "Focus moved during settling")

    def moves(self, request):
        count = request.get("moves", 50)
        require(type(count) is int and count > 0, "Expected a positive move count")
        targets = [request.get(k) for k in ("password", "next", "button")]
        with self.watch.changed:
            require(all(type(n) is int and n in self.watch.nodes for n in targets)
                    and len(set(targets)) == 3, "Choose three distinct nodes from this watch")
            roles = [self.watch.nodes[n]["role"] for n in targets]
            require(all(r in ("textArea", "textField") for r in roles[:2])
                    and roles[2] == "button", "Expected two fields and a button")
        for index in range(count):
            self.focus(targets[0])
            before = events(self.args)
            target = "next" if index % 2 == 0 else "button"
            self.focus(request[target])
            trace = since(self.args, before)
            self.watch.emit(event="move", move=index + 1, target=target, **latency(trace))
