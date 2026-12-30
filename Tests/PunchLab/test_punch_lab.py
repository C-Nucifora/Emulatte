"""Tests punch_lab.py on Linux, with stand-ins for the engine, Android, adb
and what macOS says. They show what the script does when something goes
wrong. They show nothing about hole punching.

Run with: python3 -B -m unittest discover -s Tests/PunchLab
"""

from concurrent.futures import ThreadPoolExecutor
import contextlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
import warnings

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import punch_lab as lab
from standins import clones

# plan, what goes wrong, more arguments
RUNS = {
    "soak": ("soak", None, ()), "kill": ("kill", None, ()), "clone": ("clone", None, ()), "full": ("full", None, ()),
    **{hurt: ("soak", hurt, ()) for hurt in
       ("file", "fsck", "magic", "scan", "punch", "stranger", "another-guest", "port", "counter", "slow", "mac-full", "die", "phone", "daemon",
        "no-list", "empty-list")},
    **{hurt: ("soak", hurt, ("--cap-gb", "1")) for hurt in
       ("unplugged", "backwards", "plugged", "write-cleanup", "write-later", "unplugged-last")},
    "no-clone": ("clone", "no-clone", ()), "copy": ("clone", "copy", ()),
    "no-effect": ("full", "no-effect", ()), "swap": ("full", "swap", ("--cycles", "1")),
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
        path = self.home / "results.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def token(self):
        return self.results()[0]["run"] if self.results() else "none"

    def processes(self):
        found = subprocess.run(["ps", "-ww", "-axo", "command="], capture_output=True, text=True).stdout
        return [line for line in found.splitlines() if "defunct" not in line
                and (str(self.home) in line or f"punchlab-{self.token()}" in line)]

    def mounts(self):
        path = self.folder / "mounts"
        return path.read_text() if path.exists() else ""

    def left(self):
        """Everything outside the private folder, and what still runs."""
        return [*self.processes(), *map(str, self.home.glob("process-*")), *([self.mounts()] if self.mounts() else []),
                *map(str, Path("/tmp").glob(f"punchlab-{self.token()}"))]


class CommandTests(unittest.TestCase):
    def test_full_requires_the_simulated_volume(self):
        error = io.StringIO()
        with mock.patch.object(sys, "argv", ["punch_lab.py", "full"]), contextlib.redirect_stderr(error):
            with self.assertRaises(SystemExit) as result:
                lab.arguments()
        self.assertEqual(result.exception.code, 2)
        self.assertIn("invalid choice", error.getvalue())
        self.assertIn("full", error.getvalue())


class PlanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="punch-lab-tests."))
        cls.addClassCleanup(shutil.rmtree, cls.root)
        with ThreadPoolExecutor(min(len(RUNS), len(os.sched_getaffinity(0)))) as pool:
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
                for row in cycles:
                    self.assertGreater(row["punched_bytes"], row["punched_before"])
                    self.assertLess(row["allocated_bytes"], row["allocated_before"])
                boots = (run.folder / "commands.engines").read_text().splitlines()
                log = (run.home / "fsck.log").read_text()
                self.assertEqual(re.findall(r"^---- boot \w+ engine (\d+)$", log, re.M), boots)

    def test_bad_boot_before_a_scan_cannot_be_lost_on_restart(self):
        run = self.failed("magic", "Magic Mismatch")
        log = (run.home / "fsck.log").read_text()
        self.assertEqual(log.count("---- boot "), 3)
        self.assertIn("Magic Mismatch", log)
        self.assertTrue(log.endswith("Info: No error was reported\n"))

    def test_damage_fails(self):
        self.failed("file", r"FILES CHANGED: \['keep0'\]")
        self.failed("fsck", r"fsck\.f2fs: .*\[Fail\]")
        self.failed("scan", "SIT bitmap is 0x0")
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

    def test_one_last_look_is_the_verdict_and_the_log(self):
        # The next look would find 4 GB. There is none.
        run = self.runs["write-later"]
        self.assertEqual(run.code, 0, run.out)
        last = [row["gb"] for row in run.results() if row["what"] == "written to this Mac's disks"]
        self.assertEqual(last, [0.0])
        run = self.failed("unplugged-last", "FAILED: cannot check the limits: a disk went away")
        self.assertEqual([row["gb"] for row in run.results() if "minutes" in row], [None])

    def test_adb_has_to_say_that_it_has_no_device(self):
        for name in ("no-list", "empty-list"):
            run = self.failed(name, "adb does not say which devices it has")
            self.assertFalse((run.home / "engine.log").exists(), "the engine was started")

    def test_adb_looks_for_nothing_else(self):
        for name in ("soak", "full"):
            run = self.runs[name]
            calls = [json.loads(line) for line in (run.folder / "commands.adb").read_text().splitlines()]
            for arguments, environment in calls:
                self.assertEqual(arguments[:2], ["-L", f"localfilesystem:/tmp/punchlab-{run.token()}/adb.sock"])
                self.assertEqual({key: environment[key] for key in ("ADB_MDNS", "ADB_MDNS_AUTO_CONNECT", "ADB_USB", "ADB_EMU")},
                                 dict.fromkeys(("ADB_MDNS", "ADB_MDNS_AUTO_CONNECT", "ADB_USB", "ADB_EMU"), "0"))
                self.assertEqual(environment["ANDROID_ADB_LOG_PATH"], str(run.home / "adb.log"))
                self.assertTrue(environment["HOME"].startswith(str(run.home)))
        run = self.failed("phone", "adb found other devices")
        self.assertEqual(run.commands(), [])

    def test_an_adb_server_that_a_client_started_goes_too(self):
        run = self.runs["daemon"]
        self.assertEqual((run.code, run.left()), (0, []), run.out)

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

    def test_each_disk_counts_on_its_own(self):
        for name, why in (("unplugged", "a disk went away"), ("backwards", "the counter of a disk went backwards"),
                          ("plugged", "4.0 GB written, the cap is 1 GB")):
            run = self.failed(name, "FAILED: .*" + why)
            self.assertLess(run.seconds, 45, "it waited for the command")

    def test_what_is_written_during_the_cleanup_counts(self):
        run = self.failed("write-cleanup", "FAILED: 4.0 GB written, the cap is 1 GB")
        self.assertEqual(run.results()[-1]["what"], "FAILED: 4.0 GB written, the cap is 1 GB", "nothing comes after the verdict")
        self.assertEqual(len([row for row in run.results() if row["what"] == "cycle"]), 2, "every cycle had passed")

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

    def test_room_that_was_not_taken_fails(self):
        run = self.failed("no-effect", "taking 4790284800 bytes had no effect")
        self.assertEqual(run.left(), [])

    def test_a_copy_is_not_a_clone(self):
        self.failed("no-clone", "userdata.img cannot be cloned, and a copy proves nothing")
        self.failed("copy", "took the room of a copy, so it is no clone")
        self.assertNotIn('"cp"', (HERE / "punch_lab.py").read_text())

    def test_another_volume_in_the_same_place_is_left_alone(self):
        run = self.failed("swap", "STILL THERE: disks|FAILED: something is still there")
        detached = [line for line in (run.folder / "hdiutil").read_text().splitlines() if line.startswith("detach")]
        self.assertEqual(detached, ["detach -quiet /dev/disk7"])
        self.assertIn("/dev/disk9", run.mounts())
        code, out = run.start("cleanup", "--disks", hurt="swap")
        self.assertEqual(code, 1, out)
        self.assertRegex(out, "STILL THERE: disks .*a volume is mounted at .*/volume")
        self.assertTrue(list(run.home.glob("disks-*/volume.sparseimage")), "something was deleted")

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
        self.assertRegex(out, "STILL THERE: disks .*it waits for a process or a mount that is still there")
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


