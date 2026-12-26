"""Run the headless footprint lab against disposable host and guest stand-ins."""

from contextlib import redirect_stderr, redirect_stdout
import ctypes
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

LAB = Path(__file__).resolve().parents[1] / "Lab"
with patch.object(sys, "path", [str(LAB), *sys.path]):
    import footprint
    import footprint_metrics as metrics


class Process:
    def __init__(self, pid):
        self.pid = pid

    def sample(self):
        now = time.monotonic_ns()
        return dict(host_ns=now, cpu_ns=now // 4, rss_bytes=4096, threads=5, fds=7)


class FootprintTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for name in ("ps", "sysctl", "sw_vers", "footprint", "avo-vmm-dev", "adb"):
            path = self.root / name
            shutil.copyfile(Path(__file__).with_name("footprint_tools.py"), path)
            path.chmod(0o700)
        (self.root / "EmulatteLab.apk").touch()
        self.args = SimpleNamespace(engine=self.root / "avo-vmm-dev", images=self.root,
                                    renderer=self.root, output=self.root / "results", bundle=self.root)
        self.lab = footprint.Lab(self.args)
        self.calls = self.root / "calls"
        for mock in (patch.dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                                FOOTPRINT_TEST=str(self.root), ANDROID_SERIAL="unrelated",
                                ADB_SERVER_SOCKET="tcp:localhost:5037"),
                     patch.object(footprint, "Process", Process), patch.object(footprint, "IDLE", 1),
                     patch.object(footprint, "OPEN", 1), patch.object(footprint, "CLOSED", 1)):
            mock.start()
            self.addCleanup(mock.stop)

    def clean(self, count):
        children = [line.split(" ", 2) for line in self.calls.read_text().splitlines()
                    if line.startswith("child ")]
        self.assertEqual(len(children), count)
        for _, pid, folder in children:
            self.assertFalse(Path(folder).exists())
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid), 0)
        self.assertTrue((self.root / "EmulatteLab.apk").is_file())

    def test_both_boot_modes_and_host_metrics(self):
        with redirect_stdout(io.StringIO()):
            self.lab.execute()
        self.clean(4)
        data = json.loads((self.args.output / "footprint.json").read_text())
        self.assertEqual(list(data["phases"]), ["idle", "app", "closed", "return_idle"])
        self.assertEqual(data["mac"]["model"], "Mac14,7")
        self.assertEqual(data["return_minus_idle"]["footprint_bytes"]["median"], -200000)
        self.assertEqual(data["warnings"], [])
        for boot in data["boots"]:
            self.assertTrue(boot["shutdown_accepted"] and boot["cleanup_verified"])
            self.assertEqual(boot["image"]["stockBuild"], "42")
        for phase in data["phases"].values():
            row, = phase["samples"]
            self.assertEqual(row["gpu"]["resources"], 40)
            self.assertEqual(row["stats"]["cpu0.hvc"], 43)
            self.assertAlmostEqual(row["cpu_percent"], 25, places=5)
        calls = self.calls.read_text()
        self.assertEqual(calls.count("--return-free-memory"), 1)
        self.assertEqual(calls.count("guest shutdown"), 2)
        self.assertEqual(calls.count("install -t"), 1)
        self.assertLess(calls.index(".LabActivity"), calls.index("force-stop"))

    def test_no_return_flag_when_absent(self):
        (self.root / "old").touch()
        with redirect_stdout(io.StringIO()), patch.object(self.lab, "measure") as measure:
            self.lab.execute()
        measure.assert_called_once_with(False)
        self.assertIn("skipped", self.lab.report["warnings"][0])

    def test_refuses_other_engine_before_creating_anything(self):
        (self.root / "busy").touch()
        with self.assertRaisesRegex(RuntimeError, "702 .*Some App.*avo-vmm"):
            self.lab.execute()
        self.assertFalse(self.args.output.exists())
        self.assertEqual(len(self.calls.read_text().splitlines()), 1)

    def test_failed_start(self):
        (self.root / "fail").touch()
        with redirect_stderr(io.StringIO()), self.assertRaisesRegex(RuntimeError, "exited 75"):
            self.lab.execute()
        self.clean(1)
        self.assertNotIn("adb ", self.calls.read_text())

    def test_interrupt_shuts_down_only_our_children(self):
        with patch.object(self.lab, "phase", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            self.lab.execute()
        self.clean(2)
        self.assertIn("guest shutdown", self.calls.read_text())
        self.assertFalse(self.args.output.exists())

    def test_preview_needs_no_device(self):
        output = io.StringIO()
        with redirect_stdout(output):
            footprint.preview(self.args)
        self.assertFalse(self.calls.exists())
        for part in ("--features", "server nodaemon", "CONNECT 5701", "stats", "footprint -p",
                     "--return-free-memory", "install -t", "force-stop", "shutdown"):
            self.assertIn(part, output.getvalue())

    def test_does_not_claim_an_existing_output_directory(self):
        self.args.output.mkdir()
        marker = self.args.output / "keep"
        marker.touch()
        with self.assertRaises(FileExistsError):
            self.lab.execute()
        self.assertTrue(marker.exists())
        self.assertNotIn("cuttlefish", self.calls.read_text())

    def test_overrun_skips_slots_and_absent_gpu_stays_missing(self):
        clock = SimpleNamespace(now=self.lab.started)
        clock.monotonic = lambda: clock.now
        clock.monotonic_ns = lambda: int(clock.now * 1e9)
        clock.sleep = lambda duration: setattr(clock, "now", clock.now + duration)
        process = Process(1)
        process.sample = lambda: dict(cpu_ns=clock.monotonic_ns(), host_ns=clock.monotonic_ns(),
                                      threads=2, fds=10, rss_bytes=1234)

        def slow_tool(cmd):
            clock.sleep(1.1)
            return "phys_footprint: 1500"

        with patch.object(footprint, "time", clock), patch.object(self.lab, "run", side_effect=slow_tool), \
                redirect_stdout(io.StringIO()):
            self.lab.phase("idle", 4, process, lambda: {"test": 1}, metrics.GPU(io.BytesIO()), self.root)
        phase = self.lab.report["phases"]["idle"]
        self.assertEqual([r["slot"] for r in phase["samples"]], [1, 3])
        self.assertEqual(phase["missed"], 2)
        self.assertTrue(all(r["gpu"] is None for r in phase["samples"]))
        self.assertEqual(len(self.lab.report["warnings"]), 2)
        samples = [dict(phase["samples"][0], threads=n) for n in range(1, 21)]
        self.assertEqual(metrics.summary(samples)["threads"], dict(n=20, median=10.5, p95=19, maximum=20))

    def test_deadline_reserves_time_for_cleanup(self):
        # Subtracting two large clock readings can lose the last bit.
        self.assertEqual(self.lab.deadline, self.lab.started + 24 * 60)
        with patch.object(footprint.time, "monotonic", return_value=self.lab.deadline):
            with self.assertRaisesRegex(TimeoutError, "deadline"):
                self.lab.execute()
        self.assertFalse(self.calls.exists())

    def test_current_ledger_only(self):
        path = self.root / "test.json"
        path.write_text('{"processes":[{"phys_footprint":1234,"phys_footprint_peak":9999}]}')
        self.assertEqual(metrics.physical("phys_footprint_peak: 9999", path), 1234)
        self.assertEqual(metrics.physical("Physical footprint: 1,111 bytes", path), 1111)
        path.unlink()
        with self.assertRaises(ValueError):
            metrics.physical("phys_footprint_peak: 9999\nTOTAL 700", path)

    def test_darwin_ticks_and_real_descriptors_not_buffer_capacity(self):
        proc = object.__new__(metrics.Process)
        proc.pid, proc.numer, proc.denom = 100, 125, 3
        data = proc.TASK.pack(4096, 111, 24, 12, 0, 0, *([0] * 9), 29, 2, 0)

        def info(pid, flavour, arg, buf, size):
            if flavour == 4:
                ctypes.memmove(buf, data, len(data))
                return len(data)
            return 64 if buf is None else 24

        proc.info = info
        row = proc.sample()
        self.assertEqual((row["cpu_ns"], row["threads"], row["fds"], row["rss_bytes"]),
                         (1500, 29, 3, 111))

    def test_partial_gpu_record_and_age(self):
        log = io.BytesIO(b"[gpu] ctx=1 res=2 blobs=3 mapped=4MiB")
        gpu = metrics.GPU(log)
        self.assertIsNone(gpu.sample(1))
        log.seek(0, 2)
        log.write(b" fences=0\n")
        log.seek(0)
        self.assertEqual(gpu.sample(2)["mapped_mib"], 4)
        self.assertEqual(gpu.sample(3000000002)["age_s"], 3)


if __name__ == "__main__":
    unittest.main()
