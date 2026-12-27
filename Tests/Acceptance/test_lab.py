"""Drive the development lab through both simulator sockets."""

from contextlib import ExitStack, redirect_stderr, redirect_stdout
import io
import json
import socket
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

import lab
import lab_window
from sim import Service, Simulator


class LabTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.sim = stack.enter_context(Simulator(self.root, primary=True))
        self.props = {"ro.debuggable": "1", "ro.build.type": "userdebug",
                      "ro.build.fingerprint": "lab"}
        stack.enter_context(patch("lab.adb", side_effect=lambda *args: self.props[args[-1]]))

    def run_lab(self, *args):
        output = io.StringIO()
        with redirect_stdout(output), redirect_stderr(io.StringIO()):
            lab.main(["--runtime", str(self.root), *map(str, args)])
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def test_display_launch_and_cleanup(self):
        screen = self.run_lab("create", 1, 720, 1280, 60)[0]["display"]
        self.assertIn(screen, self.run_lab("displays")[0]["displays"])
        display = screen["id"]
        self.assertNotEqual(display, 1)
        app = self.sim.app
        self.run_lab("launch", display, app["package"])
        self.run_lab("launch", display, app["package"], app["activity"])
        self.assertEqual(self.sim.launches, [display, display])
        with self.assertRaises(ValueError):
            self.run_lab("launch", display, app["package"], "unknown")
        with self.assertRaises(ValueError):
            self.run_lab("create", 1, 720, 1280, 60)
        with self.assertRaises(ValueError):
            self.run_lab("remove", 1, display + 1)
        self.run_lab("remove", 1, display)
        self.assertFalse(self.sim.screens)

    def test_create_tracks_a_density_change_before_the_first_list(self):
        real = lab.Lab.screens
        calls = []

        def current(client):
            result = real(client)
            calls.append(result)
            result[1]["density"] += 1
            return result

        with patch.object(lab.Lab, "screens", current):
            screen = self.run_lab("create", 1, 720, 1280, 60)[0]["display"]
        self.assertEqual(screen, calls[-1][1])
        self.assertGreaterEqual(len(calls), 2)
        self.run_lab("remove", 1, screen["id"])

    def test_failed_create_cleans_up_the_panel_it_saw(self):
        with patch.object(lab.Lab, "screens", side_effect=ValueError("lost list")):
            with self.assertRaisesRegex(ValueError, "lost list"):
                self.run_lab("create", 1, 720, 1280, 60)
        self.assertFalse(self.sim.screens)

    def test_window_cases_refuse_an_older_image(self):
        for case in lab.WINDOW_CASES:
            with self.assertRaisesRegex(ValueError, "lacks window-port"):
                self.run_lab("cases", case)
        self.assertFalse(self.sim.screens)

    def test_window_cases_send_one_byte_then_one_request(self):
        observed = []
        original = Service.serve
        request = self.sim.request
        command = self.sim.command
        streams = {}
        leak = None
        button = "Copy sample"
        type_operation = self.sim.type_operation

        def start(args, *parts):
            nonlocal button
            if parts[:3] == ("shell", "am", "start"):
                panel = self.sim.screens[1]
                panel.editor, panel.package = True, lab_window.PACKAGE
                button = "Copy sample"
                return "Status: ok"
            self.assertEqual(parts[:3], ("shell", "am", "force-stop"))
            return ""

        def tree(peer):
            panel = self.sim.screens[1]
            bounds = [0, 0, 720, 1280]
            nodes = [dict(id=1, role="window", bounds=bounds, children=[2, 3]),
                     dict(id=2, role="textField", value=panel.text, bounds=bounds, children=[]),
                     dict(id=3, role="button", label=button, bounds=bounds, children=[], actions=["click"])]
            peer.sequence += 1
            peer.reply(dict(event="snapshot", seq=peer.sequence, focus=2, roots=[1],
                            nodes=nodes, truncated=False))

        def typed(peer, req):
            peer.reply(dict(event="caret"))
            result = type_operation(peer, req)
            if leak == "editor":
                self.sim.screens[1].text = ""
            self.sim.refresh_trees()
            return result

        def run(case):
            if case != "window-replug":
                return self.run_lab("cases", case)
            return self.run_lab("--adb", "test", "cases", case, "--allow-accessibility")

        def panel(line):
            old = self.sim.screens.get(1)
            reply = command(line)
            if line.startswith("display 1 ") and old:
                if line.endswith(" off"):
                    for op, peer in list(streams.items()):
                        try:
                            if op == leak:
                                peer.reply(dict(event="stale"))
                            peer.connection.shutdown(socket.SHUT_RDWR)
                        except OSError:
                            pass  # A one-shot check may already have closed the stream.
                    streams.clear()
                else:
                    # The simulator normally replaces panels even on a resize.
                    self.sim.screens[1].display = old.display
                    self.sim.screens[1].editor = old.editor
                    self.sim.screens[1].package = old.package
                    streams["displays.watch"].reply(dict(event="displays",
                                                        displays=[self.sim.screens[1].describe()]))
            return reply

        def image(op, req):
            reply = request(op, req)
            if op == "image.info":
                reply["image"]["features"].append("window-port")
            return reply

        def serve(peer):
            nonlocal button
            if not peer.rfile.peek().startswith(b"CONNECT 5702"):
                return original(peer)
            self.assertEqual(peer.rfile.readline(), b"CONNECT 5702\n")
            peer.wfile.write(b"OK 1024\n")
            port = peer.rfile.read(1)[0]
            req = peer.read()
            op = req["op"]
            observed.append((port, op, req.get("display"), req.get("port")))
            screen = self.sim.screens.get(port)
            if screen and op in ("displays", "displays.watch"):
                if op == "displays.watch":
                    streams[op] = peer
                peer.reply(dict(displays=[screen.describe()], event="displays"))
                if op == "displays.watch":
                    peer.rfile.read(1)
            elif screen and op == "display.density" and req.get("display") == screen.display \
                    and req.get("port") == port:
                peer.reply(request(op, req))
            elif screen and op == "display.density" and leak == "old display":
                peer.reply({})
            elif screen and op == "a11y.watch" and req.get("display") == screen.display:
                peer.stream(req)
            elif screen and op == "a11y.action" and req.get("display") == screen.display:
                if req["node"] == 3 and req["action"] == "click":
                    if button == "Copy sample":
                        self.sim.copy("Window sample")
                        button = "Clear sample"
                    else:
                        self.sim.copy("")
                        button = "Sample cleared"
                    self.sim.refresh_trees()
                    peer.reply({})
                else:
                    peer.reply(request(op, req))
            elif screen and op == "clipboard.get":
                peer.reply(request(op, req))
            elif screen and op == "text.attach" and req.get("port") == port:
                streams[op] = peer
                peer.stream(req)
            else:
                peer.reply(dict(ok=False, error="unknown operation"))

        with patch.object(Service, "serve", serve), patch.object(self.sim, "request", image), \
                patch.object(self.sim, "command", panel), patch.object(self.sim, "tree", tree), \
                patch.object(self.sim, "type_operation", typed), patch("lab_window.adb", start), \
                patch("lab_window.idle") as idle:
            with self.assertRaisesRegex(ValueError, "allow-accessibility"):
                self.run_lab("--adb", "test", "cases", "window-replug")
            self.assertFalse(self.sim.screens)
            for case in lab.WINDOW_CASES:
                rows = run(case)
                self.assertEqual(rows[-1]["case"], case)
                self.assertEqual(rows[-1]["event"], "complete")
                self.assertFalse(self.sim.screens)
                result, = [r for r in rows if r.get("event") == case]
                if case == "window-display":
                    own = result["display"]
                if case == "window-density":
                    self.assertEqual(result["restored"], 320)
                    self.assertEqual(result["density"], 300)
                if case == "window-replug":
                    self.assertTrue(result["display_closed"] and result["text_closed"])
                    self.assertTrue(result["same_unique_id"])
                    self.assertNotEqual(result["display"], result["replacement"])
                    self.assertIn((1, "commit", 1), self.sim.text_operations)
                    idle.assert_called_once_with(6)
                    self.assertIn((1, "a11y.watch", result["display"], None), observed)
                    self.assertIn((1, "a11y.action", result["display"], None), observed)
                    self.assertIn((1, "clipboard.get", None, None), observed)
                    self.assertFalse(self.sim.clipboard)
                    self.assertTrue(result["typed"] and result["stale_refused"])
                    self.assertIn((1, "display.density", result["display"], 1), observed)
            for byte in (0, 16, 255):
                self.assertIn((byte, "displays", None, None), observed)
            for op in ("displays.watch", "a11y.connect", "list", "file.import"):
                self.assertIn((1, op, None, None), observed)
            for op in ("launch", "content.offer"):
                self.assertIn((1, op, own, None), observed)
            for op in ("a11y.watch", "a11y.action"):
                self.assertIn((1, op, 0, None), observed)
            self.assertIn((1, "text.attach", None, 0), observed)
            self.assertIn((1, "display.density", 0, 1), observed)
            self.assertIn((1, "display.density", own, 0), observed)
            for leak in ("displays.watch", "text.attach"):
                with self.assertRaisesRegex(ValueError, "sent more data"):
                    run("window-replug")
                self.assertFalse(self.sim.screens)
            leak = "old display"
            with self.assertRaisesRegex(ValueError, "accepted display.density"):
                run("window-replug")
            leak = "editor"
            with self.assertRaisesRegex(TimeoutError, "committed text"):
                self.run_lab("--timeout", 1, "--adb", "test", "cases", "window-replug", "--allow-accessibility")
            with patch("lab_window.denied", side_effect=ValueError("unexpected acceptance")):
                with self.assertRaisesRegex(ValueError, "unexpected acceptance"):
                    self.run_lab("cases", "window-display")
            self.assertFalse(self.sim.screens)

    COMMANDS = (("cases",), ("displays",), ("create", 1, 720, 1280, 60), ("remove", 1, 8),
                ("launch", 0, "app"), ("log",), ("watch", 0, "--allow-accessibility"),
                ("field", 0, "--allow-accessibility"),
                ("lock", 0, "--bytes", 4096, "--allow-accessibility"))

    def test_refuses_release_and_unknown_engines_before_guest_access(self):
        for answer in ("stats subscribe-displays verified-boot", "stats", ""):
            with patch.object(self.sim, "command", return_value=answer):
                for args in self.COMMANDS:
                    with self.subTest(args=args), self.assertRaisesRegex(ValueError, "developer engine"):
                        self.run_lab(*args)
        self.assertFalse(self.sim.operations)

    def test_every_command_refuses_a_release_instance(self):
        original = self.sim.request

        def release(op, req):
            reply = original(op, req)
            if op == "image.info":
                reply["image"]["type"] = "user"
            return reply

        with patch.object(self.sim, "request", side_effect=release):
            for args in self.COMMANDS:
                with self.subTest(args=args), self.assertRaisesRegex(ValueError, "development"):
                    self.run_lab(*args)
        self.assertEqual(set(self.sim.operations), {"image.info"})
        self.assertEqual(set(self.sim.commands), {"features"})

    def test_log_requires_the_final_success_frame(self):
        self.assertGreater(self.run_lab("log")[0]["bytes"], 0)
        self.sim.faults.add("log_no_final")
        with self.assertRaises(ConnectionError):
            self.run_lab("log")

    def test_log_checks_both_sides_of_each_deadline(self):
        self.sim.faults.add("log_cooldown")
        self.sim.log_clock = lambda: self.now
        for mode, seconds in (("completed", 60), ("interrupted", 360)):
            self.now = 1000
            self.sim.next_log = 0
            if mode == "interrupted":
                self.sim.faults.add("log_interrupted")
            with patch.object(lab, "time", wraps=lab.time) as clock:
                clock.monotonic.side_effect = self.sim.log_clock
                clock.sleep.side_effect = self.advance
                rows = self.run_lab("log", "--check", mode)
            self.assertEqual([row["elapsed"] for row in rows if "code" in row], [0, seconds - 1])
            self.assertEqual(rows[-1]["checked"], seconds)
            self.assertEqual(rows[-1]["elapsed"], seconds + 1)
            self.assertGreater(rows[-1]["bytes"], 0)

    def advance(self, seconds):
        self.now += seconds

    def test_watch_and_action_share_the_live_grant(self):
        with patch("sys.stdin", io.StringIO('{"node":2,"action":"focus"}\n')):
            rows = self.run_lab("watch", 0, "--interactive", "--allow-accessibility")
        self.assertEqual([r["event"] for r in rows], ["snapshot", "action"])
        self.assertIn("received_ns", rows[0])
        self.assertEqual(self.sim.operations[-4:],
                         ["a11y.status", "a11y.connect", "a11y.watch", "a11y.action"])

    def test_watch_needs_permission_and_refuses_revoked_grants(self):
        with self.assertRaisesRegex(ValueError, "permission"):
            self.run_lab("watch", 0, "--once")
        self.assertNotIn("a11y.status", self.sim.operations)
        self.sim.faults.add("revoked")
        with self.assertRaises(lab.Unavailable):
            self.run_lab("watch", 0, "--once", "--allow-accessibility")
        self.assertNotIn("a11y.connect", self.sim.operations)

    def test_samples_use_the_current_editor_and_only_the_selected_field(self):
        screen = self.run_lab("create", 1, 720, 1280, 60)[0]["display"]
        self.sim.screens[1].editor = True
        self.sim.screens[1].text = "synthetic"
        dump = ("history: inputType=0x81\n  mInputStarted=true mInputViewStarted=true\n"
                "  mInputEditorInfo:\n    inputType=0x91 imeOptions=0\n  hintText=private")
        with patch("lab_watch.adb", return_value=dump), patch("sys.stdin", io.StringIO(
                '{"phase":"revealed-focused","node":2}\n')):
            rows = self.run_lab("--adb", "test", "field", screen["id"], "--allow-accessibility")
        self.assertNotIn("synthetic", str(rows[0]))
        self.assertEqual(rows[1]["node"]["value"], "synthetic")
        self.assertEqual(rows[1]["inputType"], "0x91")
        self.assertTrue(rows[1]["same_id"])
        self.assertNotIn("private", str(rows))

    def test_watch_keeps_sequence_across_lock_and_drops_old_nodes(self):
        def commands():
            self.sim.emit("a11y.watch", event="locked")
            with self.sim.lock:
                peer, = self.sim.watchers["a11y.watch"]
                self.sim.tree(peer)
            if not received.wait(2):
                self.fail("No second snapshot")
            yield '{"node":2,"action":"focus"}'

        received = threading.Event()
        emit = lab.emit

        def observe(**row):
            emit(**row)
            if row.get("seq") == 2:
                received.set()

        with patch("sys.stdin", commands()), patch.object(lab, "emit", observe):
            rows = self.run_lab("watch", 0, "--interactive", "--allow-accessibility")
        self.assertEqual([r["seq"] for r in rows if "seq" in r], [1, 2])
        self.assertIn("locked", [r["event"] for r in rows])

    def test_no_adb_observation_from_a_release_or_mismatched_build(self):
        for key in self.props:
            with patch.dict(self.props, {key: "other"}):
                with self.assertRaisesRegex(ValueError, "same debuggable"):
                    self.run_lab("--adb", "test", "field", 0, "--allow-accessibility")
        self.assertNotIn("a11y.connect", self.sim.operations)

    def test_fifty_moves_timing_and_typing_with_simulated_guest_events(self):
        import lab_timing

        trace = ["9 focus 1", "0 start 5"]
        focused = 2
        masking = False

        def tree(peer):
            bounds = [0, 0, 100, 100]
            nodes = [dict(id=1, role="window", bounds=bounds, children=[2, 3, 4])]
            for node in (2, 3, 4):
                nodes.append(dict(id=node, role="button" if node == 4 else "textField",
                                  bounds=bounds, children=[], focused=node == focused,
                                  password=masking and node == 3))
            peer.sequence += 1
            peer.reply(dict(event="snapshot", seq=peer.sequence, roots=[1], focus=focused,
                            truncated=False, nodes=nodes))

        original = self.sim.operation

        def operation(op, request):
            nonlocal focused
            if op != "a11y.action":
                return original(op, request)
            focused = request["node"]
            now = 10 * len(trace)
            trace.extend([f"0 focus {now}", f"0 finish {now+1}"])
            if focused != 4:
                trace.append(f"0 start {now+4}")
            peer, = self.sim.watchers["a11y.watch"]
            tree(peer)
            return {}

        def commands():
            nonlocal masking
            yield '{"measure":"focus","password":2,"next":3,"button":4}'
            masking = True
            yield '{"measure":"form","password":2,"next":3,"ordinary":[3]}'
            yield '{"measure":"form-end"}'
            trace.append("0 marks 20")
            yield '{"measure":"marks"}'
            trace.extend(["0 marks 1020", "9 marks 9999"])
            yield '{"measure":"marks"}'
            yield '{"measure":"begin"}'
            trace.extend(["0 restart 9000", "9 restart 9999", "0 restart 9005"])
            yield '{"measure":"end","keys":10}'

        with ExitStack() as stack:
            stack.enter_context(patch.object(self.sim, "tree", tree))
            stack.enter_context(patch.object(self.sim, "operation", operation))
            stack.enter_context(patch.object(lab_timing, "time"))
            stack.enter_context(patch.object(lab_timing, "adb", lambda *args: "\n".join(trace)))
            stack.enter_context(patch("sys.stdin", commands()))
            rows = self.run_lab("--adb", "test", "field", 0, "--allow-accessibility")
        moves = [row for row in rows if row["event"] == "move"]
        self.assertEqual([row["start_ms"] for row in moves], [4, None] * 25)
        self.assertEqual([row["finish_ms"] for row in moves], [1] * 50)
        forms = [row for row in rows if row["event"] == "form"]
        self.assertEqual([(r["phase"], r["masked"]) for r in forms],
                         [("one-second", 1), ("end", 1)])
        self.assertEqual([r["new"] for r in rows if r["event"] == "marks"], [0, 1000])
        self.assertEqual(rows[-1]["restarts_per_key"], 0.2)
        self.assertEqual(rows[-1]["restarts"], 2)

    def test_page_focus_interval_ends_when_the_input_also_claims_focus(self):
        with patch("lab_watch.time", wraps=lab.time) as clock:
            clock.monotonic_ns.side_effect = [1_000_000, 31_000_000, 84_000_000]

            def tree(peer):
                bounds = [0, 0, 100, 100]
                nodes = [dict(id=1, role="window", bounds=bounds, children=[2]),
                         dict(id=2, role="web", bounds=bounds, children=[3], focused=True),
                         dict(id=3, role="textField", bounds=bounds, children=[])]
                for seq in (1, 2, 3):
                    nodes[2]["focused"] = seq == 3
                    peer.reply(dict(event="snapshot", seq=seq, roots=[1], focus=2,
                                    truncated=False, nodes=nodes))

            ready = threading.Event()
            emit = lab.emit

            def observe(**row):
                emit(**row)
                if row.get("event") == "page-focus":
                    ready.set()

            def commands():
                self.assertTrue(ready.wait(2))
                yield ""

            with patch.object(self.sim, "tree", tree), patch.object(lab, "emit", observe), \
                    patch("sys.stdin", commands()):
                rows = self.run_lab("watch", 0, "--interactive", "--allow-accessibility")
            self.assertEqual(rows[-1]["observed_ms"], 83)
            self.assertEqual(rows[-1]["fields"], [3])

    def lock_cycle(self, leak=None):
        # Drive the reverse folder RPCs over the simulator socket. Keep the handle open
        # so the lab can distinguish a second operation from the already queued chunk.
        original = Service.stream
        drained = threading.Event()
        results = []

        def stream(peer, req):
            if req["op"] != "folder.attach":
                return original(peer, req)

            def request(op, **fields):
                peer.send(json.dumps(dict(v=1, op=op, **fields)).encode())

            peer.reply({})
            request("list", id=req["root"]["id"])
            file = peer.read()["entry"]
            results.append(peer.read()["done"])
            request("open", id=file["id"], mode="rw")
            handle = peer.read()["handle"]
            request("read", handle=handle, offset=0, size=4)
            results.append(peer.rfile.read(peer.read()["size"]))
            request("write", handle=handle, offset=0, size=1 << 20)
            peer.wfile.write(bytes(1 << 20))
            results.append((peer.read()["size"], self.sim.locked))
            if leak == "folder":
                request("read", handle=handle, offset=4, size=4)
            drained.set()
            peer.rfile.read(1)

        def step():
            self.sim.post_notification()
            yield
            self.sim.locked = True
            yield
            self.assertTrue(drained.wait(2))
            self.sim.post_notification()
            if leak == "tree":
                self.sim.emit("a11y.watch", event="announce", text="test")
            yield
            self.sim.locked = False
            self.sim.post_notification()
            yield

        with patch("builtins.input", side_effect=step()), patch.object(Service, "stream", stream):
            rows = self.run_lab("lock", 0, "--bytes", 2 << 20, "--allow-accessibility")
        self.assertEqual(results, [True, bytes(4), (1 << 20, True)])
        return rows

    def test_lock_during_snapshot_and_folder_write(self):
        rows = self.lock_cycle()
        self.assertEqual([r["event"] for r in rows], ["paused", "locked", "resumed"])
        self.assertEqual(rows[0]["write_bytes"], 1 << 20)
        self.assertEqual(rows[1]["drained_seq"], 1)
        self.assertEqual(rows[2]["seq"], 2)
        self.assertNotIn("Public", str(rows))

    def test_lock_rejects_announcement_while_locked(self):
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.lock_cycle("tree")

    def test_lock_rejects_second_folder_request_while_locked(self):
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.lock_cycle("folder")
