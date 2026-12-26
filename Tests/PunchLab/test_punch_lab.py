"""Tests punch_lab.py on Linux, with stand-ins for the engine, Android, adb
and what macOS says. They show what the script does when something goes
wrong. They show nothing about hole punching.

Run with: python3 -B -m unittest discover -s Tests/PunchLab
"""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import punch_lab as lab

# plan, what goes wrong, more arguments
RUNS = {
    "soak": ("soak", None, ()), "kill": ("kill", None, ()), "clone": ("clone", None, ()), "full": ("full", None, ()),
    **{hurt: ("soak", hurt, ()) for hurt in
       ("file", "fsck", "punch", "stranger", "another-guest", "port", "counter", "slow", "mac-full", "die")},
    "write": ("soak", "write", ("--cap-gb", "1")),
    "write-last": ("soak", "write-last", ("--cap-gb", "1", "--cycles", "1")),
    "too-much": ("soak", None, ("--cap-gb", "1", "--cycles", "100", "--hours", "0.001")),
    "kept": ("clone", "kept", ()),
    "unmounted": ("full", "unmounted", ()), "unmounted-late": ("full", "unmounted-late", ()),
    "small-mac": ("full", None, ("--image-gb", "490")),
    "die-full": ("full", "die", ()), "detach": ("full", "detach", ("--cycles", "1")),
}
# What changes the guest or needs root. `getprop` and `id` are questions.
QUESTIONS = "getprop ro.boot.punchlab; getprop sys.boot_completed; id -u"


class Run:
    """One start of the script, and what it left."""

    def __init__(self, root, name):
        self.folder = root / name
        self.folder.mkdir()
        self.home = self.folder / "home"
        plan, self.hurt, more = RUNS[name]
        self.begin = time.monotonic()
        self.code, self.out = self.start(
            plan, "--engine", HERE / "standins/engine", "--adb", HERE / "standins/adb", "--images", self.folder,
            "--churn-mib", 64, "--keep-mib", 64, "--cycles", 2, *more, hurt=self.hurt)
        self.seconds = time.monotonic() - self.begin

    def start(self, plan, *more, hurt=None):
        environment = {**os.environ, "MAC": str(self.folder), "COMMANDS": str(self.folder / "commands"), "HURT": hurt or ""}
        done = subprocess.run([sys.executable, "-B", HERE / "standins/run.py", plan, "--home", self.home, *map(str, more)],
                              capture_output=True, text=True, timeout=100, env=environment)
        return done.returncode, done.stdout + done.stderr

    def commands(self):
        path = self.folder / "commands"
        return path.read_text().splitlines() if path.exists() else []

    def results(self):
        return [json.loads(line) for line in (self.home / "results.jsonl").read_text().splitlines()]

    def token(self):
        return self.results()[0]["run"]

    def processes(self):
        found = subprocess.run(["ps", "-ww", "-axo", "command="], capture_output=True, text=True).stdout
        return [line for line in found.splitlines() if str(self.home) in line and "defunct" not in line]

    def mounts(self):
        path = self.folder / "mounts"
        return path.read_text() if path.exists() else ""

    def left(self):
        """Everything outside the private folder, and what still runs."""
        return [*self.processes(), *([self.mounts()] if self.mounts() else []),
                *map(str, Path("/tmp").glob(f"punchlab-{self.token()}"))]


class PlanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="punch-lab-tests."))
        cls.addClassCleanup(shutil.rmtree, cls.root)
        with ThreadPoolExecutor(4) as pool:
            cls.runs = dict(zip(RUNS, pool.map(lambda name: Run(cls.root, name), RUNS)))
        # Also when a test fails, no stand-in keeps running.
        for run in cls.runs.values():
            cls.addClassCleanup(run.start, "cleanup")

    def failed(self, name, why, code=1):
        run = self.runs[name]
        self.assertEqual(run.code, code, run.out)
        self.assertRegex(run.out, why)
        self.assertNotIn("PASSED", run.out)
        return run

    def test_every_plan_passes_and_leaves_only_its_results(self):
        for name in ("soak", "kill", "clone", "full"):
            with self.subTest(plan=name):
                run = self.runs[name]
                self.assertEqual(run.code, 0, run.out)
                self.assertEqual(run.results()[-1]["what"], "PASSED")
                self.assertEqual(run.left(), [])
                self.assertEqual({path.name for path in run.home.iterdir()},
                                 {"lock", "record.jsonl", "results.jsonl", "engine.log", "adb.log", "fsck.log"})
                cycles = [row for row in run.results() if "n" in row]
                self.assertEqual(len(cycles), 4 if name == "full" else 2)

    def test_damage_fails(self):
        self.failed("file", r"FILES CHANGED: \['keep0'\]")
        self.failed("fsck", r"fsck\.f2fs: .*\[Fail\]")
        self.failed("punch", "punches failed")
        self.failed("kept", "THE KEPT COPY CHANGED")

    def test_every_command_checks_the_token_first(self):
        for name, run in self.runs.items():
            for command in run.commands():
                if command != QUESTIONS:
                    self.assertTrue(command.startswith(f'[ "$(getprop ro.boot.punchlab)" = '), (name, command))
                    self.assertIn(f" ] || exit {lab.STRANGER}; ", command)

    def test_another_guest_gets_only_questions(self):
        run = self.failed("stranger", "does not show this run's token")
        self.assertTrue(run.commands())
        self.assertEqual(set(run.commands()), {QUESTIONS})

    def test_a_guest_that_changes_under_way_refuses(self):
        run = self.failed("another-guest", "THIS IS NOT THE GUEST OF THIS RUN")
        folder = next(run.home.glob("disks-*")) / "instance/disks-1/guest"
        self.assertFalse(list(folder.glob("*/small")), "the command after the check ran")

    def test_nothing_is_sent_without_a_port(self):
        run = self.failed("port", "Address already in use")
        self.assertEqual(run.commands(), [])
        self.assertFalse((run.home / "engine.log").exists(), "the engine was started")

    def test_caps_end_a_cycle_and_fail(self):
        for name, why in (("write", "4.0 GB written, the cap is 1 GB"), ("slow", "it took longer than"),
                          ("mac-full", "less than 20 GB free")):
            run = self.failed(name, "FAILED: " + why)
            self.assertLess(run.seconds, 45, "it waited for the command")
            self.assertEqual(run.left(), [])
        self.failed("counter", "ioreg does not say", code=2)

    def test_an_overrun_at_the_very_end_fails(self):
        run = self.failed("write-last", "FAILED: 4.0 GB written, the cap is 1 GB")
        self.assertEqual(len([row for row in run.results() if row["what"] == "cycle"]), 1, "it was the last cycle")

    def test_a_plan_over_its_cap_does_not_start(self):
        run = self.failed("too-much", "this plan writes 6.8 GB in the guest alone", code=2)
        self.assertFalse(list(run.home.glob("disks-*")))

    def test_the_filler_only_ever_lands_on_the_test_volume(self):
        for line in (self.runs["full"].folder / "fillers").read_text().splitlines():
            self.assertRegex(line, r"/volume/filler-[0-9a-f]{16} \d+$")
        for name in ("unmounted", "unmounted-late"):
            run = self.failed(name, "THE TEST VOLUME IS GONE|No such file")
            self.assertFalse((run.folder / "fillers").exists(), "room was taken")
            self.assertEqual(list(run.home.glob("disks-*/volume/*")), [], "something is on this Mac's disk")

    def test_the_image_has_a_fixed_size_that_fits(self):
        self.assertEqual((self.runs["full"].folder / "size").read_text(), f"{24 * lab.GB // 512}b")
        run = self.failed("small-mac", "full needs 510 GB free, and 500 GB are", code=2)
        self.assertFalse((run.folder / "size").exists())

    def test_cleanup_after_a_crash(self):
        for name in ("die", "die-full"):
            with self.subTest(name):
                run = self.runs[name]
                self.assertEqual(run.code, -signal.SIGKILL)
                self.assertTrue(run.processes(), "the crash left the engine")
                self.assertEqual(bool(run.mounts()), name == "die-full")
                code, out = run.start("soak", "--engine", HERE, "--adb", HERE, "--images", HERE)
                self.assertEqual(code, 2, out)
                self.assertRegex(out, "an earlier run left .*process.* behind. Run cleanup first")
                self.assertTrue(run.processes(), "a refusal changes nothing")

                code, out = run.start("cleanup")
                self.assertEqual(code, 0, out)
                self.assertEqual(run.left(), [])
                self.assertTrue(list(run.home.glob("disks-*")), "the disks are evidence")
                self.assertIn("kept: disks", out)
                code, out = run.start("cleanup", "--disks")
                self.assertEqual((code, list(run.home.glob("disks-*"))), (0, []), out)
                self.assertEqual(run.start("cleanup"), (0, ""), "nothing is left to do")

    def test_a_volume_that_stays_is_said_and_blocks_the_next_start(self):
        run = self.failed("detach", "STILL THERE: mount")
        self.assertTrue(run.mounts())
        code, out = run.start("cleanup", "--disks", hurt="detach")
        self.assertEqual(code, 1, out)
        self.assertRegex(out, "STILL THERE: disks .*a volume is still mounted")
        self.assertTrue(list(run.home.glob("disks-*/volume.sparseimage")), "never deletes below a mount")
        code, out = run.start("cleanup", "--disks")
        self.assertEqual((code, run.left()), (0, []), out)

    def test_no_shared_memory_is_left(self):
        for name in ("die", "die-full"):
            self.runs[name].start("cleanup")
        engines = [pid for run in self.runs.values() if (run.folder / "commands.engines").exists()
                   for pid in (run.folder / "commands.engines").read_text().split()]
        self.assertGreater(len(engines), 20)
        self.assertEqual([path for pid in engines for path in Path("/dev/shm").glob(f"avo.{pid}.*")], [])


class RecordTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "home"
        self.home = lab.Home(self.path)
        self.addCleanup(lambda: (self.home.lock.close(), self.home.file.close()))

    def again(self):
        self.home.lock.close()
        self.home.file.close()
        self.home = lab.Home(self.path)
        return self.home

    def clean(self, **more):
        said = []
        return self.home.clean(say=said.append, **more), said

    def test_the_folder_is_private_and_used_once(self):
        with self.assertRaisesRegex(lab.Refused, "another punch_lab.py"):
            lab.Home(self.path)
        self.path.chmod(0o755)
        with self.assertRaisesRegex(lab.Refused, "mode 0700"):
            lab.Home(self.path)
        link = self.path.with_name("link")
        link.symlink_to(self.path)
        with self.assertRaisesRegex(lab.Refused, "real folder"):
            lab.Home(link)

    def test_a_record_that_was_cut_short_is_still_read(self):
        self.home.will_make("disks", path=str(self.path / ("disks-" + "0" * 16)))
        with open(self.path / "record.jsonl", "a") as file:
            file.write('{"id": 2, "ki')
        self.assertEqual(list(self.again().left), [1])
        self.home.gone(1)
        self.assertEqual(self.again().left, {})

    def test_everything_is_recorded_before_it_is_made(self):
        made = []
        source = (HERE / "punch_lab.py").read_text()
        for kind, action in (("disks", "self.disks.mkdir("), ("sockets", "self.sockets.mkdir("), ("mount", '"attach"'),
                             ("process", "subprocess.Popen([\"/bin/sh\""), ("filler", "file = os.open(name")):
            record = source.index(f'will_make("{kind}"')
            self.assertLess(record, source.index(action), kind)
            made.append(kind)
        self.assertEqual(set(re.findall(r'will_make\("(\w+)"', source)), set(made))

    def test_a_process_that_is_not_ours_lives(self):
        other = subprocess.Popen(["sleep", "60"])
        self.addCleanup(lambda: (other.kill(), other.wait()))
        pidfile = self.path / "pid"
        pidfile.write_text(f"{other.pid}\n")
        self.home.will_make("process", pidfile=str(pidfile), mark="/tmp/punchlab-0/run", memory=True)
        with open(f"/dev/shm/avo.{other.pid}.audio", "w") as memory:
            self.addCleanup(os.unlink, memory.name)
        self.assertTrue(self.clean()[0])
        self.assertIsNone(other.poll())
        self.assertTrue(os.path.exists(memory.name), "its shared memory stays too")

    def test_our_process_and_its_shared_memory_go(self):
        ours = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "mark-of-this-run"])
        self.addCleanup(lambda: (ours.kill(), ours.wait()))
        names = [f"/dev/shm/avo.{ours.pid}.{what}" for what in ("audio", "0.1", "15.255")]
        for name in names:
            Path(name).touch()
        (self.path / "pid").write_text(str(ours.pid))
        self.home.will_make("process", pidfile=str(self.path / "pid"), mark="mark-of-this-run", memory=True)
        self.assertTrue(self.clean()[0])
        self.assertEqual(ours.wait(5), -signal.SIGKILL)
        self.assertEqual([name for name in names if os.path.exists(name)], [])

    def test_only_folders_with_our_names_go(self):
        for kind, path in (("disks", self.path.parent / ("disks-" + "0" * 16)), ("disks", self.path / "photos"),
                           ("disks", self.path / "disks-0"), ("sockets", self.path / ("punchlab-" + "0" * 16))):
            path.mkdir(exist_ok=True)
            self.home.will_make(kind, path=str(path))
            fine, said = self.clean(disks=True)
            self.assertFalse(fine)
            self.assertIn("not a name this script gives", said[0])
            self.assertTrue(path.exists())
            self.home.gone(self.home.last)

    def test_a_link_in_place_of_a_folder_is_not_followed(self):
        photos = self.path.parent / "photos"
        photos.mkdir()
        (photos / "one").touch()
        link = self.path / ("disks-" + "1" * 16)
        link.symlink_to(photos)
        self.home.will_make("disks", path=str(link))
        self.assertFalse(self.clean(disks=True)[0])
        self.assertTrue((photos / "one").exists())


class BridgeTests(unittest.TestCase):
    def test_a_port_is_never_shared(self):
        bridge = lab.Bridge("/nothing", 5555)
        self.addCleanup(bridge.close)
        port = int(bridge.serial.split(":")[1])
        with socket.socket() as other, self.assertRaises(OSError):
            other.bind(("127.0.0.1", port))
        # Without an engine a connection just ends.
        with socket.create_connection(("127.0.0.1", port), 5) as client:
            self.assertEqual(client.recv(1), b"")


if __name__ == "__main__":
    unittest.main()
