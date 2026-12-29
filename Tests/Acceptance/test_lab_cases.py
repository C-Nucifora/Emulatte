"""Drive the automatic fixture runner over simulator sockets with synthetic Android callbacks."""

from argparse import Namespace
from contextlib import contextmanager, ExitStack, nullcontext, redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import queue
import shlex
import socket
import subprocess
import tempfile
import threading
import unittest
import uuid
from unittest.mock import Mock, patch
from urllib.request import build_opener, ProxyHandler

import lab
import lab_burst
import lab_cases
import lab_install
import lab_limits
import lab_sharing
import lab_tree
import lab_window
from sim import Simulator, Service
from sim.connections import may_ask


class CasesTest(unittest.TestCase):
    def setUp(self):
        stack = self.stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.sim = stack.enter_context(Simulator(self.root, primary=True))
        self.kind = "blank"
        self.trace = []
        self.recorders = []
        self.guest_pid = "1586"
        self.props = {"ro.debuggable": "1", "ro.build.type": "userdebug",
                      "ro.build.fingerprint": "lab", "log.tag.EmulatteLab": "INFO"}
        self.props[lab_tree.LABEL_MODE] = "INFO"
        self.start = 1
        self.original = self.sim.operation
        self.status = "ready"
        self.restart_masked = False
        self.restart_numbers = (12, 34, -4294967250)
        self.fresh_task = 13
        self.removed = False
        self.unknown_display = False
        self.background_killed = False
        self.picker = False
        self.swipe = False
        self.swipe_disabled = True
        self.other_service = False
        self.views = {}
        self.actions = []
        self.keep_focus = set()
        self.short_screen = False
        self.cut_all = False
        self.commands = []
        self.invocations = []
        for module in ("lab", "lab_cases", "lab_limits", "lab_pin", "lab_sharing", "lab_timing", "lab_tree", "lab_watch"):
            stack.enter_context(patch(module + ".adb", self.adb))
        for module in ("lab_cases", "lab_timing"):
            stack.enter_context(patch(module + ".time"))
        stack.enter_context(patch("lab_limits.open_trace", self.open_trace))
        stack.enter_context(patch.object(self.sim, "operation", self.operation))
        stack.enter_context(patch.object(self.sim, "tree", self.tree))

    def run_cases(self, *args):
        output = io.StringIO()
        with redirect_stdout(output):
            lab.main(["--runtime", str(self.root), "--adb", "test", "cases",
                      *args, "--allow-accessibility", "--allow-notifications", "--allow-temporary-pin"])
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def tree(self, peer):
        if self.sim.locked:
            peer.reply(dict(event="locked"))
            return
        if self.kind == "compose" and not peer.sequence:
            self.trace.append(f"{peer.display} window {len(self.trace) + 1}")
            if self.props["log.tag.EmulatteLab"] == "VERBOSE":
                self.trace.extend([f"{peer.display} mask 1 3 saved exact 1",
                                   f"{peer.display} mask 2 5 none ambiguous 0",
                                   f"{peer.display} mask 3 5 remembered none 1",
                                   f"{peer.display} mask 3 3 carried none 0",
                                   f"{peer.display} mask 3 3 LabOnly729 none 1",
                                   f"{peer.display + 1} mask 1 7 signal none 0"])
        nodes = []

        def add(role, label, **fields):
            idx = len(nodes) + 2
            nodes.append(dict(id=idx, role=role, bounds=[0, idx, 200, idx + 1], children=[],
                              label=label, **fields))

        focus = self.focus
        truncated = False
        if peer.display == 0:
            add("button", "lab.bin" if self.picker else "Worker", actions=["click"])
        elif self.kind in ("blank", "large"):
            add("text", "Lab ready")
        elif self.kind in ("restart", "fresh"):
            if self.status == "ready":
                add("textField", "", password=True)
                add("button", "Sign in", actions=["click"])
            elif self.status == "removed":
                pass
            elif self.status == "covered":
                add("button", "Reopen", actions=["click"])
            else:
                masked = self.restart_masked or (self.kind == "restart" and self.reconnected)
                add("text", "" if masked else "Send", password=masked)
                add("button", "Restored", actions=["click"])
            if self.status == "covered" and not peer.sequence:
                self.reconnected = True
            if self.status not in ("covered", "removed"):
                task, root, view = self.restart_numbers if self.status != "ready" else (12, 34, -4294967250)
                if self.kind == "fresh":
                    task = self.fresh_task
                pid = {"ready": 123, "restored": 456, "fresh": 789}[self.status]
                self.trace.append(f"{peer.display} identity {peer.sequence + 1} 2 {pid} {task} {root} {view}")
        elif self.kind == "tree":
            add("heading", "", value="Address", heading=True, paneTitle="Checkout",
                containerTitle="Contact details")
            add("text", "", value="Postal code")
            add("textField", "Postal code", value="123", labeledBy=3, error="Too short",
                help="Too short. Enter four digits")
            mode = self.props[lab_tree.LABEL_MODE]
            if mode == "without":
                nodes[-1].pop("labeledBy")
                nodes[-1].pop("label")
            if mode in ("with", "without") and peer.sequence == 0:
                ns = 13000 if mode == "with" else 12000
                self.trace.append(f"{peer.display} {mode}Labels {ns}")
            add("textField", "", password=True, value="••••")
            add("text", "", value="📖 Read help or terms",
                actions=[dict(id=1, label="terms"), dict(id=2, label="help")],
                links=[dict(start=16, end=21, action=1), dict(start=8, end=12, action=2)])
            add("text", "", value=self.status)
            add("text", "", value="x" * 16_384, truncated=True)
            add("switch", "Alerts", roleDescription="Changer")
            add("tab", "Delivery", roleDescription="Onglet")
        elif self.kind == "views":
            panel = self.views[peer.display]
            focus = panel.focus
            add("button", f"Count {panel.count}", actions=["click"])
            add("textField", "", value=panel.text)
            add("text", "", value=f"Lab line {peer.sequence + 1}")
            truncated = self.cut_all or (self.short_screen and panel.count == 3)
            if self.short_screen and not truncated:
                add("text", "large screen")
            read = "freshRead" if panel.count % 2 else "cachedRead"
            self.trace.extend(f"{peer.display} {row}" for row in (
                f"{read} {100 * (panel.count + 1)}", f"viewsRead {panel.views_read}",
                f"nodesSent {panel.nodes_sent}",
                f"heapKB {80_000 if panel.count == 3 else 10_000}"))
            self.trace.append("99 cachedRead 9000")
            self.trace.extend([f"{peer.display} budgetWait {peer.display * 10}",
                               f"{peer.display} readGap {peer.display * 100}",
                               "99 budgetWait 9000", "99 readGap 9000"])
        elif self.kind == "long-text":
            opened = self.status.startswith("Opened")
            add("text", "", value=self.status if opened else "Read the Terms first. " + "word " * 1_800,
                **({} if opened else dict(links=[dict(start=9, end=14, action=4)],
                                          actions=[dict(id=4, label="Terms")])))
        elif self.kind.endswith("-list"):
            add("text", f"Lab rows {self.start}")
            add("button", "Next rows", actions=["click"])
            for _ in range(5):
                add("textField", "", password=True)
        else:
            add("text", f"Lab {self.kind} {self.number}")
            add("textField", "", password=True)
            add("button", "Hide" if self.revealed else "Reveal", actions=["click"])
            add("textField", "email")
            if self.signup:
                add("textField", "name")
            add("button", "Continue")
        for n in nodes:
            n["focused"] = n["id"] == focus
        root = dict(id=1, role="window", bounds=[0, 0, 720, 1280], children=[n["id"] for n in nodes])
        peer.sequence += 1
        focus = focus if any(n["focused"] for n in nodes) else None
        peer.reply(dict(event="snapshot", seq=peer.sequence, roots=[1], focus=focus,
                        truncated=truncated, nodes=[root, *nodes]))

    def operation(self, op, request):
        if op != "a11y.action" or self.sim.locked or request["node"] == 0:
            return self.original(op, request)
        if request["display"] == 0:
            self.status = "open"
        elif self.kind == "restart":
            if self.status == "ready":
                self.status = "covered"
            elif self.status == "restored":
                self.removed = True
                self.status = "removed"
            elif self.background_killed:
                self.status = "restored"
        elif self.kind == "tree":
            if request["node"] == 6 and request["action"] == {"id": 1}:
                self.status = "Opened terms"
        elif self.kind == "long-text":
            self.assertEqual(request["action"], {"id": 4})
            self.status = "Opened terms"
        elif self.kind == "views":
            panel = self.views[request["display"]]
            self.actions.append((panel.display, request["action"], request["node"]))
            if request["action"] == "click":
                self.assertEqual(request["node"], 2)
                panel.count += 1
                if panel.count not in self.keep_focus:
                    panel.focus = request["node"]
            else:
                self.assertEqual((request["action"], request["node"]), ("focus", 3))
                if panel.count in self.keep_focus and panel.focus == request["node"]:
                    return {}  # An identical tree produces no frame.
                panel.focus = request["node"]
        elif request["action"] == "focus":
            self.focus = request["node"]
            if self.focus == 3 and self.unknown_display is not None:
                self.trace.append(f"{request['display']} passwordDisplay {int(self.unknown_display)}")
            self.trace.append(f"{request['display']} focus {len(self.trace)}")
            if self.focus != 6:
                self.trace.append(f"{request['display']} start {len(self.trace)}")
        elif self.kind.endswith("-list"):
            self.start += 5
            self.trace.append(f"{request['display']} marks {self.start + 4}")
        else:
            self.revealed = not self.revealed
        self.sim.refresh_trees()
        return {}

    def open_trace(self, args):
        # Reproduce logcat replay and a stale reading from a different process.
        lines = queue.SimpleQueue()
        stream = Mock()
        stream.stdout.__iter__ = Mock(return_value=iter(lines.get, None))
        stream.terminate.side_effect = lambda: lines.put(None)
        stream.lines = lines
        stream.offset = 0
        self.recorders.append(stream)
        return stream

    def adb(self, args, command, *parts):
        self.invocations.append(["adb", "-s", args.adb, command, *parts])
        self.commands.append(parts)
        if parts == ("pidof", lab_limits.GUEST):
            return self.guest_pid
        if parts[:5] == ("log", "-p", "i", "-t", "EmulatteMeasure"):
            stream = self.recorders[-1]
            for msg in self.trace[stream.offset:]:
                stream.lines.put(f"12-27 08:41:20.347  1586  6809 D EmulatteLab: {msg}\n")
            stream.offset = len(self.trace)
            stream.lines.put(f"12-27 08:41:20.347  1000  6809 I EmulatteMeasure: {parts[-1]}\n")
            stream.lines.put(f"12-27 08:41:20.348  1599  6809 D EmulatteLab: {args.display} heapKB 99888\n")
            return ""
        if parts[:2] == ("settings", "get"):
            if self.other_service:
                return "example/.Other"
            return lab_sharing.BRIDGE if self.sim.watchers.get("a11y.connect") else "null"
        if parts[:2] == ("settings", "delete"):
            with self.sim.lock:
                self.sim.accessibility_revision = str(uuid.uuid4())
                self.sim.faults.add("revoked")
                self.sim.emit("a11y.connect", event="revoked")
                self.sim.watchers["a11y.connect"].clear()
            return "Deleted 1 rows"
        if parts[:2] == ("wm", "dismiss-keyguard"):
            self.swipe = self.sim.locked = False
            return ""
        if parts[0].startswith("CLASSPATH="):
            if parts[-1] == "show":
                self.swipe = True
                self.sim.locked = not self.swipe_disabled
            return "swipe" if self.swipe else "hidden"
        if parts == ("am", "kill", "--user", "0", lab_cases.PACKAGE):
            self.assertEqual(self.status, "covered")
            self.background_killed = True
            return ""
        if parts == ("pidof", lab_cases.PACKAGE, "||", "true"):
            return "" if self.background_killed else "123"
        if parts[:2] == ("am", "get-current-user"):
            return "0"
        if parts[:3] == ("cmd", "overlay", "lookup"):
            return str(self.swipe_disabled).lower()
        if parts[:2] == ("locksettings", "get-disabled"):
            return str(self.swipe_disabled).lower()
        if parts[:2] == ("locksettings", "verify"):
            return "Lock credential verified successfully"
        if parts[0] == "setprop":
            self.props[parts[1]] = parts[2]
            return ""
        if parts[0] == "getprop":
            return self.props[parts[1]]
        if parts[:2] == ("pm", "path"):
            return "package:/data/app/fixture/base.apk"
        if parts[:2] == ("am", "start"):
            if "case" in parts:
                self.kind = parts[parts.index("case") + 1]
                self.revealed = parts[parts.index("revealed") + 1] == "true"
                self.signup = parts[parts.index("signup") + 1] == "true"
                self.number = int(parts[parts.index("form") + 1])
                self.focus = 3 if self.kind not in ("blank", "large") else None
                self.start = 1
                if self.kind == "restart":
                    self.status = "ready"
                    self.background_killed = self.reconnected = self.removed = False
                if self.kind == "fresh":
                    self.assertTrue(self.removed)
                    self.status = "fresh"
                if self.kind == "views":
                    self.assertEqual(parts[parts.index("animated") + 1], "true")
                    if len(self.sim.screens) == 1:
                        self.views.clear()
                    display = int(parts[parts.index("--display") + 1])
                    for panel in self.sim.screens.values():
                        panel.editor = panel.display == display
                        if panel.editor:
                            self.views[display] = panel
                            panel.views_read, panel.nodes_sent = {
                                ("--ez", "grouped", "true"): (2455, 2403),
                                ("--ez", "mixedViews", "true"): (2453, 2403),
                                ("--ez", "nestedViews", "true"): (2155, 1604),
                            }.get(parts[-3:], (2404, 2403))
                            panel.count, panel.focus = 0, 3
                            panel.package, panel.text = lab_cases.PACKAGE, ""
                if self.kind == "blank":
                    self.trace = [f"{args.display} marks 0"]
                self.sim.refresh_trees()
            return "Status: ok"
        if parts[:2] == ("dumpsys", "meminfo"):
            used = 40_000 + 1_000 * len(self.sim.watchers["a11y.watch"])
            return f"  Native Heap  1 2 3\n  Dalvik Heap  9 8 7 6 196608 {used} 500\n  Dalvik Other 1 2\n"
        if parts[:2] == ("input", "-d") and self.kind == "views":
            panel = self.views[int(parts[2])]
            self.assertEqual(panel.focus, 3)
            panel.text += parts[-1]
            self.sim.refresh_trees()
            return ""
        if command == "logcat" and ("-c" in parts or "-G" in parts):
            self.fail("A lab measurement must not clear or resize Android logs")
        if parts[0] == "dumpsys":
            return "mInputStarted=true\nmInputEditorInfo:\n  inputType=0x81"
        if parts[0] == "-d":
            return "\n".join(self.trace)
        if parts[:2] == ("input", "keyevent"):
            self.sim.locked = parts[-1] == "KEYCODE_SLEEP"
        if parts[:2] == ("am", "broadcast"):
            op = parts[parts.index("op") + 1]
            if op == "post":
                n = int(parts[-1])
                if not self.sim.locked:
                    self.sim.emit("notifications.watch", event="posted", id=str(n),
                                  package=lab_cases.PACKAGE, text=f"Synthetic notification {n}")
                    peer, = self.sim.watchers["notifications.watch"]
                    peer.posts[str(n)] = False
            if op == "pick":
                self.picker = True
                self.sim.refresh_trees()
            if op == "write":
                self.status = "written"
            if op == "retry":
                self.status = "blocked"
            return f'Broadcast completed: result=0, data="{self.status}"'
        return ""

    def preview(self, *options):
        output = io.StringIO()
        with patch("lab.connect", side_effect=AssertionError), \
                patch("subprocess.Popen", side_effect=AssertionError), redirect_stdout(output):
            lab.main(["--adb", "test", "cases", *options, "--dry-run"])
        self.assertFalse(self.invocations)
        return output.getvalue()

    def test_preview_needs_no_device_and_includes_pin_cleanup(self):
        preview = self.preview()
        for case in lab_cases.CASES:
            self.assertIn("# Case " + case, preview)
        for text in ("reverse --remove", "shell -T", "locksettings set-pin", "trap cleanup",
                     "locksettings clear", "wm dismiss-keyguard", "disallow_listener"):
            self.assertIn(text, preview)
        self.assertNotIn("locksettings set-pin", self.preview("fields"))
        setup = Path(__file__).resolve().parents[1] / "Lab/install.md"
        instructions = setup.read_text().split("All seven cases")[0].replace('"$SERIAL"', "test")
        for row in preview.splitlines():
            if row.startswith("# adb ") and " getprop ro." not in row:
                self.assertIn(row[2:], instructions)

    def test_preview_matches_simulated_commands(self):
        for case in ("fields", "nested", "timing", "forms", "lists"):
            self.invocations.clear()
            plan = self.preview(case)
            self.run_cases(case)
            panel = next(cmd[cmd.index("--display") + 1] for cmd in self.invocations
                         if "--display" in cmd)
            plan = plan.replace("<panel>", panel).replace("<previous>", "INFO")
            self.assertEqual([shlex.split(row) for row in plan.splitlines()
                              if row.startswith("adb ")], self.invocations)

    def test_reconnect_waits_for_previous_session_to_leave(self):
        # Model the guest seeing EOF after the client's next status request.
        pending = []
        active = self.sim.watchers.setdefault("a11y.connect", set())

        class Closing(set):
            def discard(self, peer):
                if peer in self:
                    pending.append((peer, 2))

        self.sim.watchers["a11y.connect"] = Closing(active)
        original = self.sim.operation

        def operation(op, request):
            if op == "a11y.status" and pending:
                answer = original(op, request)
                peer, polls = pending.pop()
                if polls > 1:
                    pending.append((peer, polls - 1))
                else:
                    set.discard(self.sim.watchers["a11y.connect"], peer)
                return answer
            return original(op, request)

        with patch.object(self.sim, "operation", operation):
            self.run_cases("nested")
        self.assertFalse(self.sim.watchers["a11y.connect"])
        self.assertEqual(self.sim.operations.count("a11y.connect"), 2)

    def test_failed_case_waits_for_its_closed_session(self):
        cases = lab_cases.Cases(Mock(), Namespace(), Mock())
        with patch("lab_cases.Watch") as watch:
            def connect(stack):
                stack.callback(watch().socket_closed)
                return nullcontext()

            watch().live.side_effect = connect
            with self.assertRaisesRegex(ValueError, "case failed"):
                with cases.live():
                    raise ValueError("case failed")
            self.assertEqual([call[0] for call in watch().method_calls],
                             ["live", "socket_closed", "wait_closed"])

    def test_dead_guest_does_not_hide_the_case_failure(self):
        cases = lab_cases.Cases(Mock(), Namespace(), Mock())
        with patch("lab_cases.Watch") as watch:
            watch().wait_closed.side_effect = EOFError("guest exited")
            with self.assertRaisesRegex(ValueError, "original failure"):
                with cases.live():
                    raise ValueError("original failure")
            watch().wait_closed.assert_called_once_with()
            with self.assertRaisesRegex(EOFError, "guest exited"):
                with cases.live():
                    pass

    def test_fields_nested_reconnect_and_typing(self):
        for case in ("fields", "nested", "timing"):
            rows = self.run_cases(case)
            self.assertIn(dict(case=case, event="complete"),
                          [dict(case=r.get("case"), event=r.get("event")) for r in rows])
            self.assertFalse(self.sim.screens)
            self.assertIn(("setprop", "log.tag.EmulatteLab", "INFO"), self.commands)
            if case == "timing":
                self.assertEqual(sum(r.get("event") == "move" for r in rows), 50)
            if case == "nested":
                self.assertTrue(any(r.get("event") == "reconnect" for r in rows))

    def test_revealed_matrix_and_missing_browser_are_reported_separately(self):
        with patch.object(lab_cases, "browser_page", return_value=nullcontext((None, None, None))):
            rows = self.run_cases("revealed")
        observed = [(r["fixture"], r["animated"]) for r in rows if r.get("event") == "initial"]
        self.assertEqual(observed, [(kind, animated) for kind in ("native", "compose", "web")
                                    for animated in (False, True)])
        self.assertEqual([r["fixture"] for r in rows if r.get("event") == "unavailable"], ["browser"])
        self.assertTrue(self.background_killed)
        restarts = [r for r in rows if r.get("event") == "process-restart"]
        self.assertEqual([(r["reconnect"], r["masked"]) for r in restarts], [(False, []), (True, [2])])
        for row in restarts:
            for key in ("task", "root", "view"):
                self.assertEqual(row["before"][key], row["after"][key])
            self.assertNotEqual(row["before"]["pid"], row["after"]["pid"])
        recovery, = [r for r in rows if r.get("event") == "fresh-task"]
        self.assertTrue(recovery["readable"] and not recovery["masked"])
        self.assertNotEqual(recovery["before"]["task"], recovery["after"]["task"])

        reconnect = [r for r in rows if r.get("event") == "reconnect"]
        self.assertEqual([r["animated"] for r in reconnect], [False, True])
        for row in reconnect:
            self.assertTrue(row["masked"] and not row["ordinary_masked"])
            self.assertEqual((row["focus"], row["seq"]), (5, 1))
        for animated in (False, True):
            sample = [r for r in rows if r.get("event") == "sample" and r["fixture"] == "compose"
                      and r["animated"] == animated and r["watch"] == "reconnect"]
            self.assertEqual([r["phase"] for r in sample], ["revealed-unfocused", "revealed-focused",
                                                           "revealed-unfocused", "hidden-again"])
            windows = [r["windows"] for r in rows if r.get("event") == "registration"
                       and r["animated"] == animated]
            self.assertEqual(len(windows), 2)
            self.assertNotEqual(*windows)
            for watch in ("initial", "reconnect"):
                reasons = [(r["seq"], r["node"], r["source"], r["editor"], r["focused"])
                           for r in rows if r.get("event") == "mask" and r["animated"] == animated
                           and r["watch"] == watch]
                self.assertEqual(reasons, [(1, 3, "saved", "exact", True),
                                           (2, 5, "none", "ambiguous", False),
                                           (3, 5, "remembered", "none", True),
                                           (3, 3, "carried", "none", False)])
        self.assertNotIn("LabOnly729", json.dumps(rows))
        self.assertEqual(self.props["log.tag.EmulatteLab"], "INFO")

    def test_compose_trace_restores_tag_on_failure(self):
        def inspect(kind, *args):
            if kind == "compose":
                self.assertEqual(self.props["log.tag.EmulatteLab"], "VERBOSE")
                raise ValueError("simulated interruption")

        with patch.object(lab_cases.Cases, "inspect", side_effect=inspect):
            with self.assertRaisesRegex(ValueError, "simulated interruption"):
                self.run_cases("revealed")
        self.assertEqual(self.props["log.tag.EmulatteLab"], "INFO")

    def test_restarted_process_must_not_inherit_a_password_label(self):
        self.restart_masked = True
        with self.assertRaisesRegex(ValueError, "Reopened task"):
            self.run_cases("revealed")

    def test_restart_needs_the_same_task_root_and_view(self):
        for i in range(3):
            numbers = list(self.restart_numbers)
            numbers[i] += 1
            with patch.object(self, "restart_numbers", numbers), self.assertRaisesRegex(
                    ValueError, "numbers differ, nothing proven"):
                self.run_cases("revealed")

    def test_recovery_needs_a_new_task(self):
        self.fresh_task = 12
        with self.assertRaisesRegex(ValueError, "same task"):
            self.run_cases("revealed")

    def test_unknown_display_counts_only_new_password_reports(self):
        for unknown in (True, False):
            self.unknown_display = unknown
            rows = self.run_cases("fields")
            row, = [r for r in rows if r.get("event") == "unknown-display"]
            self.assertGreater(row["reports"], 0)
            self.assertEqual(row["unknown"], row["reports"] if unknown else 0)

    def test_unknown_display_requires_a_password_report(self):
        self.unknown_display = None
        with patch.object(lab_cases, "browser_page", return_value=nullcontext((None, None, None))):
            for case in ("fields", "revealed"):
                with self.subTest(case=case), self.assertRaisesRegex(ValueError, "No password editor reports"):
                    self.run_cases(case)
                self.assertFalse(self.sim.screens)

    def test_samples_identify_ambiguous_masking_and_time_since_first_snapshot(self):
        rows = self.run_cases("nested")
        samples = [r for r in rows if r.get("event") == "sample"]
        self.assertTrue(samples)
        for sample in samples:
            self.assertIs(sample["ordinary_masked"], False)
            self.assertIs(sample["truncated"], False)
            self.assertGreaterEqual(sample["since_first_snapshot_ms"], 0)
        self.assertNotIn("email", json.dumps(samples))

    def test_sample_reports_cut_tree_and_masked_ordinary_field(self):
        emit = Mock()
        watch = lab.Watch(Mock(), Namespace(command="field", adb="test"), emit)
        watch.first_snapshot_ns = 10_000_000
        watch.seq, watch.cut, watch.focus = 3, True, 3
        watch.nodes = {i: dict(id=i, role="textField", password=True) for i in (3, 5)}
        with patch("lab_watch.time.monotonic_ns", return_value=512_000_000):
            watch.sample("revealed-focused", 3, 5)
        row = emit.call_args.kwargs
        self.assertTrue(row["ordinary_masked"] and row["truncated"])
        self.assertEqual(row["since_first_snapshot_ms"], 502)

    def test_fixture_retries_only_unstable_samples_within_one_deadline(self):
        args = Namespace(command="field", adb="test", timeout=10, fixture=True)
        emit = Mock()
        watch = lab.Watch(Mock(), args, emit)
        watch.first_snapshot_ns = 1
        watch.seq, watch.focus = 1, 3
        watch.nodes = {3: dict(id=3, role="textField", password=True)}
        attempts = []

        def changing(options, *command):
            attempts.append(options.timeout)
            if len(attempts) == 1:
                watch.seq += 1
                watch.nodes[3] = dict(watch.nodes[3], selected=True)
            return "mInputStarted=false"

        with patch("lab_watch.adb", changing):
            watch.sample("revealed-focused", 3)
        self.assertEqual(len(attempts), 2)
        self.assertLessEqual(attempts[1], attempts[0])
        self.assertEqual(emit.call_args.kwargs["seq"], 2)

        def unstable(options, *command):
            watch.seq += 1
            watch.focus = None if watch.focus else 3
            return "mInputStarted=false"

        with patch("lab_watch.adb", side_effect=unstable) as dump:
            with self.assertRaisesRegex(ValueError, "3 attempts.*seq=5"):
                watch.sample("revealed-focused", 3)
            self.assertEqual(dump.call_count, 3)

        def locked(options, *command):
            watch.locks += 1
            return "mInputStarted=false"

        with patch("lab_watch.adb", side_effect=locked) as dump:
            with self.assertRaisesRegex(ValueError, "locked"):
                watch.sample("revealed-focused", 3)
            self.assertEqual(dump.call_count, 1)

    def test_fixture_timeout_reports_dumps_started(self):
        args = Namespace(command="field", adb="test", timeout=10, fixture=True)
        watch = lab.Watch(Mock(), args, Mock())
        watch.seq, watch.focus = 4, 5
        watch.nodes = {3: dict(id=3, role="textField")}

        def changed(*args):
            watch.seq += 1
            watch.nodes[3] = dict(watch.nodes[3], selected=True)
            return "mInputStarted=false"

        with patch("lab_watch.time.monotonic", side_effect=[0, 1, 10]), \
                patch("lab_watch.adb", side_effect=changed) as dump:
            with self.assertRaisesRegex(TimeoutError, "1 attempt.*seq=5 focus=5"):
                watch.sample("hidden-again", 3)
            self.assertEqual(dump.call_count, 1)

        with patch("lab_watch.adb", side_effect=subprocess.TimeoutExpired("adb", 10)) as dump:
            with self.assertRaisesRegex(TimeoutError, "1 attempt.*seq=5 focus=5"):
                watch.sample("hidden-again", 3)
            self.assertEqual(dump.call_count, 1)

    def test_manual_field_does_not_retry_a_focus_change(self):
        watch = lab.Watch(Mock(), Namespace(command="field", adb="test"), Mock())
        watch.nodes = {3: dict(id=3, role="textField")}

        def changed(*args):
            watch.focus = 3
            return "mInputStarted=false"

        with patch("lab_watch.adb", side_effect=changed) as dump:
            with self.assertRaisesRegex(ValueError, "1 attempt,"):
                watch.sample("hidden-again", 3)
            self.assertEqual(dump.call_count, 1)

    def test_fixture_steps_exclude_other_runs_displays_and_text(self):
        trace = ("7 fixture compose\n7 fixture hidden\n7 fixture compose\n7 fixture revealed\n"
                 "7 fixture click\n8 fixture hidden\n7 fixture LabOnly729\n7 start 700")
        with patch("lab_cases.adb", return_value=trace):
            self.assertEqual(lab_cases.fixture_trace(Namespace(display=7), "compose"),
                             ["compose", "revealed", "click"])
            self.assertEqual(lab_cases.fixture_trace(Namespace(display=7), "nested"), [])

    def test_timeout_after_hide_has_structure_without_editor_text(self):
        watch = lab.Watch(Mock(), Namespace(timeout=0, display=7), Mock())
        watch.seq = 4
        watch.focus = 5
        watch.nodes = {
            3: dict(id=3, role="textField", bounds=[1, 2, 3, 4], value="LabOnly729"),
            4: dict(id=4, role="button", bounds=[4, 5, 6, 7], label="Hide", actions=["click"]),
            5: dict(id=5, role="textField", bounds=[7, 8, 9, 10], hint="private", focused=True),
        }
        cases = lab_cases.Cases(None, None, Mock())
        with self.assertRaises(TimeoutError) as error:
            cases.toggle(watch, "Hide")
        message = str(error.exception)
        for expected in ("Reveal after Hide", '"seq": 4', '"focus": 5', '"Hide": 4',
                         '"bounds": [1, 2, 3, 4]'):
            self.assertIn(expected, message)
        self.assertNotIn("LabOnly729", message)
        self.assertNotIn("private", message)

    def test_browser_runs_without_earlier_fixtures(self):
        self.assertNotIn(".LabActivity", self.preview("browser"))
        with patch.object(lab_cases, "browser_page", return_value=nullcontext((None, None, None))):
            rows = self.run_cases("browser")
        self.assertIn("unavailable", [r.get("event") for r in rows])
        self.assertNotIn("initial", [r.get("event") for r in rows])

    def test_fifty_forms_and_both_thousand_entry_lists(self):
        rows = self.run_cases("forms")
        self.assertEqual([r["fields"] for r in rows if r.get("event") == "forms"], [75, 75])
        rows = self.run_cases("lists")
        self.assertEqual([r["new"] for r in rows if r.get("event") == "marks"], [0, 1000] * 2)

    def panel_fixture(self, change=None):
        package = lab_cases.PACKAGE
        self.sim.app = dict(package=package, activity=package + ".LabActivity", label="Lab")

        def tree(peer):
            # IDs belong to this watch. Start without focus so both actions must reach it.
            if not peer.sequence:
                self.focus = None
            first = 10 * len(self.sim.launches)
            nodes = [
                dict(role="window", children=list(range(first + 1, first + 5))),
                dict(role="text", value="Lab native 0"),
                dict(role="textField", password=True, value="••••"),
                dict(role="button", label="Reveal", actions=["click"]),
                dict(role="textField", value="user0@example.test"),
            ]
            for i, node in enumerate(nodes):
                node.update(id=first + i, bounds=[0, i, 200, i + 1], focused=first + i == self.focus)
                node.setdefault("children", [])
            peer.sequence += 1
            frame = dict(event="snapshot", seq=peer.sequence, focus=self.focus,
                         roots=[first], nodes=nodes, truncated=False)
            if change:
                change(len(self.sim.launches), frame)
            peer.reply(frame)

        self.sim.tree = tree
        self.output = io.StringIO()

    def panel_reopen(self):
        with redirect_stdout(self.output), patch("subprocess.Popen", side_effect=AssertionError):
            lab.main(["--runtime", str(self.root), "--adb", "test", "cases", "panel-reopen",
                      "--allow-accessibility"])

    def test_panel_reopen_uses_the_launcher_and_two_fresh_watches(self):
        self.assertNotIn("panel-reopen", lab_cases.CASES)
        plan = self.preview("panel-reopen")
        for command in ("force-stop", "am kill", "am start", "locksettings", "reboot", "setprop"):
            self.assertNotIn(command, plan)
        self.panel_fixture()
        self.panel_reopen()
        self.assertEqual([shlex.split(line) for line in plan.splitlines() if line.startswith("adb ")],
                         self.invocations)
        self.assertEqual([cmd for cmd in self.sim.commands if cmd.startswith("display ")],
                         ["display 1 720 1280 60", "display 1 off"] * 2)
        # Closing the last app window leaves the manager's grant alive.
        self.assertEqual(self.sim.operations.count("a11y.connect"), 1)
        self.assertEqual(self.sim.operations.count("a11y.watch"), 2)
        self.assertEqual(self.sim.operations.count("a11y.action"), 4)
        self.assertFalse(self.sim.screens or self.sim.watchers["a11y.connect"])
        rows = [json.loads(line) for line in self.output.getvalue().splitlines()]
        self.assertEqual([row["event"] for row in rows], ["panel-fields", "panel-fields", "complete"])
        for row in rows:
            self.assertTrue(all(type(v) in (int, bool) for k, v in row.items() if k not in ("event", "case")))
        self.assertEqual([row["display"] for row in rows[:2]], self.sim.launches)
        self.assertNotEqual(*self.sim.launches)
        for i, row in enumerate(rows[:2], 1):
            self.assertIs(row["reopened"], i == 2)
            self.assertEqual((row["password"], row["ordinary"], row["focus"]),
                             (10 * i + 2, 10 * i + 4, 10 * i + 4))
            self.assertTrue(row["password_masked"] and row["ordinary_readable"])
            self.assertFalse(row["initial_ordinary_masked"] or row["ordinary_masked"])
            self.assertEqual((row["app_pid"], row["guest_pid"]), (123, 1586))

    def test_panel_reopen_allows_a_temporary_mask_during_password_focus(self):
        def initial(panel, frame):
            if frame["seq"] == 1:
                password = frame["nodes"][2]
                password["focused"] = True
                frame["focus"] = password["id"]
                frame["nodes"][-1].update(password=True, value="••••")

        self.panel_fixture(initial)
        self.panel_reopen()
        before, after, done = map(json.loads, self.output.getvalue().splitlines())
        for row in (before, after):
            self.assertTrue(row["initial_ordinary_masked"] and not row["ordinary_masked"])
        self.assertEqual(done["event"], "complete")
        self.assertEqual(self.sim.operations.count("a11y.action"), 2)

    def test_panel_reopen_reports_recovery_and_persistent_masking(self):
        def mask(panel, frame):
            if panel == 1 or frame["seq"] == 1 or persistent:
                frame["nodes"][-1].update(password=True, value="••••")

        for persistent in (False, True):
            with self.subTest(persistent=persistent):
                self.sim.launches.clear()
                self.panel_fixture(mask)
                with self.assertRaisesRegex(ValueError, "ordinary field"):
                    self.panel_reopen()
                before, after = map(json.loads, self.output.getvalue().splitlines())
                self.assertTrue(before["ordinary_masked"] and after["initial_ordinary_masked"])
                self.assertIs(after["ordinary_masked"], persistent)
                self.assertIs(after["ordinary_readable"], not persistent)
                self.assertFalse(self.sim.screens or self.sim.watchers["a11y.connect"])

    def test_panel_reopen_rejects_a_changed_process(self):
        for package in (lab_cases.PACKAGE, lab_limits.GUEST):
            def restarted(args, command, *parts):
                if parts[:2] == ("pidof", package) and len(self.sim.launches) == 2:
                    return "765"
                return self.adb(args, command, *parts)

            with self.subTest(package=package), patch("lab_cases.adb", restarted):
                self.sim.launches.clear()
                self.panel_fixture()
                with self.assertRaisesRegex(ValueError, "process"):
                    self.panel_reopen()
                self.assertNotIn("complete", self.output.getvalue())
                self.assertFalse(self.sim.screens or self.sim.watchers["a11y.connect"])

    def test_panel_reopen_fails_closed_without_printing_the_tree(self):
        def damage(panel, frame):
            if problem == "ambiguous" and frame["seq"] == 3:
                frame["nodes"][2]["focused"] = True
                return
            if panel == 2 and frame["seq"] == 1:
                if problem == "cut":
                    frame["truncated"] = True
                elif problem == "unmasked":
                    frame["nodes"][2].pop("password")
                elif problem == "missing":
                    frame["nodes"][-1].pop("value")
                else:
                    frame["nodes"][1]["help"] = "LabOnly729"

        for problem in ("cut", "unmasked", "exposed", "missing", "ambiguous"):
            with self.subTest(problem=problem):
                self.sim.launches.clear()
                self.panel_fixture(damage)
                with self.assertRaises(ValueError) as caught:
                    self.panel_reopen()
                report = self.output.getvalue() + str(caught.exception)
                for text in ('"complete"', "LabOnly729", "example.test", "••", "Lab native"):
                    self.assertNotIn(text, report)
                self.assertFalse(self.sim.screens or self.sim.watchers["a11y.connect"])

    def test_panel_reopen_needs_consent_before_creating_a_panel(self):
        self.panel_fixture()
        with self.assertRaisesRegex(ValueError, "allow-accessibility"):
            lab.main(["--runtime", str(self.root), "--adb", "test", "cases", "panel-reopen"])
        self.sim.faults.add("revoked")
        with self.assertRaisesRegex(ValueError, "revoked"):
            self.panel_reopen()
        self.assertEqual(self.sim.generation, 0)
        self.assertNotIn("a11y.connect", self.sim.operations)

    def test_panel_reopen_refuses_a_reused_display_id(self):
        command = self.sim.command

        def reuse(line):
            if self.sim.launches and line.startswith("display 1 720 "):
                self.sim.generation -= 1
            return command(line)

        self.panel_fixture()
        with patch.object(self.sim, "command", reuse), self.assertRaisesRegex(ValueError, "reused"):
            self.panel_reopen()
        self.assertEqual(len(self.sim.launches), 1)
        self.assertFalse(self.sim.screens)

    def test_panel_reopen_leaves_a_replacement_panel_alone(self):
        def replace(panel, frame):
            if panel == 2 and frame["seq"] == 3:
                self.sim.screens[1].display += 1

        self.panel_fixture(replace)
        with self.assertRaisesRegex(ValueError, "Display ID or port changed"):
            self.panel_reopen()
        self.assertEqual(self.sim.commands.count("display 1 off"), 1)
        self.assertNotEqual(self.sim.screens[1].display, self.sim.launches[-1])
        self.assertFalse(self.sim.watchers["a11y.connect"])
        self.assertNotIn('"complete"', self.output.getvalue())

    def test_android_switch_revokes_until_explicit_approval(self):
        self.assertIn("settings delete secure enabled_accessibility_services", self.preview("service-off"))
        rows = self.run_cases("service-off")
        result, = [r for r in rows if r.get("event") == "service-off"]
        self.assertFalse(result["enabled"])
        self.assertTrue(result["revoked"] and result["stale_refused"])
        with self.assertRaisesRegex(ValueError, "Sharing was revoked"):
            self.run_cases("fields")

    def test_android_switch_never_removes_another_service(self):
        self.other_service = True
        with self.assertRaisesRegex(ValueError, "Start with no Android"):
            self.run_cases("service-off")
        self.assertFalse(any(parts[:2] == ("settings", "delete") for parts in self.commands))

    def test_swipe_reports_the_stock_exception_and_the_swipe_policy(self):
        self.assertIn("SwipeLock show", self.preview("swipe"))
        for self.swipe_disabled, expected in ((True, "allowed"), (False, "paused")):
            rows = self.run_cases("swipe")
            self.assertEqual([r["sharing"] for r in rows if r.get("event") == "swipe"], [expected])
            self.assertFalse(self.swipe or self.sim.locked)

    def test_swipe_reports_hidden_after_show(self):
        def hidden(args, command, *parts):
            if parts[0].startswith("CLASSPATH="):
                return "hidden"
            return self.adb(args, command, *parts)

        with patch("lab_sharing.adb", hidden), patch("lab_sharing.time") as clock:
            clock.monotonic.side_effect = [0, 0, 11, 12]
            rows = self.run_cases("swipe")
            row, = [r for r in rows if r.get("event") == "swipe"]
            self.assertEqual(row["verdict"], "swipe lock screen unreachable on this image: "
                             "lock screen disabled by default")
            self.assertTrue(row["disabled_by_default"] and row["disabled"])
            self.assertNotIn("sharing", row)
            self.swipe_disabled = False
            clock.monotonic.side_effect = [0, 0, 11, 12]
            with self.assertRaisesRegex(TimeoutError, "swipe.*last=hidden.*show=True.*disabled=false"):
                self.run_cases("swipe")
        self.assertFalse(any(cmd[:2] == ("locksettings", "set-disabled") for cmd in self.commands))
        self.assertIn(("wm", "dismiss-keyguard"), self.commands)

    def test_swipe_dismisses_on_failure(self):
        with patch("lab_sharing.watch", side_effect=ValueError("lost watch")):
            with self.assertRaisesRegex(ValueError, "lost watch"):
                self.run_cases("swipe")
        self.assertFalse(self.swipe or self.sim.locked)

    def test_tree_checks_every_detail_and_activates_the_matching_action(self):
        self.assertIn("French Compose roles", self.preview("tree"))
        rows = self.run_cases("tree")
        report, = [r for r in rows if r.get("event") == "tree"]
        self.assertEqual(report["links"], 2)
        self.assertEqual(self.sim.operations.count("a11y.connect"), 1)
        self.assertEqual(self.sim.operations.count("a11y.watch"), 3)
        self.assertEqual(report["snapshot_with_labels_ns"], 13000)
        self.assertEqual(report["snapshot_without_labels_ns"], 12000)
        self.assertEqual(self.props[lab_tree.LABEL_MODE], "INFO")
        self.assertTrue(report["activated"] and report["masked"])
        self.assertNotIn("Postal code", json.dumps(rows))

    def test_tree_rejects_missing_timing_and_restores_the_mode(self):
        with patch.object(lab_tree, "since", return_value=[]):
            with self.assertRaisesRegex(ValueError, "fresh guest snapshot timing"):
                self.run_cases("tree")
        self.assertEqual(self.props[lab_tree.LABEL_MODE], "INFO")

    def test_tree_rejects_wrong_ranges_and_password_details(self):
        original = lab_tree.check_tree
        for node, changes, message in (
                (10, {"roleDescription": "Tab"}, "roleDescription"),
                (4, {"labeledBy": 42}, "labeledBy"),
                (6, {"links": []}, "inline links"),
                (5, {"error": "private"}, "Password metadata")):
            def corrupt(nodes):
                nodes[node].update(changes)
                return original(nodes)

            with self.subTest(message=message), patch.object(lab_tree, "check_tree", corrupt):
                with self.assertRaisesRegex(ValueError, message):
                    self.run_cases("tree")

    def test_limits_measures_one_window_and_fifteen(self):
        preview = self.preview("limits")
        self.assertIn("--es case views", preview)
        self.assertIn("dumpsys meminfo org.local.emulatte.guest", preview)
        self.assertNotIn("logcat -c", preview)
        self.assertNotIn("logcat -G", preview)
        self.assertIn("EmulatteMeasure:I", preview)
        rows = self.run_cases("limits")
        self.assertNotIn("text.attach", self.sim.operations)
        self.assertEqual(len(self.recorders), 2)
        for stream in self.recorders:
            stream.terminate.assert_called_once()
            stream.wait.assert_called_once()
        self.assertIn("long-link-opened", [r.get("event") for r in rows])
        self.assertNotIn("Terms", json.dumps(rows))
        one, many = [r for r in rows if r.get("event") == "limits"]
        self.assertEqual((one["windows"], many["windows"]), (1, 15))
        self.assertEqual((one["heap_kb"], many["heap_kb"]), (80_000, 80_000))
        self.assertEqual((one["nodes"], len(many["nodes"]), many["cut"]), ([4], 15, 0))
        for report in (one, many):
            for key in ("click_ms", "focus_ms", "typing_ms"):
                self.assertEqual(report[key]["count"], lab_limits.SAMPLES)
            self.assertEqual(report["already_focused"], 0)
            self.assertNotIn("commit_ms", report)
            self.assertNotIn("applied_ms", report)
            # Another display's reads must not count.
            self.assertLessEqual(report["cachedRead"]["largest"], 1_100)
            self.assertLessEqual(report["freshRead"]["largest"], 1_000)
            self.assertEqual(report["viewsRead"]["largest"], 2_404)
            display = report["active"]["display"]
            self.assertEqual(report["active"]["budgetWait"]["largest"], display * 10)
            self.assertEqual(report["active"]["readGap"]["largest"], display * 100)
        self.assertGreater(many["budgetWait"]["largest"], many["active"]["budgetWait"]["largest"])
        self.assertEqual([d["port"] for d in self.sim.displays()], [0])

    def test_limits_excludes_unchanged_focus_but_still_asks_android_to_select_the_window(self):
        wait_for = lab_limits.Screen.wait_for

        def check_wait(screen, predicate, expected):
            if expected == "focus after click" and self.views[screen.args.display].count in self.keep_focus:
                self.assertTrue(predicate(), "No new snapshot is coming")
            return wait_for(screen, predicate, expected)

        for case, run in (("limits", lambda: self.run_cases("limits")), ("mac-commit", self.mac_commits)):
            for unchanged in (1, lab_limits.SAMPLES):
                self.status = "ready"
                self.keep_focus = set(range(1, unchanged + 1))
                self.actions.clear()
                with self.subTest(case=case, unchanged=unchanged), patch.object(lab_limits, "WINDOWS", 1), \
                        patch.object(lab_limits.Screen, "wait_for", check_wait):
                    rows = [row for row in run() if row.get("event") == case]
                    self.assertEqual(len(rows), 2)
                    self.assertEqual(sum(action == "focus" for _, action, _ in self.actions),
                                     2 * lab_limits.SAMPLES)
                    for report in rows:
                        self.assertEqual(report["already_focused"], unchanged)
                        if unchanged == lab_limits.SAMPLES:
                            self.assertIsNone(report["focus_ms"])
                        else:
                            self.assertEqual(report["focus_ms"]["count"], lab_limits.SAMPLES - unchanged)
                        key = "commit_ms" if case == "mac-commit" else "typing_ms"
                        self.assertEqual(report[key]["count"], lab_limits.SAMPLES)

    def test_limits_times_only_fresh_focus_on_the_requested_field(self):
        def command(request):
            self.assertEqual(request, dict(node=3, action="focus"))
            # The action reply can lag behind the snapshot.
            clock.monotonic_ns.return_value = 2_000_000_000

        def observe(predicate, timeout):
            self.assertFalse(predicate())
            screen.focus = 3
            field["focused"] = True
            screen.snapshot_ns = 1_125_000_000
            self.assertFalse(predicate())  # Same sequence.
            screen.seq += 1
            screen.snapshot_ns = 999_000_000
            self.assertFalse(predicate())  # Decoded before the command.
            screen.snapshot_ns = 1_125_000_000
            screen.focus = 4
            self.assertFalse(predicate())
            screen.focus = 3
            field["focused"] = False
            self.assertFalse(predicate())
            field["focused"] = True
            for change in ({"role": "button"}, {"role": "textArea"}, {"password": True},
                           {"truncated": True}, {"value": "private"}):
                with patch.dict(field, change):
                    self.assertFalse(predicate())
            field["role"] = "textField"
            screen.cut = True
            self.assertEqual(bool(predicate()), case == "limits")
            screen.cut = False
            return predicate()

        for case in ("limits", "mac-commit"):
            with self.subTest(case=case), patch("lab_limits.time") as clock:
                screen = lab_limits.Screen(None, Namespace(timeout=10, case=case), "test", 19)
                field = dict(id=3, role="textField", focused=False)
                screen.seq, screen.snapshot_ns, screen.focus, screen.nodes = 1, 900_000_000, None, {3: field}
                screen.command = command
                screen.changed.wait_for = observe
                clock.monotonic_ns.return_value = 1_000_000_000
                self.assertEqual(lab_limits.focus_ms(screen, 3, 1), 125)

    def test_limits_keeps_the_first_focus_time_if_animation_beats_the_action_reply(self):
        screen = lab_limits.Screen(None, Namespace(timeout=10, case="mac-commit"), "test", 19)
        field = dict(id=3, role="textField", focused=False)
        screen.seq, screen.nodes = 1, {3: field}

        def command(request):
            with screen.changed:
                screen.focus = 3
                field["focused"] = True
                for observed in (1_125_000_000, 1_375_000_000):
                    screen.seq += 1
                    screen.snapshot_ns = observed
                    screen.emit(event="snapshot", seq=screen.seq, nodes=[field], truncated=False)

        with patch("lab_limits.time") as clock:
            clock.monotonic_ns.return_value = 1_000_000_000
            screen.command = command
            self.assertEqual(lab_limits.focus_ms(screen, 3, 1), 125)
            screen.command = lambda request: setattr(screen, "locks", 1)
            with self.assertRaisesRegex(ValueError, "locked"):
                lab_limits.focus_ms(screen, 3, 1)

    def mac_commits(self, *options):
        operation = self.sim.type_operation

        def commit(peer, request):
            peer.reply(dict(event="caret"))
            panel = self.sim.screens[peer.port]
            if request["seq"] == 1:
                peer.reply(dict(event="editor", display=panel.display, package=panel.package,
                                password=False, restart=True))
                # A prepared but unchanged read sends no snapshot.
                self.trace.append(f"{panel.display} nodesSent {panel.nodes_sent}")
            result = operation(peer, request)
            if request["seq"] == 3:
                # Report a cut on every display, then recover before the next click.
                self.cut_all = True
                self.sim.refresh_trees()
                self.cut_all = False
            self.sim.refresh_trees()
            return result

        with patch.object(self.sim, "type_operation", commit):
            return self.run_cases("mac-commit", *options)

    def test_grouped_views_requires_mac_commit(self):
        error = io.StringIO()
        with redirect_stderr(error), self.assertRaises(SystemExit) as rejected:
            self.preview("limits", "--grouped-views")
        self.assertEqual(rejected.exception.code, 2)
        self.assertIn("--grouped-views requires cases mac-commit", error.getvalue())

    def test_grouped_views_reaches_all_panels_and_leaves_the_default_flat(self):
        self.assertNotIn("--ez grouped", self.preview("mac-commit"))
        self.assertEqual(self.preview("mac-commit", "--grouped-views").count("--ez grouped true"), 2)
        rows = self.mac_commits("--grouped-views")
        one, many = [row for row in rows if row.get("event") == "mac-commit"]
        self.assertEqual([one["windows"], many["windows"]], [1, 15])
        for row in (one, many):
            self.assertTrue(row["groupedViews"])
            self.assertEqual(row["viewsRead"]["largest"], 2455)
        self.assertTrue(all(panel.views_read == 2455 for panel in self.views.values()))

    def test_mixed_views_have_distinct_layout_counts(self):
        self.assertNotIn("--ez mixedViews", self.preview("mac-commit"))
        plan = self.preview("mac-commit", "--mixed-views")
        self.assertEqual(plan.count("--ez mixedViews true"), 2)
        self.assertNotIn("--ez grouped", plan)
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.preview("mac-commit", "--grouped-views", "--mixed-views")
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.preview("limits", "--mixed-views")
        rows = [r for r in self.mac_commits("--mixed-views") if r.get("event") == "mac-commit"]
        self.assertEqual([r["windows"] for r in rows], [1, 15])
        for row in rows:
            self.assertTrue(row["mixedViews"])
            self.assertNotIn("groupedViews", row)
            self.assertEqual(row["viewsRead"]["largest"], 2453)
        self.assertTrue(all(panel.views_read == 2453 for panel in self.views.values()))

    def test_nested_views_reach_each_panel_only_for_mac_commit(self):
        self.assertNotIn("--ez nestedViews", self.preview("mac-commit"))
        plan = self.preview("mac-commit", "--nested-views")
        self.assertEqual(plan.count("--ez nestedViews true"), 2)
        self.assertNotIn("--ez grouped", plan)
        self.assertNotIn("--ez mixedViews", plan)
        for options in (("limits",), ("mac-commit", "--mixed-views"), ("mac-commit", "--grouped-views")):
            with self.subTest(options=options), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.preview(*options, "--nested-views")
        rows = [r for r in self.mac_commits("--nested-views") if r.get("event") == "mac-commit"]
        self.assertEqual([r["windows"] for r in rows], [1, 15])
        for row in rows:
            self.assertTrue(row["nestedViews"])
            self.assertNotIn("groupedViews", row)
            self.assertNotIn("mixedViews", row)
            self.assertEqual(row["viewsRead"]["largest"], 2155)
            self.assertEqual(row["nodesSent"]["largest"], 1604)
        self.assertTrue(all(panel.views_read == 2155 for panel in self.views.values()))

    def test_nested_views_reject_the_wrong_snapshot_size_on_one_panel(self):
        def short_snapshot(peer):
            if len(self.sim.screens) > 1 and peer.display == self.sim.screens[2].display:
                self.views[peer.display].nodes_sent = 1603
            self.tree(peer)

        with patch.object(self.sim, "tree", short_snapshot):
            with self.assertRaisesRegex(ValueError, "1,604 snapshot nodes"):
                self.mac_commits("--nested-views")

    def test_view_layout_rejects_a_flat_fixture_on_even_one_panel(self):
        start = lab_limits.launch_command

        def old_fixture(display, *args, **options):
            if len(self.sim.screens) > 1 and display == self.sim.screens[1].display:
                options.pop("layout", None)
            return start(display, *args, **options)

        for option, expected in (("--grouped-views", "2,455 views"), ("--nested-views", "2,155 views")):
            with self.subTest(option=option), patch.object(lab_limits, "launch_command", old_fixture):
                with self.assertRaisesRegex(ValueError, expected):
                    self.mac_commits(option)

    def test_mixed_views_rejects_a_grouped_fixture(self):
        start = lab_limits.launch_command

        def grouped_fixture(display, *args, **options):
            if len(self.sim.screens) > 1 and display == self.sim.screens[1].display:
                options["layout"] = "grouped"
            return start(display, *args, **options)

        with patch.object(lab_limits, "launch_command", grouped_fixture):
            with self.assertRaisesRegex(ValueError, "2,453 views"):
                self.mac_commits("--mixed-views")

    def test_mac_commit_measures_one_window_and_fifteen(self):
        self.assertNotIn("mac-commit", self.preview())
        plan = self.preview("mac-commit")
        self.assertIn("text.attach", plan)
        self.assertNotIn("input -d", plan)
        self.assertNotIn("long-text", plan)
        rows = self.mac_commits()
        self.assertEqual(self.sim.text_operations,
                         [(1, "commit", n) for n in range(1, lab_limits.SAMPLES + 1)] * 2)
        first, = [p for p in self.views.values() if p.port == 1]
        self.assertEqual(self.actions, [(first.display, "click", 2), (first.display, "focus", 3)]
                         * lab_limits.SAMPLES * 2)
        self.assertEqual(first.text, "a" * lab_limits.SAMPLES)
        for panel in self.views.values():
            if panel is not first:
                self.assertEqual((panel.count, panel.text), (0, ""))
        self.assertFalse(any(cmd[:2] == ("input", "-d") for cmd in self.commands))
        self.assertNotIn(first.text, json.dumps(rows))
        one, many = [r for r in rows if r.get("event") == "mac-commit"]
        self.assertEqual((one["windows"], many["windows"]), (1, 15))
        for report in (one, many):
            self.assertEqual(report["active"]["display"], first.display)
            self.assertGreater(report["nodesSent"]["count"], sum(report["snapshots"]))
            self.assertNotIn("typing_ms", report)
            for key in ("click_ms", "focus_ms", "commit_ms", "applied_ms"):
                self.assertEqual(report[key]["count"], lab_limits.SAMPLES)
            self.assertEqual(report["already_focused"], 0)
            self.assertEqual(report["heap_kb"], 80_000)
            self.assertEqual(report["cut"], 0)
            self.assertEqual(len(report["cuts"]), report["windows"])
            for key in ("nodes", "snapshots", "startup_empty", "min_nodes"):
                self.assertEqual(len(report[key]), report["windows"])
        self.assertGreater(many["budgetWait"]["largest"], many["active"]["budgetWait"]["largest"])
        self.assertEqual([r["case"] for r in rows if r.get("event") == "complete"], ["mac-commit"])
        self.assertFalse(self.sim.screens)

    def test_mac_commit_checks_the_editor_before_sending(self):
        attach = lab_window.text_session

        def wrong_editor(*args):
            sock, stream, state = attach(*args)
            return sock, stream, dict(state, **change)

        for change in (dict(display=0), dict(package="other"), dict(password=True)):
            with self.subTest(change=change), patch("lab_window.text_session", wrong_editor), \
                    patch("lab_limits.send_json") as send:
                with self.assertRaisesRegex(ValueError, "lab editor"):
                    self.run_cases("mac-commit")
                send.assert_not_called()
                self.assertFalse(self.sim.screens)
                self.recorders[-1].terminate.assert_called_once()

    def test_mac_commit_requires_animation_through_both_halves(self):
        reply = Service.reply

        def freeze(peer, row):
            if (row.get("event") == "snapshot" and len(self.sim.screens) == lab_limits.WINDOWS
                    and peer.display == self.sim.screens[port].display and row["seq"] > 1):
                if tick is None:
                    # Keep preparing reads in the trace but stop delivering snapshots.
                    return
                # Keep delivering frames but allow at most one advance after startup.
                row["nodes"][-1]["value"] = f"Lab line {tick}"
            reply(peer, row)

        for port, tick in ((15, None), (2, 2), (1, 1)):
            with self.subTest(port=port), patch.object(Service, "reply", freeze):
                with self.assertRaisesRegex(ValueError, "No animation progress on display"):
                    self.mac_commits()
                self.assertFalse(self.sim.screens)

    def test_mac_commit_rejects_actions_sent_to_a_different_display(self):
        command = lab_limits.Screen.command

        def redirect(screen, request):
            if len(self.sim.screens) == 1 or request["action"] != action:
                return command(screen, request)
            before = screen.seq
            with patch.object(screen.args, "display", self.sim.screens[2].display):
                command(screen, request)
            screen.wait_for(lambda: screen.seq > before, "the redirected action's snapshot")
            # No further changes are coming. Evaluate the real predicate once.
            screen.changed.wait_for = lambda predicate, timeout: predicate()

        for action, expected in (("click", "click 1"), ("focus", "focus after click")):
            with self.subTest(action=action), patch.object(lab_limits.Screen, "command", redirect):
                with self.assertRaisesRegex(TimeoutError, "Waiting for " + expected):
                    self.mac_commits()
                self.assertFalse(self.sim.screens)

    def test_mac_commit_rejects_editor_loss_or_replacement_before_applied(self):
        operation = self.sim.type_operation

        def change(peer, request):
            panel = self.sim.screens[peer.port]
            peer.reply(dict(event=event, display=panel.display, package=panel.package,
                            password=False, restart=False))
            result = operation(peer, request)
            self.sim.refresh_trees()
            return result

        for event in ("idle", "editor"):
            with self.subTest(event=event), patch.object(self.sim, "type_operation", change):
                with self.assertRaisesRegex(ValueError, "editor changed"):
                    self.run_cases("mac-commit")
                self.assertFalse(self.sim.screens)

    def test_mac_commit_rejects_the_wrong_acknowledgement_even_if_the_field_changes(self):
        def wrong_sequence(peer, request):
            peer.reply(dict(event="applied", seq=request["seq"] + 1))
            self.sim.screens[peer.port].text = request["text"]
            self.sim.refresh_trees()
            return True

        with patch.object(self.sim, "type_operation", wrong_sequence), \
                patch.object(lab_limits.Screen, "wait_closed", side_effect=EOFError) as cleanup:
            with self.assertRaisesRegex(ValueError, "acknowledgement"):
                self.run_cases("mac-commit")
            cleanup.assert_called_once_with()
        self.assertFalse(self.sim.screens)

    def test_mac_commit_rejects_a_matching_snapshot_decoded_before_send(self):
        screen = lab_limits.Screen(Mock(timeout=10), Namespace(timeout=10, port=2), "test", 19)
        field = dict(id=3, role="textField", bounds=[0, 1, 2, 3], focused=True, children=[])
        screen.seq, screen.focus, screen.nodes = 1, 3, {3: field}
        screen.args.once = True
        frame = dict(event="snapshot", seq=2, roots=[], focus=3, truncated=False,
                     nodes=[dict(field, value="a")])
        decoded = threading.Event()
        wait = screen.changed.wait_for

        def once(predicate, timeout):
            self.assertTrue(wait(lambda: screen.seq == 2, timeout))
            return predicate()

        with patch("lab_watch.receive", return_value=frame), patch("lab_watch.time") as clock, \
                patch("lab_limits.fixture_editor", return_value=(Mock(), Mock())), \
                patch("lab_limits.send_json") as send, patch("lab_limits.applied"), screen.changed:
            clock.monotonic_ns.side_effect = lambda: decoded.set() or 1
            screen.changed.wait_for = once
            reader = threading.Thread(target=screen.read, args=(None,))
            reader.start()
            self.addCleanup(reader.join)
            self.assertTrue(decoded.wait(screen.args.timeout))
            with self.assertRaisesRegex(TimeoutError, "commit 1"):
                lab_limits.commit_ms(screen, 3, 1)
            send.assert_called_once()

    def test_mac_commit_needs_a_new_complete_snapshot_of_the_selected_field(self):
        screen = lab_limits.Screen(Mock(timeout=10), Namespace(timeout=10, port=2), "test", 19)
        field = dict(id=3, role="textField", bounds=[0, 1, 2, 3], focused=True)
        sock, stream = Mock(), Mock()

        def send(*args, **kwargs):
            clock.monotonic_ns.return_value = screen.snapshot_ns = 1_125_000_000
            screen.seq, screen.cut, screen.focus = seq, cut, focus
            screen.nodes = {focus: dict(field, id=focus, value=value)}

        with patch("lab_limits.fixture_editor", return_value=(sock, stream)), \
                patch("lab_limits.send_json", send), \
                patch("lab_window.receive", return_value=dict(event="applied", seq=1)), \
                patch("lab_limits.time") as clock:
            # Evaluate each simulated update once, without waiting for a real timeout.
            screen.args.timeout = 0
            for seq, cut, focus, value, failure in (
                    (2, False, 3, "", TimeoutError), (1, False, 3, "a", TimeoutError),
                    (2, True, 3, "a", TimeoutError), (2, False, 4, "a", ValueError),
                    (2, False, 3, "private", TimeoutError), (2, False, 3, "a", None)):
                screen.seq, screen.cut, screen.focus, screen.nodes = 1, False, 3, {3: field}
                clock.monotonic_ns.return_value = 1_000_000_000
                with self.subTest(seq=seq, cut=cut, focus=focus, value=value):
                    if failure:
                        with self.assertRaises(failure) as error:
                            lab_limits.commit_ms(screen, 3, 1)
                        self.assertNotIn("private", str(error.exception))
                    else:
                        self.assertEqual(lab_limits.commit_ms(screen, 3, 1), (125, 125))

    def test_mac_commit_times_text_and_applied_in_either_order(self):
        screen = lab_limits.Screen(Mock(timeout=10), Namespace(timeout=10, port=2), "test", 19)
        field = dict(id=3, role="textField", bounds=[0, 1, 2, 3], focused=True)
        caller = threading.current_thread()

        def now():
            if threading.current_thread() is caller:
                return 1_125_000_000 if observed.is_set() else 1_000_000_000
            timed.set()
            return 1_000_000_000 + reply_ms * 1_000_000

        def receive(stream):
            reading.set()
            if reply_ms > 125:
                self.assertTrue(observed.wait(screen.args.timeout))
            return dict(event="applied", seq=1)

        def observe(predicate, timeout):
            self.assertTrue(reading.wait(timeout))
            if reply_ms < 125:
                self.assertTrue(timed.wait(timeout))
            self.assertFalse(predicate())  # Even an acknowledged edit can be dropped.
            # The original commit timer ends after the runner verifies the decoded frame.
            screen.seq, screen.snapshot_ns, screen.nodes = 2, 1_120_000_000, {3: dict(field, value="a")}
            self.assertTrue(predicate())
            observed.set()
            return True

        screen.changed.wait_for = observe
        for reply_ms in (25, 4000):
            reading, timed, observed = threading.Event(), threading.Event(), threading.Event()
            screen.seq, screen.focus, screen.nodes = 1, 3, {3: field}
            with self.subTest(reply_ms=reply_ms), patch("lab_limits.time") as clock, \
                    patch("lab_limits.fixture_editor", return_value=(Mock(), Mock())), \
                    patch("lab_limits.send_json"), patch("lab_window.receive", receive):
                clock.monotonic_ns.side_effect = now
                self.assertEqual(lab_limits.commit_ms(screen, 3, 1), (125, reply_ms))

    def test_mac_commit_stops_the_reply_reader_on_failure(self):
        screen = lab_limits.Screen(Mock(timeout=0), Namespace(timeout=10, port=2), "test", 19)
        field = dict(id=3, role="textField", bounds=[0, 1, 2, 3], focused=True)

        def receive(stream):
            reading.set()
            if stopped.wait(screen.args.timeout):
                finished.set()
            raise ConnectionError("Reader stopped")

        def observe(predicate, timeout):
            self.assertTrue(reading.wait(timeout))
            if confirmed:
                screen.seq, screen.snapshot_ns = 2, 1_125_000_000
                screen.nodes = {3: dict(field, value="a")}
            return predicate()

        screen.changed.wait_for = observe
        for confirmed, expected in ((False, "commit 1"), (True, "applied 1")):
            screen.seq, screen.focus, screen.nodes = 1, 3, {3: field}
            reading, stopped, finished = threading.Event(), threading.Event(), threading.Event()
            sock = Mock()
            sock.shutdown.side_effect = lambda how: stopped.set()
            with self.subTest(confirmed=confirmed), patch("lab_limits.time") as clock, \
                    patch("lab_limits.fixture_editor", return_value=(sock, Mock())), \
                    patch("lab_limits.send_json"), patch("lab_window.receive", receive):
                clock.monotonic_ns.return_value = 1_000_000_000
                with self.assertRaisesRegex(TimeoutError, "Waiting for " + expected):
                    lab_limits.commit_ms(screen, 3, 1)
                self.assertTrue(finished.is_set())

        screen.seq, screen.nodes = 1, {3: field}
        with patch("lab_limits.fixture_editor", return_value=(Mock(), Mock())), \
                patch("lab_limits.send_json", side_effect=OSError("send failed")), \
                patch("lab_limits.applied") as read:
            with self.assertRaisesRegex(OSError, "send failed"):
                lab_limits.commit_ms(screen, 3, 1)
            read.assert_not_called()

    def test_burst_requires_mac_commit_and_a_window_never_falls_back(self):
        self.assertNotIn("distinct letters", self.preview("mac-commit"))
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.preview("limits", "--burst", "manager")
        for route, listener in (("window", "5702"), ("manager", "5701")):
            plan = self.preview("mac-commit", "--burst", route)
            self.assertIn("Watch and act through " + listener, plan)
            self.assertEqual(plan.count("10 distinct letters 100 ms apart"), 2)
            self.assertNotIn("input -d", plan)
        with self.assertRaisesRegex(ValueError, "lacks window-port"):
            self.run_cases("mac-commit", "--burst", "window")
        self.assertFalse(self.sim.screens)
        self.assertNotIn("text.attach", self.sim.operations)

    def test_frame_times_require_a_burst_and_mark_only_the_typing_panel(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.preview("mac-commit", "--frame-times")
        self.assertNotIn("typingToken", self.preview("mac-commit", "--burst", "window"))
        options = ("mac-commit", "--burst", "manager", "--frame-times", "--mixed-views")
        plan = self.preview(*options)
        self.assertEqual(plan.count("--ei typingToken"), 2)
        self.assertIn("verify the empty marker", plan)
        operation = self.sim.type_operation

        def commit(peer, request):
            result = operation(peer, request)
            self.sim.refresh_trees()
            return result

        with patch.object(self.sim, "type_operation", commit), patch.object(lab_burst, "GAP_MS", 2), \
                patch("lab_limits.secrets.randbelow", side_effect=[0, 0xfffffe]), \
                patch("lab_burst.TypingFrames") as reader:
            probe = reader.return_value.__enter__.return_value
            probe.finish.side_effect = [dict(final_ms=12), dict(final_ms=28)]
            reports = [r for r in self.run_cases(*options) if r.get("event") == "mac-commit"]
        self.assertEqual([r["windows"] for r in reports], [1, 15])
        self.assertEqual([r["frameTimes"] for r in reports], [dict(final_ms=12), dict(final_ms=28)])
        marked = [cmd for cmd in self.commands if "typingToken" in cmd]
        self.assertEqual(len(marked), 2)
        self.assertEqual(reader.call_count, 2)
        self.assertEqual(probe.finish.call_count, 2)
        self.assertEqual(reader.return_value.__exit__.call_count, 2)
        for i, token in enumerate((1, 0xffffff)):
            cmd = marked[i]
            args, bounds, actual = reader.call_args_list[i].args
            self.assertEqual((args.port, args.display, actual), (1, reports[i]["active"]["display"], token))
            self.assertEqual(bounds, [0, 3, 200, 4])
            self.assertEqual(cmd[cmd.index("typingToken") + 1], str(token))
            self.assertEqual(cmd[cmd.index("--display") + 1], str(args.display))
            sent, = probe.finish.call_args_list[i].args
            self.assertEqual(len(sent), 10)
            self.assertTrue(all(a < b for a, b in zip(sent, sent[1:])))

    def test_burst_rejects_focus_loss_before_the_action_returns(self):
        args = Namespace(timeout=1, case="mac-commit", burst="manager")
        screen = lab_limits.Screen(None, args, "test", 19)
        field = dict(id=3, role="textField", focused=False)
        screen.nodes = {3: field}

        def focus(request):
            for focused in (True, False, True):
                screen.focus = 3 if focused else None
                field["focused"] = focused
                screen.seq += 1
                screen.snapshot_ns = 1_000_000_000 + screen.seq
                screen.emit(event="snapshot", seq=screen.seq, nodes=[field], truncated=False)

        screen.command = focus
        with patch("lab_limits.time.monotonic_ns", return_value=1_000_000_000), \
                self.assertRaisesRegex(ValueError, "lost focus"):
            lab_limits.focus_ms(screen, 3, 1)
        self.assertIsNone(screen.observe_focus)

    def test_burst_keeps_one_connection_without_waiting_for_text_or_replies(self):
        serve, request, operation = Service.serve, self.sim.request, self.sim.type_operation
        windows, pending, bursts = [], [], []

        def image(op, req):
            reply = request(op, req)
            if op == "image.info":
                reply["image"]["features"].append("window-port")
            return reply

        def window(peer):
            if not peer.rfile.peek().startswith(b"CONNECT 5702"):
                return serve(peer)
            self.assertEqual(peer.rfile.readline(), b"CONNECT 5702\n")
            peer.wfile.write(b"OK 1024\n")
            port = peer.rfile.read(1)[0]
            req = peer.read()
            windows.append((port, req["op"]))
            if not may_ask(self.sim, port, req):
                peer.reply(dict(ok=False, error="unknown operation"))
            elif req["op"] == "a11y.action":
                peer.reply(request(req["op"], req))
            else:
                peer.stream(req)

        def hold(peer, req):
            # No tree or acknowledgement until all ten sends have reached this socket.
            pending.append((peer, req))
            if len(pending) == 10:
                bursts.append(pending.copy())
                panel = self.sim.screens[peer.port]
                peer.reply(dict(event="busy"))
                peer.reply(dict(event="caret", size=[720, 1280], rect=[10, 10, 10, 30]))
                peer.reply(dict(event="moved", seq=0, composing=False))
                peer.reply(dict(event="editor", display=panel.display, package=panel.package,
                                password=False, inputType=1, imeOptions=0, restart=True))
                for client, command in pending:
                    if not operation(client, command):
                        return False
                pending.clear()
                self.sim.refresh_trees()
            return True

        with patch.object(Service, "serve", window), patch.object(self.sim, "request", image), \
                patch.object(self.sim, "type_operation", hold), patch.object(lab_burst, "GAP_MS", 2):
            for route, listener in (("window", 5702), ("manager", 5701)):
                self.actions.clear()
                self.sim.operations.clear()
                rows = self.run_cases("mac-commit", "--burst", route)
                reports = [r for r in rows if r.get("event") == "mac-commit"]
                self.assertEqual([r["windows"] for r in reports], [1, 15])
                self.assertFalse(self.sim.screens)
                self.assertEqual(self.sim.operations.count("a11y.connect"), 2)
                self.assertEqual(self.sim.operations.count("text.attach"), 2 if route == "manager" else 0)
                self.assertEqual(self.actions, [(reports[0]["active"]["display"], action, node)
                                                for action, node in (("click", 2), ("focus", 3))] * 2)
                for row in reports:
                    self.assertEqual((row["listener"], row["port"]), (listener, 1))
                    self.assertEqual(row["send_gap_ms"]["count"], 9)
                    self.assertGreaterEqual(row["send_gap_ms"]["median"], 2)
                    self.assertGreaterEqual(row["first_applied_ms"], 18)
                    self.assertEqual(row["subsequent_applied_ms"]["count"], 9)
                    self.assertGreaterEqual(row["final_snapshot_ms"], 0)
                    self.assertNotIn("frameTimes", row)
                    self.assertNotIn("commit_ms", row)
                self.assertNotIn("abcdefghij", json.dumps(rows))
                self.assertEqual(self.props["log.tag.EmulatteLab"], "INFO")
        self.assertCountEqual(windows, [(1, "a11y.watch")] + [(p, "a11y.watch") for p in range(1, 16)]
                              + [(1, "a11y.action")] * 4 + [(1, "text.attach")] * 2)
        self.assertEqual(len(bursts), 4)
        for burst in bursts:
            self.assertEqual(len({peer for peer, _ in burst}), 1)
            self.assertEqual([(r["op"], r["seq"], r["text"]) for _, r in burst],
                             [("commit", seq, c) for seq, c in enumerate("abcdefghij", 1)])

    def test_burst_rejects_bad_replies_even_when_the_final_text_is_correct(self):
        def broken(peer, req):
            panel = self.sim.screens[peer.port]
            panel.text += req["text"]
            if req["seq"] == 10:
                self.sim.refresh_trees()
                editor = dict(event="editor", display=panel.display, package=panel.package,
                              password=False, inputType=1, imeOptions=0, restart=True)
                peer.reply(dict(editor, **change) if "event" not in change else change)
                # Do not turn an invalid true or 1.0 into a duplicate of the next reply.
                start = 2 if type(change.get("seq")) in (bool, float) else 1
                for seq in range(start, 11):
                    peer.reply(dict(event="applied", seq=seq))
            return True

        for change in (dict(event="applied", seq=True), dict(event="applied", seq=1.0),
                       dict(event="applied"), dict(event="applied", seq=2), dict(event="applied", seq=1),
                       dict(event="idle"), dict(event="moved", seq=5), dict(event="caret", size=[1]),
                       dict(display=0), dict(package="other"), dict(password=True), dict(restart=False),
                       dict(inputType=2), dict(imeOptions=1)):
            with self.subTest(change=change), patch.object(self.sim, "type_operation", broken), \
                    patch.object(lab_burst, "GAP_MS", 0), self.assertRaises(ValueError):
                self.run_cases("mac-commit", "--burst", "manager")
            self.assertFalse(self.sim.screens)
            self.assertEqual(self.props["log.tag.EmulatteLab"], "INFO")

    def test_burst_rejects_a_transient_field_change_between_sends(self):
        operation, reply = self.sim.type_operation, Service.reply

        def transient(peer, row):
            if row.get("event") == "snapshot" and row["nodes"][2].get("value") == "abc":
                if change.get("event") == "locked":
                    reply(peer, change)
                else:
                    row["nodes"][2].update(node)
                    row.update(change)
            reply(peer, row)

        def commit(peer, req):
            result = operation(peer, req)
            self.sim.refresh_trees()
            return result

        for change, node in ((dict(event="locked"), {}), (dict(truncated=True), {}), (dict(focus=2), {}),
                             ({}, dict(focused=False)), ({}, dict(role="textArea")), ({}, dict(truncated=True)),
                             ({}, dict(password=True, value="")), ({}, dict(value="unrelated")),
                             ({}, dict(previousField=8)), ({}, dict(enabled=False))):
            with self.subTest(change=change, node=node), patch.object(Service, "reply", transient), \
                    patch.object(self.sim, "type_operation", commit), patch.object(lab_burst, "GAP_MS", 1), \
                    self.assertRaises(ValueError) as error:
                self.run_cases("mac-commit", "--burst", "manager")
            self.assertNotIn("unrelated", str(error.exception))
            self.assertFalse(self.sim.screens)

    def test_burst_times_replies_during_sends_and_keeps_the_first_complete_snapshot(self):
        editor = dict(display=19, package=lab_cases.PACKAGE, inputType=1, imeOptions=0,
                      password=False, restart=False)
        clock = threading.local()

        def receive(stream):
            item = incoming.get(timeout=2)
            if item is None:
                raise ConnectionError("Stopped")
            seq, clock.ns = item
            return dict(event="applied", seq=seq)

        def advance(seconds):
            # The reader must already have timed the reply before the next send.
            self.assertTrue(timed.wait(2))
            timed.clear()
            if failure == "early":
                with screen.changed:
                    self.assertTrue(screen.changed.wait_for(lambda: screen.error, 2))
            self.assertEqual(seconds, 0.1)
            clock.ns += 103_000_000  # The sender woke three milliseconds late.

        def now():
            if threading.current_thread() is not caller:
                timed.set()
            return clock.ns

        def send(sock, op, seq, text):
            if failure == "send" and seq == 2:
                raise OSError("send failed")
            if failure == "early" and seq == 1:
                incoming.put((seq, clock.ns - 1))
                return
            if seq != 10 or failure != "missing":
                delay = 7 if seq < 10 else 4_000
                incoming.put((seq, clock.ns + delay * 1_000_000))
            if seq == 10 and failure != "dropped":
                field["value"] = "abcdefghij"
                for delay in (-1 if failure == "stale" else 125, 250):
                    screen.seq += 1
                    screen.snapshot_ns = clock.ns + delay * 1_000_000
                    screen.emit(event="snapshot", seq=screen.seq, nodes=[field], truncated=False)

        caller = threading.current_thread()
        for failure, expected, message in (
                (None, None, None), ("stale", ValueError, "Stale final snapshot"),
                ("early", ValueError, "acknowledgement"), ("send", OSError, "send failed"),
                ("missing", TimeoutError, "Waiting for applied"), ("dropped", TimeoutError, "final typing snapshot")):
            field = dict(id=3, role="textField", focused=True, bounds=[0, 1, 2, 3])
            args = Namespace(timeout=1, port=2, case="mac-commit", burst="manager")
            screen = lab_limits.Screen(Mock(timeout=0 if failure == "missing" else 2), args, "test", 19)
            screen.seq, screen.nodes, screen.focus = 1, {3: field}, 3
            if failure == "dropped":
                screen.args.timeout = 0
            clock.ns = 1_000_000_000
            incoming, timed, sock = queue.SimpleQueue(), threading.Event(), Mock()
            sock.shutdown.side_effect = lambda how: incoming.put(None)
            with self.subTest(failure=failure), patch("lab_burst.time", monotonic_ns=now, sleep=advance), \
                    patch("lab_burst.fixture_session", return_value=(sock, Mock(), editor)), \
                    patch("lab_burst.send_json", send), patch("lab_burst.receive", receive):
                if expected:
                    with self.assertRaisesRegex(expected, message):
                        lab_burst.type_burst(screen, 3, "textField")
                else:
                    self.assertEqual(lab_burst.type_burst(screen, 3, "textField"),
                                     ([103] * 9, [7] * 9 + [4_000], 125, None))
                sock.shutdown.assert_called_once_with(socket.SHUT_RDWR)
                self.assertIsNone(screen.observe_focus)

    def test_limits_reports_only_new_numeric_rows_from_this_service(self):
        args = Namespace(adb="test", display=7, timeout=1)
        profile = "7 readProfileNs 1 22 69 93 121 1 0 0"
        self.trace = ["7 heapKB 90000", profile]
        with lab_limits.measurement(args) as rows:
            self.recorders[-1].lines.put(f"12-27 08:41:20.348  1599  6809 D EmulatteLab: {profile}\n")
            self.trace.extend(["7 heapKB 888", "7 heapKB private", "7 other 123", profile,
                               "7 readProfileNs 1 2 3 4 5 6 7", profile + " 9", profile + " private",
                               "7 readProfileNs 1 2 3 4 5 6 -1 8", "7 readProfileNs 1 2 3 4 5 6 7 8.5",
                               "7 freshRead 11"])
        self.assertEqual(rows, ["7 heapKB 888", profile, "7 freshRead 11"])
        self.assertEqual(self.trace[0], "7 heapKB 90000")
        with lab_limits.measurement(args) as rows:
            self.trace.append("7 cachedRead 5")
        self.assertEqual(rows, ["7 cachedRead 5"])

    def test_limits_and_mac_commit_report_read_profiles_by_display(self):
        exercise = lab_limits.exercise

        def profiled(args, guest, displays):
            self.trace.extend(["9999 readProfileNs 9 9 9 9 9 9 9 9",
                               f"{displays[0]} readProfileNs 0 1 2 3 4 5 6 {2**63}"])
            if len(displays) > 1:
                self.trace.extend([f"{displays[1]} readProfileNs 1 4000000000 3 4 5 6 0 0",
                                   f"{displays[0]} readProfileNs 0 1 2 3 4 5 6 7",
                                   f"{displays[0]} readProfileNs 1 2 3 4 5 6 7 8"])
            return exercise(args, guest, displays)

        for case, run in (("limits", lambda: self.run_cases("limits")), ("mac-commit", self.mac_commits)):
            with self.subTest(case=case), patch("lab_limits.exercise", profiled):
                one, many = [row for row in run() if row.get("event") == case]
                self.assertNotIn("readProfileNs", one)
                active, other = many["readProfileNs"]
                self.assertEqual((active["display"], active["count"]), (many["active"]["display"], 2))
                second = next(p.display for p in self.views.values() if p.port == 2)
                self.assertEqual((other["display"], other["count"]), (second, 1))
                fields = ("root", "child", "hint", "parcel", "tree", "json", "entryClear", "readClear")
                for i, field in enumerate(fields):
                    self.assertEqual(active[field], dict(median=i + 0.5, largest=i + 1))
                self.assertEqual(other["child"], dict(median=4_000_000_000, largest=4_000_000_000))
                self.assertEqual(other["readClear"], dict(median=0, largest=0))
                self.assertEqual(many["heap_kb"], 80_000)

    def test_click_counters_keep_zero_and_skip_other_displays(self):
        args = Namespace(adb="test", display=7, timeout=1)
        self.trace = ["7 clickDrain 8"]
        with lab_limits.measurement(args) as rows:
            self.trace.extend(["7 clickDrain 0", "7 clickDisplaced 1", "7 clickDrain 2",
                               "7 clickDisplaced -1", "7 clickDrain text", "9 clickDrain 10"])
        result = lab_limits.reads("\n".join(rows), [7])
        self.assertEqual(result["clickDrain"], dict(count=2, median=1, largest=2))
        self.assertEqual(result["clickDisplaced"], dict(count=1, median=1, largest=1))
        self.assertIsNone(lab_limits.reads("\n".join(rows), [9])["clickDisplaced"])

    def test_limits_stops_its_reader_on_failure_or_restart(self):
        args = Namespace(adb="test", display=7, timeout=1)
        with self.assertRaisesRegex(ValueError, "closed"):
            with lab_limits.measurement(args):
                self.recorders[-1].lines.put(None)
        with self.assertRaisesRegex(RuntimeError, "cancelled"):
            with lab_limits.measurement(args):
                raise RuntimeError("cancelled")
        with self.assertRaisesRegex(ValueError, "restarted"):
            with lab_limits.measurement(args):
                self.guest_pid = "1599"
        with self.assertRaisesRegex(ValueError, "one guest"):
            self.guest_pid = "123 456"
            with lab_limits.measurement(args):
                self.fail("Accepted two service processes")
        self.assertEqual(len(self.recorders), 3)
        for stream in self.recorders:
            stream.terminate.assert_called_once()
            stream.wait.assert_called_once()
            stream.stdout.close.assert_called_once()

    def test_limits_requires_the_start_marker_before_reading(self):
        args = Namespace(adb="test", display=7, timeout=0.01)
        with patch.object(lab_limits, "adb", side_effect=[self.guest_pid, ""]):
            with self.assertRaisesRegex(TimeoutError, "marker"):
                with lab_limits.measurement(args):
                    self.fail("Started without seeing the measurement marker")
        self.recorders[-1].terminate.assert_called_once()
        self.recorders[-1].wait.assert_called_once()
        self.recorders[-1].stdout.close.assert_called_once()

    def test_limits_reports_transient_cuts_before_the_last_snapshot(self):
        self.short_screen = True
        with patch.object(lab_limits, "WINDOWS", 1):
            rows = self.run_cases("limits")
        report = next(row for row in rows if row.get("event") == "limits")
        self.assertEqual((report["nodes"], report["cut"]), ([5], 0))
        self.assertEqual(report["min_nodes"], [4])
        self.assertGreater(report["snapshots"][0], 3)
        self.assertTrue(report["cuts"])
        self.assertTrue(all(item["nodes"] == 4 and item["seq"] > 1 for item in report["cuts"]))

    def test_limits_counts_only_initial_empty_frames_as_startup(self):
        screen = lab_limits.Screen(None, Namespace(timeout=60), "test", 7)
        for seq, count in enumerate([0, 0, 2_404, 2_404], 1):
            screen.emit(event="snapshot", seq=seq, nodes=[None] * count, truncated=False)
        self.assertEqual((screen.snapshots, screen.startup_empty, screen.min_nodes), (4, 2, 2_404))
        screen.emit(event="snapshot", seq=5, nodes=[], truncated=True)
        self.assertEqual((screen.startup_empty, screen.min_nodes), (2, 0))
        self.assertEqual(screen.cuts, [dict(display=7, seq=5, nodes=0)])

    def test_limits_reads_only_the_heap_in_use(self):
        self.assertEqual(lab_limits.heap_in_use("  Dalvik Heap  5  4  3  300  200  100\n"), 200)
        with self.assertRaisesRegex(ValueError, "Dalvik heap"):
            lab_limits.heap_in_use("No process found")

    def install_with_existing_prompt(self, *, initially_open, display=0):
        apk = self.root / "EmulatteProbe.apk"
        apk.write_bytes(b"probe")
        opened = initially_open
        stopped = []

        def shell(args, command, *parts):
            if parts[:3] == ("pm", "list", "packages"):
                return "package:" + lab_cases.PACKAGE
            if parts == ("dumpsys", "package", "installs"):
                return "Active install sessions:\nFinalized install sessions:"
            if parts == ("dumpsys", "activity", "activities"):
                history = "* Hist  #0: com.android.packageinstaller/.Install"
                header = "Display #0\n  home\nDisplay #7" if display == 7 else "Display #0"
                return header + "\n  " + (history if opened else "home")
            if parts[:2] == ("am", "force-stop") and parts[-1] == lab_install.INSTALLER:
                stopped.append(parts)
                return ""
            return self.adb(args, command, *parts)

        def pin(args):
            nonlocal opened
            opened = True
            raise TimeoutError("lock failed")

        with patch("lab_pin.adb", shell), patch("lab_install.temporary_pin", pin):
            if initially_open:
                with self.assertRaisesRegex(ValueError, "Use a clean guest"):
                    self.run_cases("install-locked", "--probe", str(apk))
            else:
                with self.assertRaisesRegex(TimeoutError, "lock failed"):
                    self.run_cases("install-locked", "--probe", str(apk))
        return stopped

    def test_install_refuses_existing_prompt_without_closing_it(self):
        for display in (0, 7):
            with self.subTest(display=display):
                self.assertEqual(self.install_with_existing_prompt(initially_open=True, display=display), [])

    def test_install_cleans_up_new_prompt_on_failure(self):
        self.assertEqual(self.install_with_existing_prompt(initially_open=False),
                         [("am", "force-stop", "--user", "0", lab_install.INSTALLER)])

    def run_install_case(self, case="install-lock-pending", fault=None):
        apk = self.root / "EmulatteProbe.apk"
        apk.write_bytes(b"probe")
        original = lab.Guest.request
        active = prompt = installed = False
        peer = None
        after_unlock = None
        resumed = False

        @contextmanager
        def pin(args):
            nonlocal after_unlock
            try:
                yield
            finally:
                after_unlock = 0 if active else None
                self.sim.locked = False

        @contextmanager
        def request(guest, op, **fields):
            nonlocal active, prompt, peer
            if op != "install" or self.sim.locked:
                with original(guest, op, **fields) as pair:
                    yield pair
                return
            self.assertEqual(fields, dict(package=lab_install.PROBE, parts=[dict(name="base.apk", size=5)],
                                          installPrompt=True))
            active = fault != "no session"
            prompt = True
            host, peer = socket.socketpair()
            try:
                with host, peer, host.makefile("rb") as stream:
                    if fault != "no event":
                        reply(ok=True, event="installPrompt")
                    yield host, stream
            finally:
                active = False

        def reply(**fields):
            data = json.dumps(dict(v=1, **fields)).encode()
            peer.sendall(len(data).to_bytes(4, "big") + data)

        def shell(args, command, *parts):
            nonlocal prompt, installed, active, after_unlock, resumed
            if parts == ("input", "keyevent", "KEYCODE_SLEEP") and active:
                self.assertEqual(peer.recv(5), b"probe")
                installed = fault == "installed"
            if parts == ("input", "keyevent", "KEYCODE_BACK"):
                self.assertFalse(self.sim.locked)
                self.assertTrue(active and prompt and resumed and after_unlock >= 4)
                if fault != "no reply":
                    active = prompt = False
                    reply(ok=False, code="aborted")
                return ""
            if parts[:3] == ("pm", "list", "packages"):
                return "package:" + lab_cases.PACKAGE + ("\npackage:" + lab_install.PROBE if installed else "")
            if parts == ("dumpsys", "package", "installs"):
                session = "appPackageName=" + lab_install.PROBE if active else ""
                return f"Active install sessions:\n{session}\nFinalized install sessions:"
            if parts == ("dumpsys", "activity", "activities"):
                # Resume precedes keyguard dismissal, which in turn precedes focus.
                if after_unlock is not None:
                    resumed = after_unlock > 0 and fault != "not resumed"
                    after_unlock += 1
                showing = self.sim.locked or (resumed and after_unlock == 2)
                record = "ActivityRecord{1c3 u0 com.android.packageinstaller/.Install t35}"
                history = f"    * Hist  #0: {record}" if prompt else ""
                other = fault == "other display"
                return (f"Display #0 (activities from top to bottom):\n"
                        f"  topResumedActivity={record if resumed else 'null'}\n"
                        f"  * Task{{bd #35}}\n{'' if other else history}\n"
                        f"Display #7 (activities from top to bottom):\n"
                        f"  topResumedActivity={record}\n{history if other else ''}\n"
                        f"  Resumed activities in task display areas (from top to bottom):\n"
                        f"    Resumed: {record}\n  mKeyguardShowing={str(showing).lower()}")
            if parts == ("dumpsys", "window", "displays"):
                self.assertGreaterEqual(after_unlock, 3)
                window = "com.android.packageinstaller/.Install" if after_unlock >= 4 else "Keyguard"
                return f"Display: mDisplayId=0\n  mCurrentFocus=Window{{abc u0 {window}}}"
            if parts == ("input", "keyevent", "KEYCODE_WAKEUP") and self.sim.locked:
                return ""
            if parts[:2] == ("am", "force-stop") and parts[-1] == lab_install.INSTALLER:
                prompt = False
                return ""
            if parts == ("pm", "uninstall", lab_install.PROBE):
                installed = False
                return "Success"
            return self.adb(args, command, *parts)

        with ExitStack() as stack:
            stack.enter_context(patch("lab_install.temporary_pin", pin))
            stack.enter_context(patch("lab_pin.adb", shell))
            stack.enter_context(patch.object(lab.Guest, "request", request))
            if fault in ("no session", "other display", "not resumed"):
                clock = stack.enter_context(patch("lab_pin.time"))
                clock.monotonic.side_effect = range(0, 1000, 100)
            if fault in ("no event", "no reply"):
                receive = lab_install.receive

                def read(stream):
                    if fault == "no event" or after_unlock is not None:
                        raise socket.timeout("timed out")
                    return receive(stream)

                stack.enter_context(patch("lab_install.receive", read))
            return self.run_cases(case, "--probe", str(apk))

    def test_only_installer_focus_on_primary_display_counts(self):
        primary = "Display: mDisplayId=0\n  mCurrentFocus=null\n"
        other = "Display: mDisplayId=7\n  mCurrentFocus=Window{abc u0 com.android.packageinstaller/.Install}"
        self.assertIsNone(lab_install.focused_installer(primary + other))
        self.assertIsNone(lab_install.focused_installer("mTopFocusedDisplayId=7\n" + other.replace("Id=7", "Id=0")))
        self.assertIsNone(lab_install.focused_installer(other.replace("Id=7", "Id=0").replace("installer/", "installer2/")))

    def test_lock_before_install_and_during_confirmation(self):
        self.assertIn("dumpsys package installs", self.preview("install-locked"))
        self.assertIn("KEYCODE_BACK", self.preview("install-lock-pending"))
        rows = self.run_install_case("install-locked")
        self.assertTrue(any(r.get("code") == "locked" for r in rows))
        rows = self.run_install_case()
        self.assertEqual([r["stage"] for r in rows if r.get("event") == "install-stage"],
                         ["transfer done", "question seen", "locked", "question still present",
                          "unlocked", "installer resumed", "Back sent", "reply received"])
        back, = [r for r in rows if r.get("stage") == "Back sent"]
        self.assertEqual(back["focused_window"], "com.android.packageinstaller/.Install")
        self.assertTrue(any(r.get("code") == "aborted" for r in rows))
        with self.assertRaisesRegex(ValueError, "installed under the PIN"):
            self.run_install_case(fault="installed")
        self.assertFalse(self.sim.locked)

    def test_install_timeout_distinguishes_session_display_and_resume(self):
        for fault, session, displays in (("no session", False, [0]), ("other display", True, [7]),
                                         ("not resumed", True, [0])):
            with self.subTest(fault=fault), patch("lab.emit") as emit:
                with self.assertRaisesRegex(TimeoutError, "Last observation"):
                    self.run_install_case(fault=fault)
                row, = [c.kwargs for c in emit.call_args_list if c.kwargs.get("stage") == "timeout"]
                self.assertEqual(row["session_active"], session)
                self.assertEqual(row["prompt_displays"], displays)
                self.assertFalse(row["resumed_on_0"])
                self.assertFalse(row["keyguard_showing"])
                self.assertEqual(row["connection"], "quiet")
                self.assertEqual(row["waiting_for"], "installer resume on display 0 after unlock"
                                 if fault == "not resumed" else "display 0 question")

    def test_install_socket_timeouts_identify_the_missing_frame(self):
        for fault, name in (("no event", "installPrompt event"), ("no reply", "install reply after Back")):
            with self.subTest(fault=fault), patch("lab.emit") as emit:
                with self.assertRaisesRegex(TimeoutError, name):
                    self.run_install_case(fault=fault)
                rows = [c.kwargs for c in emit.call_args_list if c.kwargs.get("stage")]
                self.assertEqual(rows[-2]["stage"], "transfer done" if fault == "no event" else "Back sent")
                self.assertEqual(rows[-1]["waiting_for"], name)
                self.assertTrue(rows[-1]["session_active"])
                self.assertEqual(rows[-1]["prompt_displays"], [0])

    def test_pin_and_picker(self):
        original = Service.stream

        def file(peer, req):
            if req["op"] != "folder.attach":
                return original(peer, req)
            if self.sim.watchers.get("folder.attach"):
                return peer.reply(dict(ok=False, error="busy"))
            self.sim.watchers["folder.attach"] = {peer}
            peer.reply({})
            peer.send(b'{"op":"open","id":"data","mode":"rw","v":1}')
            handle = peer.read()["handle"]
            peer.send(json.dumps(dict(v=1, op="write", handle=handle, size=4096)).encode())
            peer.wfile.write(bytes(4096))
            peer.read()
            peer.rfile.read(1)

        @contextmanager
        def pin(args):
            try:
                yield
            finally:
                self.sim.locked = False

        with patch.object(Service, "stream", file), patch("lab_pin.temporary_pin", pin), \
                patch("builtins.input", side_effect=AssertionError):
            rows = self.run_cases("lock")
        self.assertIn("credential-cleared", [r.get("event") for r in rows])
        self.assertIn("resumed", [r.get("event") for r in rows])
        self.assertFalse(self.sim.screens)

    def test_browser_onboarding_does_not_abort_remaining_cases(self):
        loaded = Mock()
        loaded.wait.return_value = False
        browser = ("com.android.chrome", "http://127.0.0.1:1234/", loaded)
        with patch.object(lab_cases, "browser_page", return_value=nullcontext(browser)):
            rows = self.run_cases("revealed")
        self.assertEqual([r["fixture"] for r in rows if r.get("event") == "unavailable"], ["browser"])
        self.assertEqual([r["case"] for r in rows if r.get("event") == "complete"], ["revealed"])

    def test_browser_listener_is_loopback_only_and_removes_forward(self):
        calls = []

        def adb(args, *command):
            calls.append(command)
            if command[:2] == ("reverse", "tcp:0"):
                return command[2].split(":")[1]
            return "com.android.chrome/.Main"

        with patch.object(lab_cases, "adb", adb), lab_cases.browser_page(None) as (package, url, loaded):
            self.assertEqual(package, "com.android.chrome")
            self.assertTrue(url.startswith("http://127.0.0.1:"))
            with build_opener(ProxyHandler({})).open(url) as response:
                self.assertIn(b"LabOnly729", response.read())
            self.assertTrue(loaded.wait(2))
        self.assertEqual(calls[-1][:2], ("reverse", "--remove"))

    def test_cleanup_after_failure_and_explicit_consent(self):
        with self.assertRaisesRegex(ValueError, "allow-notifications"):
            lab.main(["--runtime", str(self.root), "--adb", "test", "cases", "--allow-accessibility"])
        self.assertNotIn("a11y.connect", self.sim.operations)
        with self.assertRaisesRegex(ValueError, "allow-temporary-pin"):
            lab.main(["--runtime", str(self.root), "--adb", "test", "cases", "lock",
                      "--allow-accessibility", "--allow-notifications"])
        self.assertNotIn(("input", "keyevent", "KEYCODE_WAKEUP"), self.commands)
        with patch.object(lab_cases.Cases, "run", side_effect=ValueError("case failed")):
            with self.assertRaisesRegex(ValueError, "case failed"):
                self.run_cases("fields")
        self.assertFalse(self.sim.screens)
        self.assertIn(("setprop", "log.tag.EmulatteLab", "INFO"), self.commands)