class CloneCallTests(unittest.TestCase):
    @mock.patch.object(lab.ctypes, "CDLL")
    def test_mac_calls_use_descriptors_and_one_name(self, library):
        libc = library.return_value
        libc.fclonefileat.return_value = libc.renameatx_np.return_value = 0
        lab.clone_file(11, 12, "misc.img")
        libc.fclonefileat.assert_called_once_with(11, 12, b"misc.img", 0)
        lab.swap_files(12, 13, "misc.img")
        libc.renameatx_np.assert_called_once_with(12, b"misc.img", 13, b"misc.img", 2)


class CloneTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "run"
        self.live = self.root / "instance/disks-1"
        self.staged = self.root / "restore"
        (self.live / "guest").mkdir(parents=True)
        self.write(self.live, b"before")
        self.plan = mock.Mock(disks=self.root, args=mock.Mock(cycles=1), sums={}, clones=lab.CloneFiles())
        self.addCleanup(self.plan.clones.close)
        self.plan.digest.side_effect = lambda *args: lab.Lab.digest(self.plan, *args)
        self.plan.stats.return_value = {}
        self.plan.churn.side_effect = lambda: self.write(self.live, b"used")
        for name, function in (("clone_file", clones.clone), ("swap_files", clones.swap)):
            patch = mock.patch.object(lab, name, side_effect=function)
            self.addCleanup(patch.stop)
            patch.start()

    def write(self, folder, contents):
        for name in lab.DATA:
            (folder / name).write_bytes(contents)

    def check(self, folder, contents):
        for name in lab.DATA:
            self.assertEqual((folder / name).read_bytes(), contents, name)

    def test_restore_exchanges_all_disks(self):
        lab.Lab.clone(self.plan)
        self.check(self.live, b"before")
        self.check(self.staged, b"used")
        self.check(self.root / "kept", b"before")
        self.plan.verify.assert_called_once()

    def test_a_link_cannot_supply_a_disk(self):
        disk = self.live / "misc.img"
        disk.rename(self.root / "other")
        disk.symlink_to(self.root / "other")
        with self.assertRaises(OSError):
            lab.Lab.clone(self.plan)
        lab.clone_file.assert_not_called()

    def test_a_late_replacement_stops_cleanup(self):
        lab.Lab.clone(self.plan)
        disk = self.staged / "metadata.img"
        disk.rename(self.root / "original")
        disk.write_bytes(b"theirs")
        self.plan.engine = self.plan.adb_server = self.plan.bridge = self.plan.volume = None
        self.plan.home.left = {1: {"path": str(self.root)}}
        self.assertFalse(lab.Lab.finish(self.plan, passed=True))
        self.plan.home.remove.assert_not_called()

    def test_a_new_parent_cannot_redirect_an_exchange(self):
        other, moved = self.root.parent / "other", self.root / "moved"
        other.mkdir()
        self.write(other, b"theirs")

        def move(left, right, name):
            if not moved.exists():
                self.live.rename(moved)
                self.live.symlink_to(other)
            clones.swap(left, right, name)

        lab.swap_files.side_effect = move
        with self.assertRaisesRegex(lab.Failed, "disks-1 changed"):
            lab.Lab.clone(self.plan)
        self.check(other, b"theirs")
        self.check(moved, b"used")
        self.plan.verify.assert_not_called()

    def test_a_partial_clone_leaves_all_live_disks(self):
        def fail(source, folder, name):
            if lab.clone_file.call_count == len(lab.DATA) + 2:
                raise OSError("no room")
            clones.clone(source, folder, name)

        lab.clone_file.side_effect = fail
        with self.assertRaisesRegex(lab.Failed, "no room"):
            lab.Lab.clone(self.plan)
        self.check(self.live, b"used")
        lab.swap_files.assert_not_called()

    def test_a_partial_exchange_rolls_back(self):
        def fail(left, right, name):
            if name == "misc.img":
                raise OSError("cannot exchange")
            clones.swap(left, right, name)

        lab.swap_files.side_effect = fail
        with self.assertRaisesRegex(OSError, "cannot exchange"):
            lab.Lab.clone(self.plan)
        self.check(self.live, b"used")
        self.check(self.staged, b"before")
        self.plan.verify.assert_not_called()

    def test_rollback_leaves_a_replacement_alone(self):
        disk = self.staged / "userdata.img"

        def replace(left, right, name):
            clones.swap(left, right, name)
            disk.rename(self.root / "original")
            disk.write_bytes(b"theirs")

        lab.swap_files.side_effect = replace
        with self.assertRaisesRegex(lab.Failed, "userdata.img changed"):
            lab.Lab.clone(self.plan)
        self.assertEqual(disk.read_bytes(), b"theirs")
        self.assertEqual((self.root / "original").read_bytes(), b"used")
        self.assertEqual(lab.swap_files.call_count, 1)


class RecordTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "home"
        self.home = lab.Home(self.path)
        # Programs that are ours and somebody else's for the kernel too.
        self.engine, self.less = (str(self.path.parent / name) for name in ("engine", "less"))
        for program in (self.engine, self.less):
            shutil.copy(shutil.which("bash"), program)
        self.run_folder = f"/tmp/punchlab-{os.urandom(8).hex()}/run"  # other runs of these tests have their own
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
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", ResourceWarning)
            self.assertRaisesRegex(lab.Refused, "another punch_lab.py", lab.Home, self.path)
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

    def process(self, program, *arguments):
        """A process that waits, and a record that says its number was ours."""
        started = subprocess.Popen([program, "-c", "read line", *arguments], stdin=subprocess.PIPE)
        self.addCleanup(lambda: (started.kill(), started.wait(), started.stdin.close()))
        while lab.executable(started.pid) != program:
            time.sleep(0.01)
        pidfile = self.path / f"process-{self.home.last}.pid"
        pidfile.write_text(f"{started.pid}\n")
        self.home.will_make("process", pidfile=str(pidfile), program=self.engine, arguments=f"--runtime {self.run_folder}",
                            memory=True)
        return started, pidfile

    def ours(self):
        return self.process(self.engine, "cuttlefish", "--runtime", self.run_folder, "--cpus", "4")

    def memory(self, pid, *names):
        paths = [Path(f"/dev/shm/avo.{pid}.{name}") for name in names]
        for path in paths:
            path.touch()
            self.addCleanup(path.unlink, missing_ok=True)
        return paths

    def test_a_command_line_does_not_make_a_process_ours(self):
        # Somebody looks at the very files of this run.
        other, _ = self.process(self.less, "less", self.engine, "--runtime", self.run_folder)
        left, = self.memory(other.pid, "audio")
        self.assertTrue(self.clean()[0])
        self.assertIsNone(other.poll())
        self.assertFalse(left.exists(), "our engine had that number before, and left this")

    def test_our_program_with_other_arguments_lives(self):
        for arguments in (("--runtime", self.run_folder + "2"), ("--runtime", "/tmp/another"), (self.run_folder,)):
            other, _ = self.process(self.engine, *arguments)
            theirs, = self.memory(other.pid, "audio")
            fine, said = self.clean()
            self.assertFalse(fine)
            self.assertIn("another engine has the number", said[0])
            self.assertIsNone(other.poll())
            self.assertTrue(theirs.exists())
            other.kill()
            other.wait()
            self.assertTrue(self.clean()[0])

    def test_our_process_and_its_shared_memory_go(self):
        ours, pidfile = self.ours()
        paths = self.memory(ours.pid, "audio", "3.70000")
        # The engine said this name. No guess would come to it.
        Path(f"{pidfile}.names").write_text(f"/avo.{ours.pid}.3.70000\n")
        self.assertTrue(self.clean()[0])
        self.assertEqual(ours.wait(5), -signal.SIGKILL)
        self.assertEqual([path for path in paths if path.exists()], [])
        self.assertEqual(list(self.path.glob("process-*")), [])

    def test_our_process_goes_without_its_number(self):
        ours, pidfile = self.ours()
        pidfile.unlink()
        self.assertTrue(self.clean()[0])
        self.assertEqual(ours.wait(5), -signal.SIGKILL)

    def test_a_process_that_nobody_can_name_is_neither_ended_nor_forgotten(self):
        ours, _ = self.ours()
        with mock.patch.object(lab, "executable", return_value=None), mock.patch.object(lab.time, "sleep"):
            fine, said = self.clean()
        self.assertFalse(fine)
        self.assertIn("nobody can say what process", said[0])
        self.assertIsNone(ours.poll())
        self.assertEqual(len(self.home.left), 1)

    def test_a_process_that_does_not_end_keeps_all_that_it_needs(self):
        disks = self.path / ("disks-" + "0" * 16)
        disks.mkdir()
        (disks / "userdata.img").touch()
        self.home.will_make("disks", path=str(disks))
        ours, pidfile = self.ours()
        # Newer than the process, so the order of the record alone would not help.
        self.home.will_make("mount", image="/lab/image", point=str(disks / "volume"))
        self.home.will_make("filler", image="/lab/image", point=str(disks / "volume"), name="filler-1")
        hdiutil = mock.patch.object(lab, "images", side_effect=AssertionError("asked about volumes"))
        with mock.patch.object(lab, "end"), mock.patch.object(lab.time, "sleep"), hdiutil:
            for _ in range(2):  # and not the next time either
                fine, said = self.clean(disks=True)
                self.assertFalse(fine)
                self.assertRegex(said[0], "STILL THERE: process .* does not end")
                for line, kind in zip(said[1:], ("filler", "mount", "disks"), strict=True):
                    self.assertRegex(line, f"STILL THERE: {kind} .*it waits for a process.* still there")
                self.assertTrue(pidfile.exists() and (disks / "userdata.img").exists())
                self.again()
        with mock.patch.object(lab, "images", return_value=[]):
            self.assertTrue(self.clean(disks=True)[0])
        self.assertEqual(ours.wait(5), -signal.SIGKILL)
        self.assertFalse(pidfile.exists() or disks.exists())

    def test_a_parent_that_is_a_link_is_not_a_mount(self):
        # /tmp is one on a Mac. This link and what it leads to are on two file systems.
        link = Path("/dev/shm", "punch-lab-" + os.urandom(8).hex())
        link.symlink_to(self.path)
        self.addCleanup(link.unlink)
        self.assertNotEqual(os.lstat(link).st_dev, os.stat(self.path).st_dev, "this test needs two file systems")
        folder = self.path / "folder"
        (folder / "inner").mkdir(parents=True)
        lab.remove_tree(str(link / "folder"))
        self.assertFalse(folder.exists())

    def test_memory_that_nobody_announced_can_be_found(self):
        gone = subprocess.Popen(["true"])
        gone.wait()
        paths = self.memory(gone.pid, "audio", "0.1", "15.16383")
        names = [f"/{path.name}" for path in paths]
        for remove, word in ((False, "found:"), (True, "removed:"), (False, None)):
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(lab.memory(gone.pid, remove), 0)
            self.assertEqual(out.getvalue().splitlines(), [f"{word} {name}" for name in names] if word else [])
        self.assertFalse(any(path.exists() for path in paths))
        theirs, = self.memory(os.getpid(), "audio")
        with contextlib.redirect_stderr(io.StringIO()) as error:
            self.assertEqual(lab.memory(os.getpid(), True), 2)
        self.assertIn("a process has the number", error.getvalue())
        self.assertTrue(theirs.exists())

    def test_nothing_goes_if_ps_does_not_work(self):
        self.ours()
        with mock.patch.object(lab.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "")):
            self.assertFalse(self.clean()[0])
        self.assertEqual(len(self.home.left), 1)

    def test_a_removal_stops_at_any_mount(self):
        disks = self.path / ("disks-" + "0" * 16)
        for mount in ("", "volume", "instance/disks-1/deep"):
            (disks / "instance/disks-1/deep").mkdir(parents=True, exist_ok=True)
            (disks / "volume").mkdir(exist_ok=True)
            for folder in ("", "volume", "instance/disks-1/deep"):
                (disks / folder / "file").touch()
            self.home.will_make("disks", path=str(disks))
            there, real = str(disks / mount).rstrip("/"), lab.device

            def device(place):
                path = os.readlink(f"/proc/self/fd/{place}") if isinstance(place, int) else str(place)
                return 88 if path == there or path.startswith(there + "/") else real(place)
            # hdiutil knows nothing of this one.
            with self.subTest(mount=mount), mock.patch.object(lab, "device", device):
                fine, said = self.clean(disks=True)
                self.assertFalse(fine)
                self.assertIn(f"a volume is mounted at {there}", said[0])
                self.assertEqual(len(list(disks.rglob("file"))), 3, "nothing goes, also not beside it")
            self.assertTrue(self.clean(disks=True)[0])
            self.assertFalse(disks.exists())

    def test_every_detach_asks_again_what_it_detaches(self):
        ours, other = ("/lab/volume.sparseimage", "/dev/disk7", ["/lab/volume"]), ("/their.dmg", "/dev/disk9", ["/lab/volume"])
        row = {"image": ours[0], "point": "/lab/volume"}
        for reports, tried, fine in (([[ours], []], ["/dev/disk7"], True), ([[ours], [other]], ["/dev/disk7"], True),
                                     ([[other]], [], True), ([[ours], [ours], [ours]], ["/dev/disk7"] * 2, False)):
            with self.subTest(reports=reports), mock.patch.object(lab, "images", side_effect=reports), \
                    mock.patch.object(lab.subprocess, "run") as run:
                if fine:
                    lab.detach(row)
                else:
                    self.assertRaisesRegex(lab.Failed, "still attached", lab.detach, row)
                self.assertEqual([call.args[0][-1] for call in run.call_args_list], tried)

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


