from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from emulatte_acceptance import CHECKS, Run, main, parse_args, selected
from frames import Unavailable
from launch_frames import LaunchFrames
from sim import Screen, Service, Simulator

SCRIPT = Path(__file__).with_name("emulatte_acceptance.py")


class AcceptanceTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="emu-")
        self.addCleanup(directory.cleanup)
        self.runtime = Path(directory.name)
        self.sim = Simulator(self.runtime)
        self.sim.__enter__()
        self.addCleanup(self.sim.__exit__)
        self.output = self.runtime / "report"

    def arguments(self, *options):
        return ["--output", str(self.output), "--seconds", "0.15", "--size", "96x80",
                "--resize", "80x96", "--timeout", "1", "--startup-timeout", "1", *options]

    def invoke(self, *options):
        return subprocess.run([sys.executable, "-B", str(SCRIPT), *self.arguments(*options)],
                              text=True, capture_output=True, timeout=15)

    def run_cli(self, *options, expected=0):
        result = self.invoke("--runtime", str(self.runtime), *options)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        self.assertTrue((self.output / "report.md").is_file())
        return json.loads((self.output / "report.json").read_text())

    def failed_input(self, check):
        # Keep the socket limit for missing input feedback. Launch uses
        # scripted frame times so it cannot consume the visibility interval.
        output = io.StringIO()
        with redirect_stdout(output), patch("launch.observe", LaunchFrames(self.sim).observe):
            status = main(["--runtime", str(self.runtime), "--output", str(self.output),
                           "--size", "96x80", "--timeout", "0.25", "--startup-timeout", "1",
                           "--allow-accessibility", check])
        self.assertEqual(status, 1, output.getvalue())
        self.assertTrue((self.output / "report.md").is_file())
        report = json.loads((self.output / "report.json").read_text())
        self.assertEqual(report["checks"]["cleanup"]["status"], "pass", output.getvalue())
        return report

    def need_ring(self):
        try:
            Screen(1, 1, 64, 64, 60).close()
        except Unavailable as error:
            self.skipTest(str(error))

    def test_typing_needs_permission_before_reading_the_guest(self):
        self.need_ring()
        result = self.run_cli("type")
        self.assertEqual(result["checks"]["type"]["status"], "skip")
        self.assertFalse(any(op.startswith("a11y.") for op in self.sim.operations))

    def test_external_runtime_rejects_png_before_connecting(self):
        result = self.invoke("--runtime", str(self.runtime), "--png", "list", "engine")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("--png requires --simulate", result.stderr)
        self.assertFalse(self.output.exists())
        self.assertEqual(self.sim.operations, [])
        self.assertEqual(self.sim.commands, [])

    def test_simulation_excludes_external_sources(self):
        for option in ("--runtime", "--adb"):
            with self.subTest(option=option):
                result = self.invoke("--simulate", "--png", option, str(self.runtime), "list")
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(option, result.stderr)
                self.assertFalse(self.output.exists())

    def test_private_simulator_saves_synthetic_pictures(self):
        self.need_ring()
        result = self.invoke("--simulate", "--png", "tap", "resize")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual({p.stem for p in self.output.glob("*.png")},
                         {"first", "picture", "tap", "resize"})
        self.assertNotEqual((self.output / "picture.png").read_bytes(),
                            (self.output / "tap.png").read_bytes())

    def test_usage_measures_the_private_simulator(self):
        args = parse_args(["--simulate", "usage"])
        run = Run(args, self.sim)
        run.check_engine()
        self.addCleanup(run.engine.close)
        run.check_usage()
        self.assertEqual(run.metrics["pid"], os.getpid())
        self.assertGreater(run.metrics["rss_kib"], 0)
        self.assertGreaterEqual(run.metrics["cpu_percent"], 0)

    def test_usage_checks_the_peer_or_explicit_pid_before_sampling(self):
        run = Run(parse_args(["--runtime", str(self.runtime), "usage"]))
        run.check_engine()
        self.addCleanup(run.engine.close)
        peer = os.getpid() + 1
        with patch.object(run.engine, "pid", return_value=peer) as lookup, \
                patch("subprocess.run") as ps, patch("subprocess.check_output") as sample:
            sample.return_value = "2.5 512\n"
            ps.return_value.stdout = "/usr/bin/python3\n"
            for explicit in (None, peer):
                run.args.pid = explicit
                with self.subTest(pid=explicit), self.assertRaisesRegex(Unavailable, "--pid"):
                    run.check_usage()
            sample.assert_not_called()
            self.assertEqual(run.metrics, {})

            for explicit, name in ((None, "avo-vmm-dev"), (peer + 1, "avo-vmm")):
                run.args.pid = explicit
                lookup.reset_mock()
                ps.return_value.stdout = f"/some folder/{name}\n"
                run.check_usage()
                pid = explicit or peer
                self.assertEqual(lookup.called, explicit is None)
                self.assertEqual(ps.call_args.args[0], ["ps", "-p", str(pid), "-o", "comm="])
                self.assertEqual(sample.call_args.args[0][2], str(pid))
                self.assertEqual(run.metrics, dict(pid=pid, cpu_percent=2.5, rss_kib=512))

    def test_all_and_measurements(self):
        self.need_ring()
        # In this process, so that the launch timings come from stepped frames. On a live
        # clock a late reader can lose the transition frame.
        output = io.StringIO()
        frames = LaunchFrames(self.sim, keep_painting=True)
        with redirect_stdout(output), patch("launch.observe", frames.observe):
            status = main(self.arguments(
                "--runtime", str(self.runtime), "--all", "--allow-accessibility", "--port", "3",
                "--hz", "75", "--tap", "0", "1", "--activity",
                "local.emulatte.lime/local.emulatte.lime.DisplayActivity", "--text", "A"))
        self.assertEqual(status, 0, output.getvalue())
        report = json.loads((self.output / "report.json").read_text())
        cases = report["checks"]
        self.assertEqual(set(cases), set(CHECKS) | {"cleanup"})
        # An external --runtime has to identify a real VMM. This one is our own process.
        self.assertEqual({name for name, row in cases.items() if row["status"] == "skip"},
                         {"install", "export", "usage"})
        self.assertIsNone(self.sim.paused)
        self.assertFalse(self.sim.locked)
        self.assertEqual(self.sim.screens, {})
        self.assertEqual(self.sim.launches, [22, 24])
        self.assertIn("display 3 96 80 75", self.sim.commands)
        self.assertIn("display 3 80 96 75", self.sim.commands)
        index = self.sim.commands.index("touch 3 1:0:32767")
        self.assertEqual(self.sim.commands[index+1:index+6],
                         ["touch 3", "key 42 1", "key 30 1", "key 30 0", "key 42 0"])
        metrics = report["measurements"]
        self.assertTrue(metrics.keys().isdisjoint({"pid", "rss_kib", "cpu_percent"}))
        for key in ("first_list_ms", "cold_draw_ms", "warm_draw_ms", "fps"):
            self.assertGreater(metrics[key], 0)
        for prefix in ("cold_", "warm_"):
            self.assertIsNone(metrics[prefix + "displayed_ms"])
            self.assertEqual(metrics[prefix + "draw_ms"], metrics[prefix + "frame_draw_ms"])
            self.assertLess(metrics[prefix + "first_rgb_change_ms"], metrics[prefix + "draw_ms"])
        self.assertIn("exactly matched", cases["type"]["detail"])
        self.assertAlmostEqual(metrics["fps"], metrics["frame_events"] / 0.15, places=3)
        self.assertEqual(list(self.output.glob("*.png")), [])
        name, data = self.sim.imported
        self.assertEqual(report["import"], dict(name=name, size=len(data),
                                                sha256=hashlib.sha256(data).hexdigest()))

    def test_idle_display_publishes_only_after_each_launch(self):
        self.need_ring()
        self.sim.faults.add("idle")
        report = self.run_cli("resize", "warm")
        self.assertEqual(self.sim.launches, [8, 10])
        for name in ("resize", "replug", "warm", "cleanup"):
            self.assertEqual(report["checks"][name]["status"], "pass")
        self.assertGreater(report["measurements"]["warm_draw_ms"], 0)
        self.assertFalse(self.sim.screens)

    def retired_picture(self, mode, event):
        self.need_ring()
        frames = LaunchFrames(self.sim)

        def retire(engine, *args, **kwargs):
            result = frames.observe(engine, *args, **kwargs)
            engine.send(f"display {engine.port} {mode}")
            engine.wait(event, 0)
            return result

        args = parse_args(self.arguments("--simulate", "--png", "tap"))
        self.output.mkdir()
        output = io.StringIO()
        with redirect_stdout(output), patch("launch.observe", retire):
            status = Run(args, self.sim).run()
        self.assertEqual(status, 1, output.getvalue())
        checks = json.loads((self.output / "report.json").read_text())["checks"]
        self.assertEqual(checks["frame"]["status"], "fail")
        self.assertIn("display changed", checks["frame"]["detail"])
        self.assertEqual(checks["picture"]["status"], "skip")
        self.assertEqual(checks["tap"]["status"], "skip")
        self.assertEqual(checks["cleanup"]["status"], "pass")
        self.assertIn("| frame | fail |", (self.output / "report.md").read_text())
        self.assertFalse(list(self.output.glob("*.png")))
        self.assertFalse(self.sim.screens)

    def test_retired_display_after_visibility_keeps_the_report(self):
        self.retired_picture("off", "frames-off")

    def test_same_size_replacement_cannot_inherit_a_picture(self):
        self.retired_picture("96 80", "frames")

    def test_unpainted_display_can_be_removed_without_launching_an_app(self):
        self.need_ring()
        self.sim.faults.add("idle")
        report = self.run_cli("replug")
        self.assertEqual(report["checks"]["cleanup"]["status"], "pass")
        self.assertEqual(self.sim.launches, [])
        self.assertFalse(self.sim.screens)

    def test_warm_launch_still_needs_app_content(self):
        self.need_ring()
        original = self.sim.request

        def freeze_second_launch(op, req):
            if op == "launch" and self.sim.launches:
                self.sim.faults.add("frozen")
            return original(op, req)

        with patch.object(self.sim, "request", freeze_second_launch):
            report = self.run_cli("warm", expected=1)
        self.assertEqual(report["checks"]["replug"]["status"], "pass")
        self.assertEqual(report["checks"]["warm"]["status"], "fail")
        self.assertIn("No sustained app picture", report["checks"]["warm"]["detail"])
        self.assertFalse(self.sim.screens)

    def test_published_layout_still_needs_frames_off(self):
        self.need_ring()
        original = self.sim.event

        def drop_removal(line):
            if not line.startswith("frames-off "):
                original(line)

        with patch.object(self.sim, "event", drop_removal):
            report = self.run_cli("warm", expected=1)
        self.assertEqual(report["checks"]["frame"]["status"], "pass")
        self.assertEqual(report["checks"]["replug"]["status"], "fail")
        self.assertEqual(report["checks"]["warm"]["status"], "skip")
        self.assertFalse(self.sim.screens)

    def test_replug_waits_for_a_delayed_layout_without_frames_off(self):
        self.need_ring()
        args = parse_args(["--runtime", str(self.runtime), "--size", "96x80",
                           "--timeout", "1", "replug"])
        run = Run(args)
        run.check_engine()
        self.addCleanup(run.engine.close)
        publish = self.sim.event
        read = run.engine.event
        pending = []

        def delayed(line):
            if not line.startswith("frames-off "):
                pending.append(line)

        def read_event(deadline):
            # The subscription catches up only when the runner waits for it.
            while pending:
                publish(pending.pop(0))
            return read(deadline)

        with patch.object(self.sim, "event", delayed), patch.object(run.engine, "event", read_event):
            run.check_attach()
            self.assertTrue(pending[0].startswith("frames "))
            with self.assertRaises(TimeoutError):
                run.check_replug()
        self.assertIsNotNone(run.engine.layout)
        self.assertFalse(self.sim.screens)

    def test_warm_content_must_persist_on_the_same_display(self):
        self.need_ring()
        original = self.sim.event
        removed = False

        def unplug_after_warm_frame(line):
            nonlocal removed
            original(line)
            if (line.startswith("frame ") and len(self.sim.launches) == 2
                    and self.sim.screens[1].sequence == 2):
                removed = True
                self.sim.command("display 1 off")

        self.sim.faults.add("idle")
        with patch.object(self.sim, "event", unplug_after_warm_frame):
            report = self.run_cli("warm", expected=1)
        self.assertTrue(removed)
        self.assertEqual(report["checks"]["replug"]["status"], "pass")
        self.assertEqual(report["checks"]["warm"]["status"], "fail")
        self.assertEqual(report["checks"]["cleanup"]["status"], "pass")

    def test_idle_touch_announces_the_layout_before_drawing(self):
        self.need_ring()
        self.sim.faults.add("idle")
        with self.sim.lock, patch.object(self.sim, "event") as publish:
            self.sim.command("display 1 96 80 60")
            publish.assert_not_called()
            self.sim.command("touch 1 1:0:0")
            self.assertEqual([call.args[0] for call in publish.call_args_list],
                             [self.sim.screens[1].layout, "frame 1 1"])
            self.sim.command("display 1 off")

    def test_interactive_export_and_install(self):
        apk = self.runtime / "test.apk"
        apk.write_bytes(b"simulated payload")
        report = self.run_cli("--interactive", "--apk", str(apk), "--install-package",
                              "org.example.test", "export", "install")
        self.assertEqual(list(report["checks"]), ["import", "export", "install"])
        self.assertTrue(all(c["status"] == "pass" for c in report["checks"].values()))

    def test_android_import_receipt_does_not_claim_verification(self):
        original = Service.send

        def name_only(peer, payload):
            reply = json.loads(payload)
            del reply["size"], reply["sha256"]
            original(peer, json.dumps(reply).encode())

        with patch.object(Service, "send", name_only):
            report = self.run_cli("import")
        self.assertIn("receipt only", report["checks"]["import"]["detail"])

    def test_wrong_export_bytes_fail_the_hash_check(self):
        original = Service.send

        def corrupt(peer, payload):
            if len(payload) == 65536:
                payload = bytes([payload[0] ^ 1]) + payload[1:]
            original(peer, payload)

        with patch.object(Service, "send", corrupt):
            report = self.run_cli("--interactive", "export", expected=1)
        self.assertIn("sha256 mismatch", report["checks"]["export"]["detail"])

    def test_retry_when_guest_is_still_starting(self):
        original = Service.handle
        connections = []

        def starting(peer):
            connections.append(peer.client_address)
            if len(connections) == 1:
                peer.rfile.readline()
                peer.wfile.write(b"ERR unavailable\n")
            else:
                original(peer)

        with patch.object(Service, "handle", starting):
            report = self.run_cli("list")
        self.assertEqual(len(connections), 2)
        self.assertGreaterEqual(report["measurements"]["first_list_ms"], 500)

    def test_missing_shared_memory_skips_dependent_checks(self):
        with patch("sim.open_shm", side_effect=Unavailable()):
            report = self.run_cli("frame")
        self.assertEqual(report["checks"]["frame"]["status"], "skip")

    def test_existing_fixture_lock_is_preserved(self):
        self.need_ring()
        self.sim.locked = True
        self.run_cli("locked")
        self.assertTrue(self.sim.locked)

    def test_gated_checks_do_not_import_or_open_a_picker(self):
        report = self.run_cli("install", "export")
        self.assertEqual(list(report["checks"]), ["export", "install"])
        self.assertTrue(all(c["status"] == "skip" for c in report["checks"].values()))

    def test_guest_only_checks_need_no_control_socket(self):
        report = self.run_cli("list", "displays", "clipboard", "notifications")
        self.assertEqual(self.sim.commands, [])
        self.assertTrue(self.sim.clipboard)
        self.assertEqual(report["displays"], [])

    def test_refuses_an_occupied_port(self):
        self.need_ring()
        self.sim.command("display 1 96 80 60")
        report = self.run_cli("attach", expected=1)
        self.assertIn("already in use", report["checks"]["attach"]["detail"])
        self.assertEqual(self.sim.commands, ["display 1 96 80 60"])

    def test_cleanup_and_independent_checks_after_launch_failure(self):
        self.need_ring()
        report = self.run_cli("--activity", "bad/package", "tap", "resize", expected=1)
        cases = report["checks"]
        self.assertEqual(cases["launch"]["status"], "fail")
        self.assertEqual(cases["tap"]["status"], "skip")
        self.assertEqual(cases["resize"]["status"], "pass")
        self.assertEqual(cases["cleanup"]["status"], "pass")
        self.assertFalse(self.sim.screens)

    def test_unchanged_picture_fails_and_input_is_released(self):
        self.need_ring()
        original = self.sim.command

        def ignore_touch(line):
            if line.startswith("touch"):
                self.sim.commands.append(line)
                if line != "touch 1":
                    self.sim.paint(self.sim.screens[1])
            else:
                original(line)

        with patch.object(self.sim, "command", ignore_touch):
            report = self.failed_input("tap")
        self.assertEqual(report["checks"]["picture"]["status"], "pass")
        self.assertEqual(report["checks"]["tap"]["status"], "fail")
        self.assertIn("Waiting for engine event", report["checks"]["tap"]["detail"])
        self.assertIn("touch 1", self.sim.commands)
        self.assertFalse(self.sim.screens)

    def test_generic_denial_is_not_a_lock_result(self):
        self.need_ring()
        original = self.sim.request

        def denied(op, req):
            if op == "launch":
                return dict(ok=False, error="Unlock Android")
            return original(op, req)

        with patch.object(self.sim, "request", denied):
            report = self.run_cli("locked", expected=1)
        self.assertEqual(report["checks"]["locked"]["status"], "fail")
        self.assertFalse(self.sim.locked)

    def test_clipboard_rejects_unrelated_errors(self):
        original = self.sim.request

        def denied(op, req):
            if op == "clipboard.get":
                return dict(ok=False, error="Guest unavailable")
            return original(op, req)

        with patch.object(self.sim, "request", denied):
            report = self.run_cli("clipboard", expected=1)
        self.assertEqual(report["checks"]["clipboard"]["status"], "fail")

    def test_no_startup_retries_for_user_operations(self):
        calls = []

        def reject(op, req):
            calls.append(op)
            return dict(ok=False, error="Denied")

        with patch.object(self.sim, "request", reject):
            self.run_cli("clipboard", expected=1)
        self.assertEqual(calls, ["clipboard.set"])

    def test_transition_alone_never_reaches_input(self):
        self.need_ring()
        self.sim.faults.add("frozen")
        report = self.failed_input("type")
        self.assertEqual(report["checks"]["frame"]["status"], "fail")
        self.assertIn("No sustained app picture", report["checks"]["frame"]["detail"])
        for name in ("picture", "tap", "type"):
            self.assertEqual(report["checks"][name]["status"], "skip")
        self.assertFalse(any(c.startswith(("touch", "key")) for c in self.sim.commands))

    def test_acknowledged_keys_without_visible_text_fail(self):
        self.need_ring()
        self.sim.faults.add("ignore_keys")
        report = self.failed_input("type")
        self.assertEqual(report["checks"]["tap"]["status"], "pass")
        self.assertEqual(report["checks"]["type"]["status"], "fail")
        self.assertIn("Waiting for snapshot after seq=1", report["checks"]["type"]["detail"])
        self.assertIn("key 18 0", self.sim.commands)

    def test_zero_duration_does_not_pass_pause(self):
        self.sim.faults.add("zero_pause")
        result = self.run_cli("pause", expected=1)
        self.assertIn("got 0 ms", result["checks"]["pause"]["detail"])
        self.assertIsNone(self.sim.paused)

    def test_check_selection(self):
        args = parse_args(["--runtime", str(self.runtime), "type"])
        self.assertEqual(selected(args), ["engine", "list", "displays", "attach", "launch",
                                          "frame", "picture", "tap", "type"])
