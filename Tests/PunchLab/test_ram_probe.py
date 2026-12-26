"""ram_probe.py on Linux, with stand-ins for the Mac's tools and a smaller
volume. They show what it does when something goes wrong, and nothing about APFS."""

import concurrent.futures
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import ram_probe as probe

HURTS = ("", "no-memory", "pressure", "swap", "less-memory", "ssd", "ioreg", "long", "hang", "input-output", "late-room", "endless", "sync",
         "stuck", "silent", "keeper", "watch", "die", "interrupt", "stays", "stays-once", "other-volume", "left")
SIZE, CEILING = 20 * probe.MB, 50 * probe.MB  # as in standins/ram.py


class Run:
    def __init__(self, root, hurt):
        self.folder = Path(root, hurt or "good")
        self.mac, self.volumes = self.folder / "mac", self.folder / "volumes"
        self.mac.mkdir(parents=True)
        self.volumes.mkdir()
        self.environment = {**os.environ, "MAC": str(self.mac), "VOLUMES": str(self.volumes), "HURT": hurt,
                            "PATH": f"{HERE}/standins/mac:{os.environ['PATH']}"}
        if hurt == "left":
            (self.mac / "disk").touch()
            (self.mac / "volume").write_text("/Volumes/RAMPROBE00000000")
        began = time.monotonic()
        self.code, self.out = self.start()
        self.seconds = time.monotonic() - began
        time.sleep(1.5 if hurt in ("die", "silent") else 0)  # the keeper and the watcher outlive it
        self.processes = [line for line in subprocess.run(["ps", "-ww", "-axo", "pid=,command="], capture_output=True, text=True).stdout.splitlines()
                          if "standins/ram.py" in line and self.ours(line.split()[0])]

    def start(self, *args):
        done = subprocess.run([sys.executable, "-B", HERE / "standins/ram.py", *args], env=self.environment, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=60)
        return done.returncode, done.stdout + done.stderr

    def ours(self, pid):
        try:
            return f"MAC={self.mac}".encode() in Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
        except OSError:
            return False

    def rows(self):
        return [json.loads(line) for line in self.out.splitlines() if line.startswith("{")]

    def written(self):
        path = self.mac / "bytes"
        return sum(map(int, path.read_text().split())) if path.exists() else 0


class RamProbeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        shared = Path("/dev/shm")
        root = cls.enterClassContext(tempfile.TemporaryDirectory(prefix="ram-probe.", dir=shared if shared.is_dir() else None))
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            cls.runs = dict(zip(HURTS, pool.map(lambda hurt: Run(root, hurt), HURTS)))

    def ended(self, hurt, why, code=1):
        """It failed for that reason, and nothing of it is left."""
        run = self.runs[hurt]
        self.assertEqual(run.code, code, run.out)
        self.assertRegex(run.out, why)
        self.assertNotIn("STILL THERE", run.out)
        self.nothing_left(run)
        return run

    def nothing_left(self, run):
        self.assertEqual((run.processes, list(run.volumes.iterdir()), (run.mac / "disk").exists()), ([], [], False), run.out)
        self.assertLessEqual(run.written(), CEILING)

    def test_it_fills_and_frees_twice(self):
        run = self.runs[""]
        self.assertEqual(run.code, 0, run.out)
        self.nothing_left(run)
        full = [row for row in run.rows() if row["what"] == "the volume is full"]
        self.assertEqual([row["round"] for row in full], [1, 2])
        self.assertTrue(all(SIZE - 2 * probe.BLOCK < row["asked"] <= SIZE for row in full), full)
        self.assertEqual([row["killed"] for row in run.rows() if row["what"] == "there is room again"], [False, True])
        last = run.rows()[-1]
        self.assertEqual((last["what"], last["swap_grew"], last["mac_wrote"]), ("PASSED", 0, 0))
        self.assertLessEqual(run.written(), last["allowed"])
        self.assertLessEqual(last["allowed"], CEILING)

    def test_it_refuses_to_start(self):
        for hurt, why in (("no-memory", "REFUSED: 625 MiB of memory are free, and it needs 1024. Inactive memory does not count"),
                          ("pressure", r"REFUSED: macOS says that memory is short \(level 2\)")):
            run = self.ended(hurt, why, code=2)
            self.assertNotIn("attach", (run.mac / "asked").read_text())
        run = self.runs["left"]
        self.assertEqual((run.code, "REFUSED: an earlier probe left /dev/disk9" in run.out), (2, True), run.out)

    def test_each_limit_ends_it(self):
        for hurt, why in (("swap", "swap grew by 41 MB, and 32 are the limit"), ("less-memory", "only 312 MiB of memory are free"),
                          ("ssd", "this Mac wrote 300 MB meanwhile"), ("ioreg", "ioreg does not say"), ("long", "it took longer than 1 seconds")):
            run = self.ended(hurt, f"FAILED: {why}")
            if hurt != "long":
                self.assertLessEqual(run.written(), 2 * probe.PIECE, "one permission after the reading that it depends on")

    def test_a_write_is_allowed_first_and_counts_in_full(self):
        run = self.ended("endless", "FAILED: the next write would go over 50 MB in all")
        self.assertGreater(run.written(), CEILING - 2 * probe.PIECE)
        # The volume takes the bytes, and the sync says that there is no room.
        run = self.runs["sync"]
        self.assertEqual((run.code, run.out.count('"refused_at": "sync"')), (0, 2), run.out)
        self.nothing_left(run)
        self.assertGreater(run.written(), 2 * SIZE, "also what the volume took and lost again")
        self.assertLessEqual(run.written(), run.rows()[-1]["allowed"])
        self.ended("input-output", "FAILED: a write of 4194304 bytes got NO 0 5 write")

    def test_each_wait_has_an_end(self):
        self.assertLess(self.ended("hang", "FAILED: no answer within 3 seconds").seconds, 25)
        self.ended("late-room", "FAILED: no room within 1 seconds after the delete")

    def test_a_probe_that_hangs_itself_is_ended(self):
        run = self.runs["silent"]
        self.assertEqual(run.code, -9, run.out)
        self.assertIn("the watcher ends a probe that hangs", run.out)
        self.nothing_left(run)

    def test_it_can_be_killed_at_any_time(self):
        run = self.runs["die"]
        self.assertEqual(run.code, -9, run.out)
        self.nothing_left(run)
        self.ended("interrupt", "FAILED: interrupted")

    def test_it_does_not_go_on_without_its_guards(self):
        self.ended("keeper", "FAILED: (the keeper is gone|a process ended)")
        self.ended("watch", "FAILED: (the watcher is gone|a process ended)")

    def test_a_full_volume_that_keeps_its_files_is_said(self):
        self.ended("stuck", "FAILED: the full volume does not let go of a file")

    def test_only_the_volume_on_our_disk_is_written_to(self):
        run = self.ended("other-volume", "FAILED: the volume is not the one on our RAM disk")
        self.assertEqual(run.written(), 0)

    def test_a_disk_that_stays_is_said_and_can_go_later(self):
        run = self.runs["stays"]
        self.assertEqual(run.code, 1, run.out)
        self.assertRegex(run.out, "it passed, but STILL THERE: /dev/disk9, which keeps its memory until a restart")
        self.assertEqual(run.start("cleanup"), (1, "STILL THERE /dev/disk9\n"))
        run.environment["HURT"] = ""
        self.assertEqual(run.start("cleanup"), (0, "detached /dev/disk9\n"))
        self.assertEqual(run.start("cleanup"), (0, ""))
        run = self.runs["stays-once"]
        self.assertEqual(run.code, 0, run.out)
        self.nothing_left(run)

    def test_it_makes_no_file_outside_the_volume(self):
        source = (HERE / "ram_probe.py").read_text()
        self.assertEqual(re.findall(r"\bopen\(", source.replace("os.open(", "")), [])
        self.assertEqual(len(re.findall(r"os\.open\(", source)), 2, "the volume's folder, and files in it")


if __name__ == "__main__":
    unittest.main()
