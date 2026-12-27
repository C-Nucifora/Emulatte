"""First-boot diagnostics must work without an engine, fixture or writable adb operation."""

from contextlib import redirect_stdout
import io
import json
import shlex
import subprocess
import unittest
from unittest.mock import patch

import lab
import lab_appop as probe


class InstallerAppOpTests(unittest.TestCase):
    def run_probe(self, samples, log="", kernel="", user="0"):
        calls = []
        sequence = iter(samples)
        initial = current = next(sequence)

        def run(command, **options):
            nonlocal current
            self.assertEqual(command[:3], ["adb", "-s", "fresh"])
            calls.append(command[3:])
            if command[3:] == ["wait-for-device"]:
                return subprocess.CompletedProcess(command, 0)
            self.assertEqual(command[3], "shell")
            args = tuple(command[4:])
            self.assertIn(args, [*probe.INFO, probe.CE, probe.BOOT, probe.STATE, probe.USER,
                                 probe.GET, ("ls", "-lZ", probe.SCRIPT), *probe.LOGS.values()])
            boot, ce, state, raw = current
            reply = {probe.INFO[0]: "1", probe.INFO[1]: "userdebug", probe.INFO[2]: "build",
                     probe.BOOT: boot, probe.CE: ce, probe.STATE: state, probe.GET: raw,
                     probe.USER: user, probe.LOGS["logcat"]: log, probe.LOGS["kernel"]: kernel,
                     ("ls", "-lZ", probe.SCRIPT): "u:object_r:system_file:s0"}[args]
            if args == probe.GET:
                current = next(sequence, current)
            if isinstance(reply, tuple):
                return subprocess.CompletedProcess(command, 1, "", reply[0])
            return subprocess.CompletedProcess(command, 0, reply + "\n", "")

        output = io.StringIO()
        with patch("subprocess.run", side_effect=run), patch("lab_appop.time.sleep"), \
                patch("lab.Lab", side_effect=AssertionError), redirect_stdout(output):
            lab.main(["--adb", "fresh", "cases", "installer-appop"])
        rows = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual(rows[0]["fingerprint"], "build")
        self.assertEqual(rows[-1]["event"], "complete")
        self.assertEqual(rows[1]["user_state"], initial[2])
        self.assertEqual(rows[-3]["phase"], "final")
        self.assertGreaterEqual(calls.count(["shell", *probe.GET]), 2)
        return rows[1:-2], rows[-2]

    def test_guard_matches_unset_history_and_explicit_choices(self):
        for raw, mode, decision in (
                ("No operations.\nDefault mode: default", "default", "grant"),
                (probe.OP + ": default; time=+2h ago", "default", "grant"),
                (probe.OP + ": deny; rejectTime=+2s ago", "deny", "preserve"),
                (probe.OP + ": allow", "allow", "preserve"),
                ("Uid mode: " + probe.OP + ": ignore\n" + probe.OP + ": default", "ignore", "preserve-uid"),
                ("No operations.", "unknown", "unmatched")):
            self.assertEqual(probe.mode(raw), (mode, decision))

    def test_boot_and_unlock_can_arrive_in_either_order(self):
        unset = "No operations.\nDefault mode: default"
        for second in (("1", "", "RUNNING_LOCKED", unset), ("", "true", "RUNNING_UNLOCKED", unset)):
            rows, evidence = self.run_probe([
                ("", "", "BOOTING", ("Error: No UID for " + probe.PACKAGE + " in user 0",)),
                second, ("1", "true", "RUNNING_UNLOCKED", probe.OP + ": allow")],
                kernel="init: Service 'exec 7 (/system/bin/sh " + probe.SCRIPT
                       + ")' (pid 123) exited with status 0 oneshot service took 0.1 seconds")
            self.assertEqual([r["mode"] for r in rows], ["unknown", "default", "allow", "allow"])
            self.assertEqual(evidence["exit_status"], 0)
            self.assertEqual(evidence["matches"], ["early-read-failed", "package-unresolved", "source-allowed"])

    def test_missing_logs_are_not_a_success_or_proof_that_init_did_not_run(self):
        _, evidence = self.run_probe([("1", "true", "RUNNING_UNLOCKED", probe.OP + ": default")],
                                     kernel=("Permission denied",), user="10")
        self.assertIsNone(evidence["exit_status"])
        self.assertIn("kernel", evidence["log_errors"])
        self.assertEqual(evidence["matches"], ["early-window-missed", "other-user",
                                              "init-exit-not-observed", "still-default"])

    def test_logcat_filter_keeps_only_the_two_guest_recovery_messages(self):
        restart = "   12.345  123  123 I EmulatteGuestService: restarting for expansion file access"
        failed = "   13.456  456  456 W EmulatteGuestService: could not check expansion file access"
        init = "init: " + probe.SCRIPT + " (pid 123) exited with status 0"
        denial = 'avc: denied { read } pid=123 comm="sh"'
        log = "\n".join([init, restart, failed, denial, restart.replace("Emulatte", "OtherEmulatte"),
                         failed + " details", "W EmulatteGuestService: java.io.IOException: private",
                         "I Other: EmulatteGuestService: restarting for expansion file access"])

        def filtered(source):
            # Run only the sed stage of the adb shell command.
            sed = shlex.split(probe.LOGS[source][0].split(" | ")[1])
            self.assertEqual(sed[0], "sed")
            return subprocess.check_output(sed, input=log + "\n", text=True)

        self.assertEqual(filtered("kernel").splitlines(), [init, denial])
        logcat = filtered("logcat")
        self.assertEqual(logcat.splitlines(), [init, restart, failed, denial])
        _, evidence = self.run_probe([("1", "true", "RUNNING_UNLOCKED", probe.OP + ": default")],
                                     log=logcat)
        self.assertEqual(evidence["guest_recovery"], [restart, failed])
        self.assertEqual(evidence["init"], [init])
        self.assertEqual(evidence["denials"], [denial])
        self.assertEqual(evidence["possible_denials"], [])
        self.assertEqual(evidence["appops_log"], [])
        self.assertIn("still-default", evidence["matches"])
        self.assertNotIn("source-allowed", evidence["matches"])

    def test_rerun_before_install_can_observe_a_later_grant(self):
        ready = ("1", "true", "RUNNING_UNLOCKED", probe.OP + ": default")
        granted = (*ready[:3], probe.OP + ": allow")
        rows, first = self.run_probe([("", "", "BOOTING", ready[3]), ready, ready, granted])
        self.assertEqual(rows[-1]["mode"], "default")
        self.assertIn("still-default", first["matches"])
        self.assertEqual(first["guest_recovery"], [])
        restart = "I EmulatteGuestService: restarting for expansion file access"
        rows, later = self.run_probe([granted], log=restart)
        self.assertEqual([row["mode"] for row in rows], ["allow", "allow"])
        self.assertIn("early-window-missed", later["matches"])
        self.assertIn("source-allowed", later["matches"])
        self.assertEqual(later["guest_recovery"], [restart])

    def test_correlates_denials_and_preserves_the_exact_denied_output(self):
        denied = probe.OP + ": deny; rejectTime=+1m ago"
        direct = 'avc: denied { read } pid=123 comm="sh"'
        possible = 'avc: denied { call } pid=124 comm="cmd"'
        rows, evidence = self.run_probe([
            ("", "", "RUNNING_LOCKED", probe.OP + ": allow"),
            ("1", "true", "RUNNING_UNLOCKED", denied)],
            log="\n".join(["init: Service 'exec 3 (" + probe.SCRIPT + ")' (pid 123) exited with status 1",
                           direct, possible, "unrelated log text"]))
        self.assertNotIn("unrelated", json.dumps(evidence))
        self.assertEqual(evidence["denials"], [direct])
        self.assertEqual(evidence["possible_denials"], [possible])
        self.assertEqual(rows[-1]["appops"], denied)
        self.assertIn("init-command-failed", evidence["matches"])
        self.assertIn("allow-no-longer-observed", evidence["matches"])
        self.assertIn("nondefault-preserved", evidence["matches"])

    def test_preview_never_runs_setup_or_changes_the_guest(self):
        output = io.StringIO()
        with patch("subprocess.run", side_effect=AssertionError), redirect_stdout(output):
            lab.main(["cases", "installer-appop", "--dry-run"])
        commands = output.getvalue()
        self.assertIn("cmd appops get --user 0", commands)
        self.assertIn("before the first install", commands)
        for write in ("appops set", "setprop", "install -", "locksettings", "logcat -c", "keyevent",
                      "reboot", "dismiss-keyguard", " root", "settings put"):
            self.assertNotIn(write, commands)
