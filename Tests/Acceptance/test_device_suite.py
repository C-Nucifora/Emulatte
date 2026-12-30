"""Run the live runner over real sockets and shared memory in Linux CI."""

from contextlib import ExitStack, redirect_stdout
import io
import json
import os
from pathlib import Path
import re
import signal
import tempfile
import unittest
from unittest.mock import call, patch

from device_common import OPERATIONS, SAFE
from device_state import SETTINGS
from device_suite import PAGES, Suite, main, parse_args
from launch_frames import LaunchFrames
from protocol import Guest, Rejected, receive
from frames import Unavailable
from sim import Simulator
from sim.guest import DEFAULTS


class DeviceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.report = self.root / "report"
        self.output = io.StringIO()

    def start(self, **options):
        self.sim = Simulator(self.root, primary=True, icons=True, **options)
        self.sim.__enter__()
        self.addCleanup(self.sim.__exit__)
        self.sim.clipboard = "original"
        self.sim.obb["local.emulatte.lime"] = {"keep.obb": b"keep"}
        self.sim.downloads["keep"] = b"keep"
        self.sim.offset = -60

    def run_suite(self, *extra, expected=0):
        args = parse_args(["--runtime", str(self.root), "--output", str(self.report), *extra])
        with redirect_stdout(self.output):
            status = Suite(args, self.sim).run()
        self.assertEqual(status, expected, self.output.getvalue())
        data = json.loads((self.report / "results.json").read_text())
        self.assertEqual(data["schema_version"], 1)
        self.assertEqual(data["target"], "simulator")
        rows = data["results"]
        index = {r["check"]: r for r in rows}
        self.assertEqual(len(index), len(rows))
        md = (self.report / "results.md").read_text()
        self.assertEqual(len([line for line in md.splitlines() if line.startswith("|")]), len(rows) + 2)
        for row in rows:
            self.assertGreaterEqual(row["seconds"], 0)
            self.assertTrue(row["expected"])
            self.assertIn(f"| {row['check']} |", md)
            if row["status"] == "fail":
                self.assertIn(f"Expected {row['expected']}. Got ", md)
        return index

    def assert_restored(self):
        self.assertEqual(self.sim.settings, DEFAULTS)
        self.assertFalse(self.sim.held)
        self.assertFalse(self.sim.location)
        self.assertAlmostEqual(self.sim.offset, -60, delta=0.1)
        self.assertEqual(self.sim.clipboard, "original")
        self.assertEqual(self.sim.screens, {})
        self.assertEqual(self.sim.downloads, {"keep": b"keep"})
        self.assertEqual(self.sim.obb["local.emulatte.lime"], {"keep.obb": b"keep"})
        self.assertEqual(self.sim.installed, {})
        self.assertIsNone(self.sim.paused)
        self.assertTrue(all(value == "off" for value in self.sim.inputs.values()))

    def test_watch_check_accepts_revoked_access_without_requesting_it(self):
        self.start()
        self.sim.notifications = False
        suite = Suite(parse_args(["--runtime", str(self.root)]), self.sim)
        suite.notifications()
        self.assertEqual(self.sim.operations, ["notifications.status", "notifications.watch"])

    def test_lock_withdraws_posts_and_expires_their_ids_before_unlock(self):
        self.start()
        guest = Guest(self.root, timeout=1)
        with guest.request("notifications.watch") as (_, stream):
            self.assertEqual(receive(stream)["event"], "ready")
            self.sim.post_notification()
            token = receive(stream)["id"]
            guest.call("test.lock", locked=True)
            removal = receive(stream)
            self.assertEqual((removal["event"], removal["id"]), ("removed", token))
            self.sim.post_notification()
            guest.call("test.lock", locked=False)
            with self.assertRaises(Rejected) as expired:
                guest.call("notifications.dismiss", id=token)
            self.assertEqual(expired.exception.code, "stale")
            self.sim.post_notification()
            current = receive(stream)
            self.assertEqual(current["event"], "posted")
            self.assertNotEqual(current["id"], token)
            guest.call("notifications.dismiss", id=current["id"])
            removal = receive(stream)
            self.assertEqual((removal["event"], removal["id"]), ("removed", current["id"]))

    def test_revoking_notification_access_ends_the_watch_and_expires_its_ids(self):
        self.start()
        args = parse_args(["--runtime", str(self.root), "--output", str(self.report)])
        guest = Guest(self.root, args.timeout)
        with guest.request("notifications.watch") as (_, stream):
            self.assertEqual(receive(stream)["event"], "ready")
            self.sim.post_notification()
            token = receive(stream)["id"]
            self.sim.revoke_notifications()
            end = receive(stream)
            self.assertEqual((end["event"], end["code"]), ("disconnected", "revoked"))
            self.assertEqual(stream.read(1), b"")
            with self.assertRaises(Rejected) as denied:
                guest.call("notifications.watch")
            self.assertEqual(denied.exception.code, "revoked")

            # A fresh grant must not restore action IDs issued before revocation.
            self.sim.notifications = True
            with self.assertRaises(Rejected) as expired:
                guest.call("notifications.dismiss", id=token)
            self.assertEqual(expired.exception.code, "stale")

    def test_language_page_belongs_to_one_app(self):
        self.start()
        guest = Guest(self.root, timeout=1)
        package = self.sim.app["package"]
        self.assertTrue(guest.call("app.info", package=package)["languageSettings"])
        guest.call("app.settings", package=package, page="language", display=0)
        with self.assertRaises(Rejected):
            guest.call("app.settings", package=package, page="languages", display=0)
        with self.assertRaises(Rejected):
            guest.call("settings.open", page="language", display=0)
        self.sim.locked = True
        with self.assertRaises(Rejected) as locked:
            guest.call("app.settings", package=package, page="language", display=0)
        self.assertEqual(locked.exception.code, "locked")

    def test_every_operation_and_lock_rule(self):
        self.start()
        apk = self.root / "test.apk"
        apk.write_bytes(b"test")
        frames = LaunchFrames(self.sim, keep_painting=True)
        with patch("launch.observe", frames.observe):
            rows = self.run_suite("--interactive", "--apk", str(apk), "--install-package",
                                  "org.example.app", "--shutdown", "locked")
        readme = (Path(__file__).resolve().parents[2] / "Android/GuestService/README.md").read_text()
        table = readme.split("| `op` | Request fields |")[1].split("\n\n")[0]
        documented = set(re.findall(r"^\| `([\w.]+)`", table, re.M))
        self.assertEqual(documented, set(OPERATIONS), "Update the guest contract and README together")
        pages = readme.split("| `page` | Android action |")[1].split("\n\n")[0]
        self.assertEqual(PAGES, re.findall(r"^\| `([\w.]+)`", pages, re.M),
                         "Update settings.open pages in device_suite.py and sim/guest.py")
        missing = documented - set(self.sim.operations)
        self.assertFalse(missing, f"New guest operations: {sorted(missing)}. Add normal checks in "
                         "device_suite.py, lock rules in device_state.py and replies in sim/guest.py.")
        self.assertEqual(documented, set(self.sim.operations))
        for op in sorted(documented):
            self.assertIn("locked." + op, rows, f"Add {op} to device_state.py lock_matrix")
            self.assertEqual(rows["locked." + op]["status"], "pass", op)
            if op == "shutdown":  # The CLI test runs shutdown without the lock.
                continue
            self.assertTrue(any((name == op or name.startswith(op + ".")) and row["status"] == "pass"
                                for name, row in rows.items()), op)
        self.assertEqual({name for name, row in rows.items() if row["status"] == "skipped"},
                         {"adb.focus", "adb.denials", "shutdown.parent", "shutdown.sigterm", "shutdown.guest"})
        self.assertTrue((self.report / "launch.png").read_bytes().startswith(b"\x89PNG"))
        self.assertEqual(self.sim.shutdown, "guest")
        timings = rows["launch"]["evidence"]
        self.assertEqual(timings["png"], "launch.png")
        self.assertLess(timings["first_rgb_change_ms"], timings["frame_draw_ms"])
        self.assertEqual(timings["frame_draw_ms"], timings["draw_ms"])
        self.assertEqual(self.sim.text_operations, [(1, "commit", 1), (1, "commit", 2)] * 2)
        for code in ("busy", "stale", "refused", "disabled"):
            self.assertTrue(any(name.endswith("." + code) and row["status"] == "pass"
                                for name, row in rows.items() if name.startswith("a11y.")), code)
        self.assert_restored()

    def test_default_restores_without_prompts_or_shutdown(self):
        self.start()
        with patch("builtins.input", side_effect=AssertionError("unexpected prompt")):
            rows = self.run_suite()
        self.assertEqual({r["group"] for r in rows.values() if r["status"] == "pass"},
                         {"safe", "restore"})
        self.assertIsNone(self.sim.shutdown)
        self.assertFalse(self.sim.locked)
        self.assertNotIn("microphone on", self.sim.commands)
        self.assertNotIn("shutdown", self.sim.operations)
        self.assertEqual(self.sim.operations.count("file.export"), 1)  # Locked denial only.
        self.assert_restored()

    def test_runtime_without_observer_or_prompts(self):
        self.start()
        with redirect_stdout(self.output), patch("builtins.input", side_effect=AssertionError):
            status = main(["--runtime", str(self.root), "--output", str(self.report),
                           "--package", self.sim.app["package"]])
        self.assertEqual(status, 0, self.output.getvalue())
        report = json.loads((self.report / "results.json").read_text())
        self.assertEqual(report["target"], "live")
        launch = next(row for row in report["results"] if row["check"] == "launch")
        self.assertEqual(launch["status"], "pass")
        self.assertGreater(launch["evidence"]["frame_draw_ms"], 0)
        self.assertIsNone(launch["evidence"]["png"])
        self.assertEqual(list(self.report.glob("*.png")), [])
        self.assertEqual(self.sim.clipboard, "original")
        self.assertNotIn("clipboard.set", self.sim.operations)
        self.assertNotIn("file.export", self.sim.operations)
        self.assertNotIn("notifications.request", self.sim.operations)
        self.assertNotIn("shutdown", self.sim.operations)
        self.assertNotIn("microphone on", self.sim.commands)
        self.assert_restored()

    def test_simulator_cannot_authorise_another_runtime(self):
        self.start()
        args = parse_args(["--runtime", str(self.root / "other")])
        with self.assertRaisesRegex(ValueError, "Simulator and runtime must match"):
            Suite(args, self.sim)

    def test_shutdown_skips_a_bridge_before_any_action(self):
        self.start()
        suite = Suite(parse_args(["--runtime", str(self.root), "--interactive"]))
        with ExitStack() as stack, redirect_stdout(self.output), patch("subprocess.run") as ps, \
                patch("builtins.input") as prompt, patch("os.kill") as kill, patch.object(suite, "call") as rpc:
            suite.connect(stack)
            stack.enter_context(patch.object(suite.engine, "pid", return_value=os.getpid() + 1))
            control = stack.enter_context(patch.object(suite.engine, "control"))
            ps.return_value.stdout = "/usr/bin/python3\n"
            for path in ("guest", "locked", "sigterm", "parent"):
                suite.args.shutdown = path
                with self.subTest(path=path), self.assertRaisesRegex(Unavailable, "VMM"):
                    suite.shutdown(path)
            ps.side_effect = OSError("ps unavailable")
            suite.args.shutdown = "sigterm"
            with self.assertRaises(Unavailable):
                suite.shutdown("sigterm")
            prompt.assert_not_called()
            rpc.assert_not_called()
            kill.assert_not_called()
            self.assertFalse(control.mock_calls)
            self.assertEqual(self.output.getvalue(), "")

    def test_direct_engine_sigterm_and_exit_check(self):
        self.start()
        suite = Suite(parse_args(["--runtime", str(self.root), "--shutdown", "sigterm"]))
        pid = os.getpid() + 1
        with ExitStack() as stack, patch("subprocess.run") as ps, \
                patch("os.kill", side_effect=[None, ProcessLookupError]) as kill:
            suite.connect(stack)
            stack.enter_context(patch.object(suite.engine, "pid", return_value=pid))
            control = stack.enter_context(patch.object(suite.engine, "control"))
            control.recv.return_value = b""
            ps.return_value.stdout = "/some folder/avo-vmm-dev\n"
            suite.shutdown("sigterm")
            self.assertEqual(kill.call_args_list, [call(pid, signal.SIGTERM), call(pid, 0)])

    def test_filtered_subscription_sees_first_publication_at_launch(self):
        self.start(faults={"idle"})
        args = parse_args(["--runtime", str(self.root), "--output", str(self.report), "--timeout", "1"])
        self.report.mkdir()
        suite = Suite(args, self.sim)
        publish = self.sim.event
        subscriptions = []

        def first_layout(line):
            if line.startswith("frames "):
                subscriptions.extend(self.sim.subscribers.values())
            publish(line)

        with ExitStack() as stack, redirect_stdout(self.output), \
                patch("launch.observe", LaunchFrames(self.sim).observe), \
                patch.object(self.sim, "event", first_layout):
            suite.connect(stack)
            suite.list_apps()
            suite.send(f"display {suite.port} 96 80 60")
            suite.display = suite.mode(96, 80)
            self.assertEqual(self.sim.screens[suite.port].sequence, 0)
            suite.check("engine.subscribe.port", SAFE, "only requested port", suite.filtered)
            suite.unplug(True)
        self.assertIn({suite.port}, subscriptions)
        self.assertEqual({r["check"]: r["status"] for r in suite.rows},
                         {"engine.subscribe.port": "pass", "launch": "pass"}, self.output.getvalue())

    def test_host_fields_come_from_contract(self):
        self.start()
        suite = Suite(parse_args(["--runtime", str(self.root)]), self.sim)
        with patch.dict(OPERATIONS["host.state"]["request"], {"futureItem?": "boolean"}):
            with patch.object(suite, "call", return_value=dict(following=[*DEFAULTS, "futureItem"], held=[])):
                self.assertIn("futureItem", suite.following())
        for reply in [dict(following=[*DEFAULTS, "typo"], held=[]),
                      dict(following=list(DEFAULTS), held=["languages"])]:
            with patch.object(suite, "call", return_value=reply), self.assertRaises(ValueError):
                suite.following()

    def test_unset_android_settings_are_restored_after_both_configuration_writes(self):
        suite = Suite(parse_args(["--runtime", str(self.root), "--adb", "fixture"]))
        settings = {("system", "font_scale"): "1.0"}
        props = {"persist.sys.locale": "", "ro.product.locale": "en-US"}
        original = settings.copy()

        def shell(_, command, *args):
            if command == "getprop":
                return props[args[0]]
            if command == "setprop":
                self.assertEqual(args, ("persist.sys.locale", "''"))
                props[args[0]] = ""
                return
            self.assertEqual(command, "settings")
            op, namespace, name, *values = args
            key = namespace, name
            if op == "get":
                return settings.get(key, "null")
            self.assertEqual(op, "delete")
            del settings[key]

        def guest(op, **args):
            self.assertEqual(op, "host.state")
            for key in args.keys() - {"resume"}:
                value = args[key]
                if key == "appearance":
                    values = [1 if value == "light" else 2]
                elif key == "languages":
                    values = [",".join(value)]
                    props["persist.sys.locale"] = value[0]
                elif key == "fontScale":
                    values = [value]
                    settings[("system", "system_locales")] = "en-US"
                elif key == "hour24":
                    values = [24 if value else 12]
                elif key == "reduceMotion":
                    values = [int(not value)] * 3
                else:
                    values = [int(value), int(value), 2]
                settings.update(zip(SETTINGS[key], map(str, values)))
            return dict(following=list(DEFAULTS), held=[])

        with patch.object(suite, "adb", side_effect=shell), patch.object(suite, "call", side_effect=guest):
            for key in ("appearance", "fontScale", "languages", "hour24", "reduceMotion", "increaseContrast"):
                with self.subTest(item=key):
                    result = suite.apply(key)
                    self.assertNotEqual(result["applied"], result["restored"])
                    self.assertEqual(settings, original)
                    self.assertEqual(props["persist.sys.locale"], "")

    def test_obb_denials_do_not_count_as_invalid_input(self):
        self.start()
        for mode in ("obb_legacy", "obb_refused", "obb_unavailable"):
            with self.subTest(mode=mode), redirect_stdout(self.output):
                suite = Suite(parse_args(["--runtime", str(self.root)]), self.sim)
                self.sim.faults = {mode}
                suite.obb_checks()
                checks = {row["check"]: row for row in suite.rows}
                for name in ("obb.list", "obb.import.invalid.name", "obb.remove.invalid.missing"):
                    self.assertEqual(checks[name]["status"], "skipped")
                    message = checks[name]["evidence"]
                    self.assertIn("restart Android", message)
                    self.assertEqual("allow the guest" in message, mode != "obb_unavailable")
        with patch.object(suite, "call", side_effect=Rejected({"error": "unrelated"})):
            with self.assertRaisesRegex(ValueError, "unrelated"):
                suite.invalid_obb("obb.import", "single .obb file name", name="bad.txt", size=0)

    def test_wrong_peers_fail_and_restore(self):
        self.start(faults={"density", "frozen", "echo"})
        rows = self.run_suite("--timeout", "1", expected=1)
        failures = {name for name, row in rows.items() if row["status"] == "fail"}
        self.assertEqual(failures, {"launch", "clipboard.set", "display.density.72",
                                    "display.density.240", "display.density.480", "display.density.640"})
        self.assert_restored()

    def test_unknown_engine_commands_are_distinct_from_errors(self):
        self.start(unsupported={"motion", "stats", "location", "display", "pause"})
        rows = self.run_suite()
        for name in ("engine.motion", "engine.stats", "engine.location", "display.attach",
                     "engine.pause.resume"):
            self.assertEqual(rows[name]["status"], "not supported")
            self.assertIn("not supported by this engine", rows[name]["evidence"])
        self.assertEqual(rows["launch"]["status"], "skipped")
        self.assert_restored()

    def test_live_default_sends_no_accessibility_request(self):
        self.start()
        args = parse_args(["--runtime", str(self.root), "--output", str(self.report)])
        suite = Suite(args)
        with redirect_stdout(self.output):
            suite.accessibility()
        self.assertFalse(any(op.startswith("a11y.") for op in self.sim.operations))
        self.assertTrue(all(row["status"] == "skipped" for row in suite.rows))

    def test_bridge_accepts_swift_uuid_case_only_for_the_current_revision(self):
        self.start()
        guest = Guest(self.root, timeout=1)
        self.sim.accessibility_revision = "6dab051a-78db-453f-a72b-7fdfc146ded8"
        revision = guest.call("a11y.status")["revision"].upper()
        grant = "93cc0780-b49c-4dc4-9eae-79fcb393ea42"
        for wrong in ("0" + revision[1:], revision.replace("-", "")):
            with self.subTest(revision=wrong):
                with self.assertRaises(Rejected) as denied:
                    guest.call("a11y.connect", revision=wrong, grant=grant)
                self.assertEqual(denied.exception.code, "revoked")
        with guest.request("a11y.connect", revision=revision, grant=grant) as (_, stream):
            self.assertEqual(receive(stream)["event"], "ready")

    def test_bridge_checks_leave_a_revoked_service_off(self):
        self.start(faults={"revoked"})
        rows = self.run_suite()
        self.assertEqual(rows["a11y.connect"]["status"], "skipped")
        self.assertNotIn("a11y.connect", self.sim.operations)
        self.assert_restored()

    def test_bridge_timeout_is_reported_and_no_other_session_started(self):
        self.start(faults={"unavailable"})
        rows = self.run_suite(expected=1)
        self.assertIn("unavailable", rows["a11y.connect"]["evidence"])
        self.assertEqual(rows["a11y.connect.busy"]["status"], "skipped")
        self.assertEqual(rows["a11y.watch"]["status"], "skipped")
        self.assertEqual(rows["a11y.action"]["status"], "skipped")
        self.assert_restored()

    def test_smoke_engine_keeps_iconless_launchers_and_app_info(self):
        class WindowSimulator(Simulator):
            apps = [Simulator.app]

        sim = WindowSimulator(self.root)
        request = dict(package=sim.app["package"])
        self.assertFalse(sim.request("icon", request)["ok"])
        reply = sim.request("app.info", request)
        self.assertEqual(reply["activities"][0]["activity"], sim.app["activity"])

    def test_real_engine_errors_fail(self):
        self.start()
        command = self.sim.command
        def busy(line):
            if line.startswith("location ") and line != "location off":
                raise ValueError("location busy")
            return command(line)
        with patch.object(self.sim, "command", side_effect=busy):
            rows = self.run_suite(expected=1)
        self.assertEqual(rows["engine.location"]["status"], "fail")
        self.assertIn("location busy", rows["engine.location"]["evidence"])
        self.assert_restored()

    def test_existing_port_and_package_survive(self):
        self.start()
        self.sim.installed["org.example.app"] = [("base.apk", "existing")]
        with self.sim.lock:
            self.sim.command("display 1 96 80 60")
        rows = self.run_suite("--interactive", "--apk", "unused", "--install-package",
                              "org.example.app", expected=1)
        self.assertEqual(rows["display.attach"]["status"], "skipped")
        self.assertEqual(rows["install"]["status"], "fail")
        self.assertEqual(rows["uninstall"]["status"], "skipped")
        self.assertEqual(self.sim.installed["org.example.app"], [("base.apk", "existing")])
        self.assertEqual([cmd for cmd in self.sim.commands if cmd.startswith("display")],
                         ["display 1 96 80 60"])

    def test_cli_and_adb_guard(self):
        with redirect_stdout(self.output), patch("subprocess.run") as run:
            result = main(["--simulate", "--interactive", "--shutdown", "guest",
                           "--output", str(self.report)])
        self.assertEqual(result, 0, self.output.getvalue())
        run.assert_not_called()
        rows = json.loads((self.report / "results.json").read_text())["results"]
        self.assertEqual(next(r["status"] for r in rows if r["check"] == "shutdown.guest"), "pass")
        with self.assertRaises(SystemExit), patch("sys.stderr", io.StringIO()):
            parse_args(["--simulate", "--adb", "test"])

    def test_observation_or_restoration_only(self):
        args = parse_args(["--runtime", str(self.root), "--adb", "fixture"])
        suite = Suite(args)
        with patch.object(suite, "adb") as adb:
            adb.return_value = "0"
            self.assertEqual(suite.setting("global", "auto_time"), "0")
            adb.assert_called_once_with("shell", "settings", "get", "global", "auto_time")
            with self.assertRaises(ValueError):
                suite.delete_download("keep")
            self.assertEqual(adb.call_count, 1)
        with self.assertRaises(Unavailable):
            Suite(parse_args(["--runtime", str(self.root)])).location()
