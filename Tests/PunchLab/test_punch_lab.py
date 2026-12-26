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

# plan, what goes wrong, more arguments
RUNS = {
    "soak": ("soak", None, ()), "kill": ("kill", None, ()), "clone": ("clone", None, ()), "full": ("full", None, ()),
    **{hurt: ("soak", hurt, ()) for hurt in
       ("file", "fsck", "scan", "punch", "stranger", "another-guest", "port", "counter", "slow", "mac-full", "die", "phone", "daemon",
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


class ScanTests(unittest.TestCase):
    """What a full scan may say. The quota lines are what the lab saw in a
    healthy guest. The checks around them are from the source of Android 17 r2."""

    TEXT = (HERE / "standins/scan.txt").read_text() + "status=4\n"
    QUOTA = "[ASSERT] (fsck_chk_quota_files:2427)  --> Quota file is missing or invalid quota file content found.\n"
    FIXING = "[fsck_chk_quota_files:2414] Fixing Quota file ([  0] ino [0x4])\n"

    def fails(self, text, why):
        self.assertNotEqual(text, self.TEXT)
        with self.assertRaisesRegex(lab.Failed, why):
            lab.judge_scan(text)

    def test_only_the_known_quota_lines_pass(self):
        self.assertEqual(lab.judge_scan(self.TEXT), "clean but for quota files")
        clean = self.TEXT.replace(self.QUOTA, "").replace(self.FIXING, "").replace("[Fail]", "[Ok..]").replace("status=4", "status=0")
        self.assertEqual(lab.judge_scan(clean), "clean")
        # Not half of one and half of the other.
        self.fails(clean.replace("status=0", "status=4"), "status 4")
        self.fails(self.TEXT.replace("status=4", "status=0"), "status 0")
        self.fails(self.TEXT.replace(self.QUOTA, "").replace(self.FIXING, ""), "other bugs Fail")

    def test_another_quota_line_or_count_fails(self):
        for text in (self.TEXT.replace(self.QUOTA, "", 1), self.TEXT.replace(self.QUOTA, self.QUOTA * 2, 1),
                     self.TEXT.replace(self.FIXING, ""), self.TEXT.replace(self.FIXING, self.FIXING * 2),
                     self.TEXT.replace("ino [0x4]", "ino [0x5]"), self.TEXT.replace("[  0] ino", "[  1] ino"),
                     self.TEXT.replace(":2427", ":2424", 1), self.TEXT.replace(self.FIXING, "") + self.FIXING):
            self.fails(text, "status 4, other bugs Fail, and it says")

    def test_anything_else_wrong_fails(self):
        for line in ("[ASSERT] (sanity_check_nid: 455)  --> nid[0x1a] is not unique", "[FIX] (fix_nat_entries: 12)  --> x",
                     "\tERROR: something", "[fsck_chk_inode_blk:900] Fixing something"):
            self.fails(self.TEXT.replace("\n\n[FSCK]", f"\n{line}\n\n[FSCK]", 1), "other bugs Fail, and it says")

    def test_each_check_has_to_be_there_once_and_fine(self):
        for name in lab.CHECKS:
            (line,) = [line for line in self.TEXT.splitlines(True) if line.startswith(f"[FSCK] {name} ")]
            self.fails(self.TEXT.replace(line, ""), "never said")
            self.fails(self.TEXT.replace(line, line.replace("[Ok..]", "[Fail] [0x1]")), "failed")
            self.fails(self.TEXT.replace(line, line * 2), "says it twice")
        self.fails(self.TEXT.replace("[FSCK] other corrupted bugs                           [Fail]\n", ""), "never said")
        self.fails("", "never said")
        self.fails(self.TEXT.replace("status=4\n", ""), "status None")
        # A check that only newer versions have counts too.
        self.fails(self.TEXT.replace("[FSCK] fixing", "[FSCK] Write pointers consistency [Fail] [0x2]\n[FSCK] fixing"), "failed")


class PunchCheckTests(unittest.TestCase):
    """The wait for discards that come later, with a clock that only `pause` moves."""

    def wait(self, punched, before=0, errors=0):
        """`punched` gives the counter at a time. Returns what `stats` says and when it looked."""
        now, looks, lines = [1000.0], [], []
        here = lab.Lab.__new__(lab.Lab)
        here.punched, here.note = before, lambda what, **more: lines.append(more)

        def pause(seconds):
            now[0] += seconds

        @contextlib.contextmanager
        def control(command):
            self.assertEqual(command, "stats")
            looks.append(now[0] - 1000)
            words = {"discards": 3, "punched_bytes": punched(looks[-1]), "punch_errors": errors, "punch_unsupported": 0,
                     "punch_us": 1, "punch_max_us": 1}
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

    def test_a_punch_error_fails_at_once(self):
        why, looks, _ = self.wait(lambda at: 0, errors=1)
        self.assertRegex(why, "punches failed")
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