def forced_scan(plain):
    return (plain.replace("--dry-run ", "--dry-run -f ")
            .replace("Info: Dry run\n", "Info: Dry run\nInfo: Force to fix corruption\n")
            .replace("Check FS only", "Force to check/repair FS"))


class ScanTests(unittest.TestCase):
    """Synthetic output in the two formats seen on Android 17."""

    LOOP = "$ fsck.f2fs --dry-run /dev/block/loop9\n" + (HERE / "standins/scan.txt").read_text() + "EXIT=0\n"
    PLAIN = LOOP.replace("loop9\n", "dm-1\nSECTOR_SIZE=512\n").replace(
        "Info: Dry run\n", "Info: Dry run\nInfo: Mounted device!\nInfo: Check FS only on RO mounted device\n")
    FORCED = forced_scan(PLAIN)
    BOTH = PLAIN + "---- forced\n" + FORCED

    def test_live_scan_rejects_earlier_loop_captures(self):
        capture = self.LOOP + "---- forced\n" + forced_scan(self.LOOP)
        with tempfile.TemporaryDirectory() as folder:
            here = mock.Mock(token="1234", home=mock.Mock(path=Path(folder)))
            here.sh.side_effect = ["", capture]
            with self.assertRaises(lab.Failed):
                lab.Lab.scan(here)
            here.note.assert_not_called()
        self.assertEqual(lab.judge_scans(capture, historical=True), "clean")

    def test_fresh_and_used_in_both_modes(self):
        used = self.BOTH.replace("[update_superblock:", "Info: checkpoint stop reason: shutdown(1) \n[update_superblock:")
        used = used.replace("43 :  crc", "47 :  crc compacted_summary")
        for text in (self.BOTH, used, used.replace("\n", "\r\n")):
            self.assertEqual(lab.judge_scans(text), "clean")
        with self.assertRaisesRegex(lab.Failed, "checkpoint state"):
            lab.judge_scans(used.replace("Info: checkpoint stop reason: shutdown(1) \n", ""))

    def test_every_line_must_be_there_once_in_order(self):
        for forced, text in ((False, self.PLAIN), (True, self.FORCED)):
            lines = [line for line in text.splitlines() if line]
            for i, line in enumerate(lines):
                for change in ([], [line, line], [line + " extra"], [line.replace("[Ok..]", "[Fail]")]):
                    if change == [line] or (not change and line.startswith("[update_superblock:")):
                        continue
                    with self.subTest(forced=forced, line=line, change=change), self.assertRaisesRegex(lab.Failed, "line "):
                        lab.judge_scan("\n".join(lines[:i] + change + lines[i+1:]), forced=forced)
                if i:
                    swapped = lines[:i-1] + [line, lines[i-1]] + lines[i+1:]
                    with self.subTest(swapped=line), self.assertRaises(lab.Failed):
                        lab.judge_scan("\n".join(swapped), forced=forced)

    def test_unrelated_text_and_complaints_fail_even_with_all_checks_ok(self):
        for extra in ("unrelated", "Info: superblock mismatch", "Info: Force to fix corruption",
                      "Info: checkpoint stop reason: shutdown(2)", "[FIX] corrected a block",
                      "[ASSERT] Quota file is missing or invalid", "[FSCK] New check [Ok..]"):
            for forced, scan in ((False, self.PLAIN), (True, self.FORCED)):
                for position in ("$ fsck", "[update_superblock:", "[FSCK] fixing", "EXIT="):
                    bad = scan.replace(position, extra + "\n" + position)
                    with self.subTest(extra=extra, position=position, forced=forced), self.assertRaises(lab.Failed):
                        lab.judge_scan(bad, forced=forced)

    def test_no_quota_exception(self):
        old = ("[fsck_chk_quota_files:2414] Fixing Quota file ([  0] ino [0x4])\n"
               + "[ASSERT] (fsck_chk_quota_files:2427)  --> Quota file is missing or invalid quota file content found.\n" * 3)
        bad = self.FORCED.replace("[FSCK] Max", old + "[FSCK] Max").replace("EXIT=0", "EXIT=4")
        bad = bad.replace("other corrupted bugs                           [Ok..]", "other corrupted bugs [Fail]")
        with self.assertRaisesRegex(lab.Failed, "forced line .*Quota"):
            lab.judge_scan(bad, forced=True)

    def test_false_success_in_either_run(self):
        for old, new in (("EXIT=0", "EXIT=4"), ("EXIT=0", "EXIT=0\nEXIT=0"), ("--dry-run", "-a"), ("dm-1", "loop9"),
                         ("[0x0]", "[0x1]"), ("[0x600]", "[junk]"), ("[0x3e9]", "[0x3ea]"),
                         ("unmount", "mounted"), ("43 :", "47 :"), ("100 / 1001", "101 / 1001"),
                         ("0x3e7", "0x3ea"), ("0x600", "0x3e8"), ("2097152", "2097151"),
                         ("992 MB", "991 MB"), ("[Ok..]", "[Ok..] [0x0]"), ("Done:", "Stopped:")):
            for forced, scan in ((False, self.PLAIN), (True, self.FORCED)):
                with self.subTest(old=old, new=new, forced=forced), self.assertRaises(lab.Failed):
                    lab.judge_scan(scan.replace(old, new, 1), forced=forced)

    def test_progress_only_above_1000_nodes(self):
        at_limit = self.BOTH.replace("/ 1001", "/ 1000").replace("0x3e9", "0x3e8")
        without = re.sub(r"\[FSCK\] Check node .*\n", "", at_limit)
        self.assertEqual(lab.judge_scans(without), "clean")
        for bad in (at_limit, without.replace("0x3e8", "0x3e9"), self.BOTH.replace("0x3e9", "0x3ea")):
            with self.assertRaises(lab.Failed):
                lab.judge_scans(bad)

    def test_counts_fit_the_volume(self):
        for old, limit in (("0x600", 1024 * 256), ("0x1d0", 1024 // 2)):
            with self.subTest(count=old):
                self.assertEqual(lab.judge_scans(self.BOTH.replace(old, hex(limit))), "clean")
                for forced, scan in ((False, self.PLAIN), (True, self.FORCED)):
                    with self.assertRaisesRegex(lab.Failed, "exceed 1024 MB"):
                        lab.judge_scan(scan.replace(old, hex(limit + 1)), forced=forced)

    def test_mounted_device_messages_and_sector_size(self):
        text = self.BOTH.replace("SECTOR_SIZE=512", "SECTOR_SIZE=4096").replace("2097152", "262144")
        text = text.replace("[update_superblock: 941] Info: Done to update superblock\n", "")
        self.assertEqual(lab.judge_scans(text), "clean")
        for old, new in (("Mounted device!", "Unknown"), ("Force to check/repair", "Check FS only"),
                         ("Check FS only", "Force to check/repair"), ("4096", "512"), ("262144", "262145")):
            with self.subTest(old=old), self.assertRaises(lab.Failed):
                lab.judge_scans(text.replace(old, new))

    def test_both_runs_must_agree(self):
        for bad in ("", self.PLAIN, self.FORCED, self.BOTH * 2, self.BOTH.replace("---- forced", ""),
                    self.BOTH.replace(self.PLAIN, self.FORCED), self.BOTH.replace(self.FORCED, self.PLAIN),
                    self.BOTH.replace("dm-1", "dm-2", 1), self.BOTH.replace("0x600", "0x601", 1),
                    self.BOTH.replace("EXIT=0", "EXIT=4", 1), self.BOTH.rstrip()[:-1]):
            with self.assertRaises(lab.Failed):
                lab.judge_scans(bad)
        self.assertEqual(lab.judge_scans(self.BOTH.replace("1.250000", "0.123456", 1)), "clean")


class ScanSetupTests(unittest.TestCase):
    """Run the guest shell with a synthetic mount table and device node."""

    def run_scan(self, hurt="", error=None):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            here = lab.Lab.__new__(lab.Lab)
            here.token, here.bridge, here.home = "1234", mock.Mock(serial="fake"), mock.Mock(path=path)
            here.note = mock.Mock()
            env = dict(os.environ, MAC=folder, TOKEN=here.token, HURT=hurt, TRACE_SCAN="1",
                       PATH=f"{HERE}/standins/guest:/usr/bin:/bin")

            def adb(*args, timeout):
                self.assertEqual(args[:3], ("-s", "fake", "shell"))
                done = subprocess.run(["bash", "-c", args[3]], env=env, text=True, timeout=timeout,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                return done.returncode, done.stdout

            here.adb = adb
            if error:
                with self.assertRaisesRegex(lab.Failed, error):
                    here.scan()
                here.note.assert_not_called()
            else:
                here.scan()
                here.note.assert_called_once_with("scanned /data", mount="read-only", result="clean")
                self.assertIn(ScanTests.BOTH, (path / "fsck.log").read_text())
            steps = [line.rstrip() for line in (path / "scan-steps").read_text().splitlines()]
            self.assertFalse(any("losetup" in s for s in steps))
            return steps

    def test_order_and_read_only_checks_around_both_runs(self):
        steps = self.run_scan()
        check = ["awk -v", "toybox stat", "toybox blockdev --getro"]
        scan = [*check, "toybox blockdev --getss", "fsck.f2fs --dry-run"]
        self.assertEqual([s for s in steps if not s.startswith("getprop ")], [
            "stop", "sync", "awk -v", "toybox mount", "toybox realpath", "awk -v", "toybox stat", "toybox blockdev --setro",
            *scan, *scan, *check])

    def test_no_scan_if_setup_fails(self):
        for hurt, why in (("stop", "guest answered"), ("sync", "guest answered"), ("running", "zygote is not stopped"),
                          ("secondary", "zygote_secondary is not stopped"), ("no-state", "zygote is not stopped"),
                          ("duplicate", "expected one f2fs"),
                          ("remount", "remount failed"), ("frozen", "not read-only"), ("bind", "not read-only"),
                          ("changed", "device changed"), ("replaced", "device changed"),
                          ("setro", "cannot make"), ("no-getss", "cannot read sector size"),
                          ("no-getro", "cannot check /dev/block/dm-1"), ("writable", "dm-1 is not read-only")):
            with self.subTest(hurt=hurt):
                steps = self.run_scan(hurt, why)
                self.assertNotIn("fsck.f2fs --dry-run", steps)

    def test_never_touch_a_loop_or_a_replaced_node(self):
        for hurt, scans in (("loop-alias", 0), ("wrong-node", 0), ("node-changed", 1), ("node-after", 2)):
            with self.subTest(hurt=hurt):
                steps = self.run_scan(hurt, "expected one f2fs" if hurt == "loop-alias" else "no longer backs /data")
                self.assertEqual(steps.count("fsck.f2fs --dry-run"), scans)
                if not scans:
                    self.assertNotIn("toybox blockdev --setro", steps)

    def test_setro_uses_the_checked_node_if_its_name_changes(self):
        steps = self.run_scan("renamed", "no longer backs /data")
        self.assertIn("toybox blockdev --setro", steps)
        self.assertNotIn("fsck.f2fs --dry-run", steps)

    def test_recheck_before_forcing_and_afterwards(self):
        for hurt, scans in (("lost-ro", 1), ("lost-device-ro", 1), ("after", 2)):
            with self.subTest(hurt=hurt):
                steps = self.run_scan(hurt, "not read-only")
                self.assertEqual(steps.count("fsck.f2fs --dry-run"), scans)

    def test_real_exit_status_of_each_command_reaches_the_parser(self):
        for mode in ("plain", "forced"):
            with self.subTest(mode=mode):
                self.run_scan(mode + "-exit", mode + " line .*EXIT=4")


class BootTests(unittest.TestCase):
    RUN = "[    4.320] init: [libfs_mgr] Running /system/bin/fsck.f2fs -a -c 10000 --debug-cache /dev/block/mapper/userdata"
    AUTO = "fsck.f2fs: Info: Automatic fix mode enabled."
    STATE = "[    4.321] fsck.f2fs: Info: checkpoint state = 141 :  trimmed crc unmount"
    CLEAN = "[    4.322] fsck.f2fs: Info: No error was reported"

    def test_normal_and_interrupted_boot(self):
        lab.judge_boot([self.RUN, self.AUTO, self.STATE, self.CLEAN])
        lab.judge_boot([self.STATE.replace("141 :  trimmed crc", "185 : trimmed nat_bits compacted_summary"), self.CLEAN])
        interrupted = self.STATE.replace("141", "140").replace("unmount", "sudden-power-off")
        lab.judge_boot([interrupted, self.CLEAN], after_kill=True)
        with self.assertRaises(lab.Failed):
            lab.judge_boot([interrupted, self.CLEAN])

    def test_fs_mgr_options(self):
        for lookup, action in (("", ""), (" --nolinear-lookup=0", "enable"), (" --nolinear-lookup=1", "disable")):
            for kernel in ("", " --no-kernel-check"):
                lines = [self.RUN.replace(" /dev/", lookup + kernel + " /dev/"), self.AUTO]
                if kernel:
                    lines.append("fsck.f2fs: Info: No Kernel Check")
                if lookup:
                    lines += [f"fsck.f2fs: Info: linear_lookup option: {action}",
                              f"fsck.f2fs: Info: Casefold: {action} linear lookup"]
                with self.subTest(lookup=lookup, kernel=kernel):
                    lab.judge_boot([*lines, self.STATE, self.CLEAN])

    def test_only_one_userdata_command_before_the_report(self):
        run, state, clean = self.RUN, self.STATE, self.CLEAN
        for lines in ([run, run, state, clean], [state, run, clean], [state, clean, run],
                      [run + " " + run, state, clean], [self.AUTO, self.AUTO, state, clean],
                      [run.replace("mapper/userdata", "mapper/metadata"), state, clean],
                      [run.replace("mapper/userdata", "dm-1"), state, clean],
                      [run.replace("-a ", "-f "), state, clean], [run.replace("10000", "1"), state, clean],
                      [run.replace(" /dev/", " --nolinear-lookup=2 /dev/"), state, clean],
                      [run.replace(" /dev/", " --no-kernel-check --nolinear-lookup=1 /dev/"), state, clean],
                      [run, "fsck.f2fs: Info: No Kernel Check", state, clean]):
            with self.subTest(lines=lines), self.assertRaises(lab.Failed):
                lab.judge_boot(lines)

    def test_boot_needs_one_consistent_report(self):
        state, clean = self.STATE, self.CLEAN
        for lines in ([], [state], [clean], [clean, state], [state, state, clean], [state, clean, clean],
                      [state.replace("141", "149"), clean], [state.replace("crc", "error"), clean],
                      [state, clean + " earlier"], ["fsck.f2fs: Magic Mismatch", state, clean],
                      [state, "fsck.f2fs: [FIX] corrected a block", clean], [state, clean, "fsck.f2fs: unexpected"],
                      [state, clean, "fs_mgr: /system/bin/fsck.f2fs returned status 0x4"]):
            with self.subTest(lines=lines), self.assertRaises(lab.Failed):
                lab.judge_boot(lines)


class PunchCheckTests(unittest.TestCase):
    """The wait for discards that come later, with a clock that only `pause` moves."""

    def wait(self, punched, before=0, allocated=lambda at: 4096, **counters):
        """`punched` gives the counter at a time. Returns what `stats` says and when it looked."""
        now, looks, lines = [1000.0], [], []
        here = lab.Lab.__new__(lab.Lab)
        here.punched, here.note = before, lambda what, **more: lines.append(more)
        here.allocated_before, here.allocated = 8192, lambda: allocated(looks[-1])

        def pause(seconds):
            now[0] += seconds

        @contextlib.contextmanager
        def control(command):
            self.assertEqual(command, "stats")
            looks.append(now[0] - 1000)
            words = {"discards": 3, "discard_bytes": 16384, "discard_rejected": 0, "discard_outside": 1,
                     "discard_errors": 0, "punched_bytes": punched(looks[-1]), "punch_errors": 0,
                     "punch_unsupported": 0, "punch_us": 1, "punch_max_us": 1, **counters}
            connection = mock.Mock()
            connection.makefile.return_value.__enter__ = lambda _: io.StringIO(
                "ok " + " ".join(f"disk.{name}={value}" for name, value in words.items()) + "\n")
            connection.makefile.return_value.__exit__ = lambda *_: None
            yield connection
        here.pause, here.control = pause, control
        with mock.patch.object(lab.time, "monotonic", lambda: now[0]):
            try:
                return here.stats(), looks, lines
            except lab.Failed as why:
                return str(why), looks, lines

    def test_a_punch_that_is_there_needs_no_wait(self):
        found, looks, _ = self.wait(lambda at: 4096)
        self.assertEqual((found["punched_bytes"], found["wait_seconds"], looks), (4096, 0, [0]))

    def test_a_late_punch_is_waited_for(self):
        found, looks, lines = self.wait(lambda at: 8192 if at >= 47 else 0)
        self.assertEqual((found["wait_seconds"], looks), (50, list(range(0, 51, 5))))
        self.assertEqual([line["wait_seconds"] for line in lines], looks, "each look is written down")

    def test_the_last_look_is_at_120_seconds(self):
        found, looks, _ = self.wait(lambda at: 1 if at >= 120 else 0)
        self.assertEqual((found["wait_seconds"], looks[-1]), (120, 120))
        for never in (lambda at: 0, lambda at: 1 if at > 120 else 0):
            why, looks, _ = self.wait(never)
            self.assertEqual((why, looks[-1]), ("nothing more was punched after 120.0 seconds", 120))

    def test_what_was_punched_before_the_step_proves_nothing(self):
        why, looks, _ = self.wait(lambda at: 4096, before=4096)
        self.assertRegex(why, "nothing more was punched")
        found, looks, _ = self.wait(lambda at: 4097 if at >= 5 else 4096, before=4096)
        self.assertEqual((found["punched_before"], looks), (4096, [0, 5]))

    def test_a_punch_alone_does_not_prove_allocation_fell(self):
        for size in (8192, 12288):
            why, looks, _ = self.wait(lambda at: 4096, allocated=lambda at: size)
            self.assertIn("allocation did not fall", why)
            self.assertEqual(looks[-1], 120)
        found, looks, _ = self.wait(lambda at: 4096, allocated=lambda at: 8192 if at < 8 else 4096)
        self.assertEqual((found["allocated_before"], found["allocated_bytes"], looks), (8192, 4096, [0, 5, 10]))

    def test_discard_and_punch_errors_fail_at_once(self):
        for name in ("discard_rejected", "discard_errors", "punch_errors", "punch_unsupported"):
            for punched in (0, 4096):
                with self.subTest(counter=name, punched=punched):
                    why, looks, _ = self.wait(lambda at: punched, **{name: 1})
                    self.assertIn("discards failed" if name.startswith("discard") else "punches failed", why)
                    self.assertEqual(looks, [0])


class MeterTests(unittest.TestCase):
    def meter(self, *reports):
        """What it reads for each report, in GB. Each is {disk: GB written}."""
        with mock.patch.object(lab, "block_devices", side_effect=[
                {disk: (written * lab.GB, [size * lab.GB]) for disk, (written, size) in report.items()} for report in reports]):
            meter = lab.Meter()
            yield meter
            for _ in reports[1:]:
                try:
                    yield meter.read() / lab.GB
                except lab.Over as why:
                    yield str(why)

    def test_a_disk_that_goes_hides_nothing(self):
        _, first, second = self.meter({1: (0, 500), 2: (500, 1000)}, {1: (4, 500)}, {1: (4, 500), 2: (500, 1000)})
        self.assertRegex(first, "a disk went away")
        self.assertEqual(second, first, "it cannot be sure again")

    def test_a_counter_that_falls_hides_nothing(self):
        _, first, second = self.meter({1: (0, 500), 2: (9, 1000)}, {1: (4, 500), 2: (1, 1000)}, {1: (4, 500), 2: (9, 1000)})
        self.assertRegex(first, "the counter of a disk went backwards")
        self.assertEqual(second, first)

    def test_a_disk_that_comes_counts_in_full(self):
        _, *read = self.meter({1: (7, 500)}, {1: (8, 500), 2: (4, 64)}, {1: (8, 500), 2: (5, 64)})
        self.assertEqual(read, [5, 6])

    def test_only_our_image_may_go_and_only_at_the_end(self):
        before, there, gone = {1: (0, 500)}, {1: (2, 500), 7: (2, 24)}, {1: (3, 500)}
        for leaving, last in ((True, 3), (False, "a disk went away, so nobody knows what was written to it")):
            steps = self.meter(before, there, there, gone)
            meter = next(steps)
            with mock.patch.object(lab, "block_devices", return_value={7: (0, [24 * lab.GB]), 1: (0, [500 * lab.GB])}):
                meter.adopt({1}, 24 * lab.GB)
                self.assertRaisesRegex(lab.Failed, "0 fit", meter.adopt, {1, 7}, 24 * lab.GB)
                self.assertRaisesRegex(lab.Failed, "0 fit", meter.adopt, {1}, 12 * lab.GB)
            self.assertEqual([next(steps), next(steps)], [2, 2], "counted once, on the disk below")
            meter.leaving = leaving
            self.assertEqual(next(steps), last)

    def test_the_mac_reports_each_disk(self):
        row = {"IORegistryEntryID": 9, "Statistics": {"Bytes (Write)": 5}, "IORegistryEntryChildren": [{"Size": 24}]}
        for reply, found in (([row, {**row, "IORegistryEntryID": 10}], {9: (5, [24]), 10: (5, [24])}), ([], None),
                             ([{"IORegistryEntryID": 9}], None), ([row, {"Statistics": {}}], None)):
            done = subprocess.CompletedProcess([], 0, plistlib.dumps(reply))
            with self.subTest(reply=reply), mock.patch.object(lab.subprocess, "run", return_value=done):
                if found:
                    self.assertEqual(lab.block_devices(), found)
                else:
                    self.assertRaises(lab.Over, lab.block_devices)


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
