"""The simulated engine's instances and updates, which the UI smoke test walks."""

from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
import runpy
import shutil
import socketserver
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

TESTS = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(TESTS / "UISmoke"), str(TESTS / "Fixtures"), str(TESTS / "Acceptance")]
import image_fixture
import instances
from instance_changes import InstanceChanges
from protocol import Guest, command, connect
import sim

ENGINE = TESTS / "UISmoke/avo-vmm"


def copy_fixture(source, destination):
    """Make an independent copy without filling the holes in the test disks."""
    shutil.copytree(source, destination, ignore=shutil.ignore_patterns(*instances.DATA))
    for disk in source.rglob("userdata.img"):
        instances.copy_data(disk.parent, destination / disk.parent.relative_to(source))


class InstanceLayoutTests(InstanceChanges, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Share compiled imports across fresh engine processes without writing into the checkout.
        cache = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cache.cleanup)
        cls.engine_command = (sys.executable, "-X", f"pycache_prefix={cache.name}", str(ENGINE))

    def setUp(self):
        self.new_instance()

    def new_instance(self):
        """Give each subtest a fresh root. Nesting them can exceed the Mac's socket path length."""
        directory = tempfile.TemporaryDirectory(prefix="instances-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.key = self.root / "key"
        self.key.write_bytes(image_fixture.android_key())
        self.instance = self.root / "instance"
        self.instance.mkdir(mode=0o700)

    def images(self, index, words=""):
        folder = self.root / ("images-%d-%s" % (index, words.replace("=", "-")))
        if folder.exists():
            return folder
        folder.mkdir()
        for name in ("boot", "init_boot", "vendor_boot", "super", "userdata"):
            (folder / (name + ".img")).write_bytes(("%s %d %s" % (name, index, words)).encode())
        image_fixture.prepare(folder, self.root / (folder.name + ".json"), index)
        return folder

    def engine(self, *arguments, **environment):
        result = subprocess.run(
            [*self.engine_command, *map(str, arguments)], capture_output=True, text=True,
            env=dict(os.environ, **environment), timeout=120)
        return result.returncode, result.stdout.strip().splitlines(), result.stderr.strip()

    def state(self, **environment):
        code, lines, _ = self.engine("state", "--instance", self.instance, **environment)
        self.assertEqual(code, 0)
        return dict(pair.split("=", 1) for pair in lines[-1].split(" "))

    def start(self, images, label="first", minimum=0):
        """Everything a start does before Android runs. The lock goes at once."""
        held, release, pending = instances.start(self.instance, images, self.key, label, 1, minimum)
        held.close()
        return release, pending

    def update(self, images, label="second", **environment):
        return self.engine("update", images, "--instance", self.instance, "--avb-key", self.key,
                           "--label", label, **environment)

    def revert(self, *options):
        return self.engine("update", "--revert", "--instance", self.instance, "--avb-key", self.key,
                           *options)

    @contextmanager
    def running(self, images, *, hold=False, reaches="data"):
        """The simulated engine as a process of its own, as the app starts it. Gives what
        sends a line to its control socket, and what lets Android run after `hold`.

        The engine listens before Android runs, and it takes a confirm only once Android
        has said that it reached its data. A test that sent one as soon as the socket was
        there got "Android has not started from these disks yet" whenever the engine was
        the slower of the two. So this hands over once the engine has sent the milestone
        `reaches`, the last one that these images get to before a confirm. With `hold`
        it waits for the engine to record the attempt, then the test releases Android.

        The wait follows the engine's own events and has no time limit. It ends with the
        engine if that goes first. It cannot tell an engine that hangs before the milestone
        from a slow one: such a run ends at the limit of whoever runs the suite."""
        runtime, trace, wait = self.root / "run", self.root / "trace", self.root / "wait"
        runtime.mkdir(mode=0o700, exist_ok=True)
        environment = dict(os.environ, SMOKE_TRACE=str(trace))
        if hold:
            wait.touch()
            environment["SMOKE_HOLD_START"] = str(wait)
        engine = subprocess.Popen(
            [*self.engine_command, "cuttlefish", str(images), "--runtime", str(runtime),
             "--instance", str(self.instance), "--avb-key", str(self.key)],
            env=environment, stdout=subprocess.PIPE if hold else subprocess.DEVNULL,
            stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 20
            with ExitStack() as stack:
                # bind creates the path before listen accepts connections.
                while True:
                    try:
                        sock = connect(stack, runtime / "control.sock", 20)
                        break
                    except (FileNotFoundError, ConnectionRefusedError):
                        stack.close()
                        if engine.poll() is not None:
                            self.fail(f"The engine ended before it listened: {engine.stderr.read().strip()}")
                        self.assertLess(time.monotonic(), deadline, "control socket never accepted a connection")
                        time.sleep(0.02)
                replies = stack.enter_context(sock.makefile("rb"))
                # A stream of its own for the engine's events. It hears every milestone,
                # also one from before it opened, and each under the lock that a
                # command takes.
                listener = connect(stack, runtime / "control.sock", None)
                events = stack.enter_context(listener.makefile("rb"))
                command(listener, events, "subscribe none")

                def runs():
                    if hold:
                        wait.unlink()
                    for event in events:
                        if event.decode().split() == ["milestone", reaches]:
                            return
                    self.fail("the engine ended before Android got to " + reaches)

                if hold:
                    # Both sockets can already answer while begin() is saving the manifest.
                    self.assertEqual(engine.stdout.readline(), "start recorded\n")
                else:
                    runs()
                yield (lambda line: command(sock, replies, line)), runs
        finally:
            engine.terminate()
            try:
                engine.wait(20)
            finally:
                engine.kill()
                if engine.stdout is not None:
                    engine.stdout.close()
                engine.stderr.close()

    def files(self, folder):
        """Every file under a folder with what it holds, and every link with where it leads."""
        found = {}
        for path in sorted(folder.rglob("*")):
            name = str(path.relative_to(folder))
            if path.is_symlink():
                found[name] = os.readlink(path)
            elif path.is_file():
                size = path.stat().st_size
                found[name] = path.read_bytes() if size < 1 << 20 else size
        return found

    def test_state_says_who_holds_the_instance(self):
        self.assertNotIn("held", self.state())
        self.assertFalse((self.instance / "vm.lock").exists(), "asking makes no lock file")
        lock = self.instance / "vm.lock"
        held, _, _ = instances.start(self.instance, self.images(1001), self.key, "first", 1)
        with held:
            state = self.state()
            self.assertEqual((state["state"], state["held"]), ("confirmed", "yes"))
            self.assertTrue(instances.state_line(self.instance).endswith(" clone=yes held=yes"))
            code, _, error = self.update(self.images(1002))
            self.assertEqual((code, error), (81, "error: instance: busy: an engine or an update holds vm.lock"))
            # A restore of the folder puts another vm.lock in its place, or none. The folder
            # is locked too, and `state` asks both.
            lock.unlink()
            self.assertEqual(self.update(self.images(1002))[0], 81)
            self.assertEqual(self.state()["held"], "yes", "no lock file")
            lock.touch()
            self.assertEqual(self.state()["held"], "yes", "another lock file")
            # Nobody waits for the other end of a FIFO.
            lock.unlink()
            os.mkfifo(lock)
            self.assertEqual(self.state()["held"], "yes", "a FIFO")
            self.assertEqual(self.update(self.images(1002))[0], 81)
        self.assertNotIn("held", self.state())
        start = ("cuttlefish", self.images(1001), "--instance", self.instance, "--runtime", self.root,
                 "--avb-key", self.key)
        change = ("update", self.images(1002), "--instance", self.instance, "--avb-key", self.key)
        self.assertEqual(self.engine(*start)[0], 1)
        code, _, error = self.engine(*change)
        self.assertEqual(code, 80, error)
        self.assertTrue(error.startswith("error: update: io: "), error)
        self.assertTrue(lock.is_fifo())
        # Nor does anybody follow a link, to lock what it leads to or to make it.
        theirs = self.root / "theirs"
        for there in (True, False):
            lock.unlink()
            if there:
                theirs.write_bytes(b"theirs")
            lock.symlink_to(theirs)
            self.assertEqual(self.engine(*start)[0], 1)
            code, _, error = self.engine(*change)
            self.assertEqual(code, 80, error)
            self.assertTrue(error.startswith("error: update: io: "), error)
            self.assertNotIn("held", self.state())
            self.assertEqual(theirs.read_bytes() if theirs.exists() else None, b"theirs" if there else None)
            theirs.unlink(missing_ok=True)
        # A file with a second name could be somebody else's as well.
        lock.unlink()
        lock.touch()
        os.link(lock, self.root / "second")
        code, _, error = self.engine(*change)
        self.assertEqual(code, 80, error)
        self.assertTrue(error.startswith("error: update: io: "), error)
        (self.root / "second").unlink()
        self.assertEqual(self.update(self.images(1002))[0], 0)

    def test_state_does_not_wait_for_a_fifo(self):
        self.start(self.images(1001))
        manifest = self.instance / instances.MANIFEST
        saved = manifest.read_bytes()
        manifest.unlink()
        os.mkfifo(manifest)
        self.assertEqual(self.state(), dict(state="damaged", reason="manifest"))
        with self.assertRaisesRegex(instances.Refusal, "damaged"):
            self.start(self.images(1001))
        manifest.unlink()
        manifest.symlink_to(self.root / "theirs")
        (self.root / "theirs").write_bytes(saved)
        self.assertEqual(self.state(), dict(state="damaged", reason="manifest"), "nor through a link")
        manifest.unlink()
        manifest.write_bytes(saved)
        self.assertEqual(self.state()["state"], "confirmed")

    def test_refused_instance_gets_no_lock_file(self):
        (self.instance / "disks-1").mkdir()
        for arguments in (("cuttlefish", self.images(1001), "--instance", self.instance, "--runtime", self.root,
                           "--avb-key", self.key),
                          ("update", self.images(1001), "--instance", self.instance, "--avb-key", self.key),
                          ("update", "--revert", "--instance", self.instance, "--avb-key", self.key)):
            code, _, error = self.engine(*arguments)
            self.assertEqual((code, error), (81, "error: instance: damaged: simulated"), arguments[:2])
            self.assertEqual(sorted(path.name for path in self.instance.iterdir()), ["disks-1"])
        code, _, error = self.revert("--if-unstarted", "1")
        self.assertEqual((code, error.split(": ")[2]), (80, "not-unused"))
        (self.instance / "disks-1").rmdir()
        self.assertEqual(self.update(self.images(1001))[0], 81)
        self.assertEqual(list(self.instance.iterdir()), [], "nor does an update of no instance")

    def test_confirmation_waits_for_android(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        current = int(self.state()["current"])
        before = instances.state_line(self.instance)
        with self.assertRaisesRegex(ValueError, "^Android has not started from these disks yet$"):
            instances.confirm(self.instance, current, begun=False)
        self.assertEqual(instances.state_line(self.instance), before)
        # The engine itself, asked on its control socket. It listens before Android runs.
        with self.running(self.images(1002), hold=True) as (send, runs):
            waiting = self.state()
            self.assertEqual((waiting["state"], waiting["attempts"], waiting["started"]), ("pending", "1", "yes"))
            for _ in range(2):
                with self.assertRaisesRegex(ValueError, "error Android has not started from these disks yet"):
                    send("update-confirm %d" % current)
                self.assertEqual(self.state(), waiting)
                self.assertTrue(instances.disks(self.instance, int(waiting["previous"])).is_dir())
            runs()
            send("update-confirm %d" % current)
            self.assertEqual(self.state()["state"], "confirmed")
            self.assertFalse(instances.disks(self.instance, int(waiting["previous"])).exists())
            # Confirming again is fine whenever it comes.
            send("update-confirm %d" % current)
        instances.confirm(self.instance, current, begun=False)

    def other_instance(self):
        """Another instance, as an app would put it where this one was."""
        other = self.root / "other"
        other.mkdir(mode=0o700)
        held, _, _ = instances.start(other, self.images(1001), self.key, "other", 1)
        held.close()
        return other

    def swap(self, other, link):
        """Sets the instance's folder aside and puts `other` there, or a link to it.
        Returns where each of them is afterwards."""
        aside = self.root / "aside"
        self.instance.rename(aside)
        if link:
            self.instance.symlink_to(other)
            return aside, other
        other.rename(self.instance)
        return aside, self.instance

    def test_an_engine_stays_in_the_folder_it_holds(self):
        for link in (False, True):
            with self.subTest(link=link):
                self.new_instance()
                self.start(self.images(1001))
                self.assertEqual(self.update(self.images(1002))[0], 0)
                pending = self.state()
                other = self.other_instance()
                with self.running(self.images(1002)) as (send, _):
                    # The app sets the folder aside while the engine lives and puts
                    # another instance there. The engine's locks allow that.
                    aside, there = self.swap(other, link)
                    before = self.files(there)
                    if link:
                        # A link is no instance to `state`, as to any engine.
                        self.assertEqual(self.engine("state", "--instance", self.instance)[0], 1)
                    else:
                        self.assertEqual(self.state()["label"], "other")
                    send("update-confirm " + pending["current"])
                    self.assertEqual(self.files(there), before, "the instance that is there now")
                    self.instance = aside
                    confirmed = self.state()
                    self.assertEqual((confirmed["state"], confirmed["current"], confirmed["held"]),
                                     ("confirmed", pending["current"], "yes"))
                    self.assertFalse(instances.disks(aside, int(pending["previous"])).exists())
                # It ends, asked to, and writes nothing where its path leads now either.
                self.assertEqual(self.files(there), before)

    def test_an_engine_that_stops_counts_in_the_folder_it_holds(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        other = self.other_instance()
        with self.running(self.images(1002)):
            self.assertEqual(self.state()["attempts"], "1")
            aside, there = self.swap(other, False)
            before = self.files(there)
        self.assertEqual(self.files(there), before)
        self.instance = aside
        self.assertEqual(self.state()["attempts"], "0", "a stop that somebody asked for is no failed start")

    def test_an_update_stays_in_the_folder_it_opened(self):
        for link in (False, True):
            for revert in (False, True):
                with self.subTest(link=link, revert=revert):
                    self.new_instance()
                    self.start(self.images(1001))
                    if revert:
                        self.assertEqual(self.update(self.images(1002))[0], 0)
                    other = self.other_instance()
                    moved = {}
                    verify = instances.installed_release if revert else instances.copy_system

                    def swap_while_verifying(*arguments, **options):
                        # Verifying the images is when an update takes longest.
                        if not moved:
                            moved["aside"], moved["there"] = self.swap(other, link)
                            moved["before"] = self.files(moved["there"])
                        return verify(*arguments, **options)

                    instance = self.instance
                    # A going back verifies the old images, and an update copies the new ones.
                    with patch.object(instances, "installed_release" if revert else "copy_system", swap_while_verifying):
                        if revert:
                            line = instances.revert(instance, self.key)
                        else:
                            line = instances.update(instance, self.images(1002), self.key, "second")
                    self.assertEqual(self.files(moved["there"]), moved["before"], "the instance that is there now")
                    # It says how the folder is that it changed.
                    self.assertTrue(line.startswith("state=confirmed current=1 " if revert else "state=pending "), line)
                    self.assertEqual(line, instances.state_line(moved["aside"]))

    def test_nothing_goes_before_a_sync_has_worked(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        unsynced = self.root / "trace.unsynced"
        with self.running(self.images(1002)) as (send, _):
            # The manifest is renamed, and the folder's sync after that fails. Everybody
            # reads the change, so the answer is yes.
            unsynced.touch()
            send("update-confirm " + pending["current"])
            self.assertEqual(self.state()["state"], "confirmed")
            # A power cut could still bring the manifest from before back, and that one
            # needs the old disks.
            self.assertEqual(sorted(path.name for path in old.iterdir()),
                             sorted(instances.SYSTEM + instances.DATA + ("started", "ticket")))
            self.assertEqual(instances.read(self.instance)[1]["dropping"], int(pending["previous"]))
            send("update-confirm " + pending["current"])
            self.assertTrue(old.is_dir())
            unsynced.unlink()
        # Nor does a start remove them while the disk cannot sync.
        with patch.object(instances, "SYNC_FAILS", True):
            with self.assertRaises(OSError):
                self.start(self.images(1002))
            self.assertTrue((old / "userdata.img").is_file())
        self.start(self.images(1002))
        self.assertFalse(old.exists())
        # Going back is the same the other way around.
        self.assertEqual(self.update(self.images(1003))[0], 0)
        new = instances.disks(self.instance, int(self.state()["current"]))
        with patch.object(instances, "SYNC_FAILS", True):
            line = instances.revert(self.instance, self.key)
            self.assertTrue(line.startswith("state=confirmed "), line)
            self.assertTrue((new / "userdata.img").is_file())
        self.start(self.images(1002))
        self.assertFalse(new.exists())

    def test_confirmation_needs_the_data_milestone(self):
        self.start(self.images(1001))
        hangs = self.images(1002, "behaviour=hang")
        self.assertEqual(self.update(hangs)[0], 0)
        pending = self.state()
        # This Android starts init and never reaches its data. An image that sends no
        # milestones looks the same to the engine.
        with self.running(hangs, reaches="start") as (send, _):
            for _ in range(2):
                with self.assertRaisesRegex(ValueError, "error no data milestone: "):
                    send("update-confirm " + pending["current"])
            self.assertEqual(self.state()["state"], "pending")
            self.assertTrue(instances.disks(self.instance, int(pending["previous"])).is_dir())

    def test_confirmation_gives_up_only_the_folders_on_record(self):
        for change in ("trade", "move", "replace"):
            with self.subTest(change=change):
                self.new_instance()
                self.start(self.images(1001))
                self.assertEqual(self.update(self.images(1002))[0], 0)
                pending = self.state()
                old, new = (instances.disks(self.instance, int(pending[key])) for key in ("previous", "current"))
                away = self.root / "away"
                with self.running(self.images(1002)) as (send, _):
                    if change == "trade":
                        new.rename(away)
                        old.rename(new)
                        away.rename(old)
                    elif change == "move":
                        new.rename(away)
                    else:
                        old.rename(away)
                        copy_fixture(away, old)
                    kept = lambda: [self.files(folder) for folder in (self.instance, away)]
                    before = kept()
                    with self.assertRaisesRegex(ValueError, "error replaced: "):
                        send("update-confirm " + pending["current"])
                    self.assertEqual(kept(), before, "nothing is removed or renamed")

    def test_a_folder_that_took_a_retired_ones_name_stays(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        unsynced = self.root / "trace.unsynced"
        with self.running(self.images(1002)) as (send, _):
            # Confirmed, and the cleanup waits for a disk that can sync again.
            unsynced.touch()
            send("update-confirm " + pending["current"])
            unsynced.unlink()
        # Meanwhile a restore puts another instance's disks under the old name.
        old.rename(self.root / "away")
        copy_fixture(self.root / "away", old)
        (old / "userdata.img").write_bytes(b"another instance")
        before = self.files(old)
        self.assertEqual(self.state(), dict(state="damaged", reason="leftover-disks", leftover=old.name))
        for arguments in (("cuttlefish", self.images(1002), "--instance", self.instance, "--runtime", self.root / "run",
                           "--avb-key", self.key),
                          ("update", self.images(1003), "--instance", self.instance, "--avb-key", self.key)):
            code, _, error = self.engine(*arguments)
            self.assertEqual((code, error), (81, "error: instance: leftover: simulated"))
        self.assertEqual(self.files(old), before)
        # Somebody moves it out, and the instance is what it was.
        old.rename(self.root / "looked-at")
        self.start(self.images(1002))
        self.assertEqual(self.state()["state"], "confirmed")

    def test_sockets_stay_out_of_the_instance(self):
        self.start(self.images(1001))
        inside = self.instance / "run"
        inside.mkdir(mode=0o700)
        for runtime in (self.instance, inside):
            code, _, error = self.engine("cuttlefish", self.images(1001), "--instance", self.instance, "--runtime", runtime,
                                         "--avb-key", self.key)
            self.assertEqual((code, error), (1, "error: --runtime must not be the instance's folder, or a folder in it"))
        self.assertEqual(sorted(path.name for path in inside.iterdir()), [])

    # Third review, finding 5
    def test_confirmation_goes_by_what_the_engine_opened_not_by_a_new_manifest(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        with self.running(self.images(1002)) as (send, _):
            # During the run a restore replaces the old disks, and the manifest with one
            # that has the replacement on its record.
            old.rename(self.root / "away")
            copy_fixture(self.root / "away", old)
            with (old / "userdata.img").open("r+b") as disk:
                disk.write(b"another instance")
            path = self.instance / instances.MANIFEST
            manifest = json.loads(path.read_text())
            manifest["inodes"][pending["previous"]] = old.stat().st_ino
            path.write_text(json.dumps(manifest))
            before = self.files(old)
            try:
                send("update-confirm " + pending["current"])
            except ValueError as error:
                refused = "error replaced: " in str(error)
            else:
                refused = False
            self.assertEqual((self.files(old) == before, refused), (True, True))

    # Third review, findings 2 and 3, as the simulator sees them
    def test_nothing_goes_once_what_the_removal_rests_on_has_changed(self):
        publish = instances.publish_retirement
        for change in ("the release that stays moves", "a mark arrives"):
            with self.subTest(change=change):
                self.new_instance()
                self.start(self.images(1001))
                self.assertEqual(self.update(self.images(1002))[0], 0)
                pending = self.state()
                old, new = (instances.disks(self.instance, int(pending[key])) for key in ("previous", "current"))

                def right_after(*arguments, **options):
                    # The manifest gives the new disks up, and before they go:
                    publish(*arguments, **options)
                    if change == "a mark arrives":
                        (new / "started").touch()
                    else:
                        old.rename(self.root / "away")

                # What is somebody's in the folder: everything but the engine's ticket.
                data = lambda: {name: holds for name, holds in self.files(new).items() if name != "ticket"}
                going = data()
                with patch.object(instances, "publish_retirement", right_after):
                    instances.revert(self.instance, self.key, if_unstarted=int(pending["current"]))
                if change == "a mark arrives":
                    self.assertEqual(data(), going | {"started": b""})
                    self.assertEqual(self.state(), dict(state="damaged", reason="leftover-disks", leftover=new.name))
                else:
                    self.assertEqual(data(), going)
                    self.assertTrue((self.root / "away" / "userdata.img").is_file())

    # Third review, finding 5
    def test_an_update_that_ends_early_leaves_an_instance_that_starts(self):
        save = instances.save
        for publishes in (False, True):
            with self.subTest(publishes=publishes):
                self.new_instance()
                self.start(self.images(1001))

                def end_early(instance, manifest):
                    # The process ends right before or right after the manifest that makes
                    # the new release the current one.
                    if manifest.get("previous"):
                        if publishes:
                            save(instance, manifest)
                        raise KeyboardInterrupt
                    save(instance, manifest)

                with patch.object(instances, "save", end_early), self.assertRaises(KeyboardInterrupt):
                    instances.update(self.instance, self.images(1002), self.key, "second")
                state = self.state()
                self.assertEqual((state["state"], state["current"]), ("pending", "2") if publishes else ("confirmed", "1"))
                self.start(self.images(1002 if publishes else 1001))
                # One update at a time: the one that got through waits to be confirmed.
                self.assertEqual(self.update(self.images(1003))[0], 80 if publishes else 0)
                names = sorted(path.name for path in self.instance.iterdir() if path.name.startswith("disks-"))
                self.assertEqual(len(names), 2, names)
                self.assertFalse([name for name in names if "partial" in name])

    # Third review, finding 5
    def test_the_manifest_is_layout_2_and_an_instance_is_taken_only_when_asked(self):
        self.start(self.images(1001))
        path = self.instance / instances.MANIFEST
        new = json.loads(path.read_text())
        self.assertEqual((new["layout"], new["folder"], new["inodes"]),
                         (2, self.instance.stat().st_ino, {"1": (self.instance / "disks-1").stat().st_ino}))
        older = {key: value for key, value in new.items() if key not in ("folder", "inodes")} | {"layout": 1}
        # The older layout with one release: an operation that is refused leaves it, and one
        # that goes ahead puts the folder on record.
        path.write_text(json.dumps(older))
        self.assertEqual(self.state()["state"], "confirmed")
        self.assertEqual(self.update(self.images(1002), SMOKE_SPACE="no")[0], 80)
        self.assertEqual(json.loads(path.read_text()), older)
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = json.loads(path.read_text())
        self.assertEqual((pending["layout"], sorted(pending["inodes"])), (2, ["1", "2"]))
        # With an update that waits, nobody can say which folder is whose. Nor with a copy.
        waiting = {key: value for key, value in pending.items() if key not in ("folder", "inodes")} | {"layout": 1}
        path.write_text(json.dumps(waiting))
        copy = self.root / "copy"
        copy_fixture(self.instance, copy)
        (copy / instances.MANIFEST).write_text(json.dumps(pending))
        copy.chmod(0o700)
        for instance in (self.instance, copy):
            before = self.files(instance)
            code, lines, _ = self.engine("state", "--instance", instance)
            self.assertEqual((code, lines), (0, ["state=damaged reason=replaced-disks current=2 previous=1"]))
            for arguments in (("cuttlefish", self.images(1002), "--instance", instance, "--runtime", self.root / "run",
                               "--avb-key", self.key),
                              ("update", self.images(1003), "--instance", instance, "--avb-key", self.key),
                              ("update", "--revert", "--instance", instance, "--avb-key", self.key)):
                self.assertEqual(self.engine(*arguments)[::2], (81, "error: instance: replaced: simulated"))
            self.assertEqual(self.files(instance), before)
            # Somebody asks, and the engine takes the folders as they are.
            code, lines, error = self.engine("adopt", "--instance", instance, "--avb-key", self.key)
            self.assertEqual((code, error), (0, ""))
            self.assertTrue(lines[-1].startswith("state=pending "), lines)
            taken = json.loads((instance / instances.MANIFEST).read_text())
            self.assertEqual((taken["layout"], taken["folder"]), (2, instance.stat().st_ino))
        self.assertIn("instance-adopt", self.engine("--features")[1][0].split())

    def test_accessibility_identity_follows_the_simulated_data_disk(self):
        def status(images):
            with self.running(images, reaches="unlock"):
                return Guest(self.root / "run", timeout=1).call("a11y.status")

        images = self.images(1001)
        first = status(images)
        self.assertEqual(status(images), first)
        updated = self.images(1002)
        self.assertEqual(self.update(updated, label="a" * 128)[0], 0)
        self.assertEqual(status(updated), first)

        self.instance = self.root / "another"
        self.instance.mkdir(mode=0o700)
        second = status(images)
        self.assertNotEqual(second["instance"], first["instance"])
        self.assertNotEqual(second["revision"], first["revision"])

    def test_an_instance_keeps_its_seed_and_a_copy_gets_its_own_when_adopt_is_told(self):
        """The smoke engine's command line, as an app would use it for its duplicate command."""
        seed = lambda folder: (folder / instances.IDENTITY).read_text()
        self.assertIn("instance-identity", self.engine("--features")[1][0].split())
        self.start(self.images(1001))
        first = seed(self.instance)
        self.assertRegex(first, r"\A[0-9a-f]{64}\n\Z")
        self.assertEqual((self.instance / instances.IDENTITY).stat().st_mode & 0o777, 0o600)
        self.assertNotIn(first.strip(), " ".join(self.engine("state", "--instance", self.instance)[1]))
        self.assertNotIn(first.strip(), (self.instance / instances.MANIFEST).read_text())
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        self.assertEqual(self.revert()[0], 0)
        self.assertEqual(seed(self.instance), first, "starts, an update and a going back keep it")
        # A copy has the file, and is the same device for as long as nobody says otherwise.
        copy = self.root / "copy"
        copy_fixture(self.instance, copy)
        (copy / "vm.lock").unlink(missing_ok=True)
        copy.chmod(0o700)
        taken = ("adopt", "--instance", copy, "--avb-key", self.key)
        self.assertEqual(self.engine(*taken)[0], 0)
        self.assertEqual(seed(copy), first)
        # Only `adopt` takes the word, and a refusal changes nothing.
        before = self.files(copy)
        for refused in (("update", self.images(1002), "--copy", "--instance", copy, "--avb-key", self.key),
                        ("state", "--copy", "--instance", copy)):
            self.assertEqual(self.engine(*refused)[0], 2, refused[:2])
        for bad in (("--instance", "--copy", copy, "--avb-key", self.key),
                    ("--instance", copy, "--avb-key", "--copy", self.key),
                    ("--instance", copy, "--avb-key", self.key, "--avb-min-rollback", "--copy", "1001"),
                    ("--copy", "--instance", copy, "--copy", "--avb-key", self.key)):
            self.assertEqual(self.engine("adopt", *bad)[0], 2, bad)
            self.assertEqual(self.files(copy), before)
        other = self.root / "other-key"
        other.write_bytes(b"another key")
        self.assertEqual(self.engine("adopt", "--copy", "--instance", copy, "--avb-key", other)[0], 79)
        self.assertEqual(self.files(copy), before)
        code, lines, error = self.engine("adopt", "--copy", "--instance", copy, "--avb-key", self.key)
        self.assertEqual((code, error), (0, ""))
        self.assertTrue(lines[-1].startswith("state=confirmed "), lines)
        self.assertFalse((copy / instances.IDENTITY).exists())
        self.assertEqual(seed(self.instance), first, "the original keeps its own")
        held, _, _ = instances.start(copy, self.images(1001), self.key, "first", 1, 0)
        held.close()
        self.assertNotEqual(seed(copy), first)

        # The Mac passes --copy after the instance and before the verified boot arguments.
        code, _, error = self.engine("adopt", "--instance", copy, "--copy", "--avb-key", self.key,
                                     "--avb-min-rollback", "1001")
        self.assertEqual((code, error), (0, ""))
        self.assertFalse((copy / instances.IDENTITY).exists())

    def test_a_seed_must_be_readable_and_have_one_name_before_replacement(self):
        images = self.images(1001)
        for text in ("", "short", "a" * 64 + "\n", "a" * 4096):
            with self.subTest(length=len(text)):
                self.instance = self.root / ("instance-%d" % len(text))
                self.instance.mkdir(mode=0o700)
                name = self.instance / instances.IDENTITY
                other = self.root / ("other-%d" % len(text))
                other.write_text(text)
                os.link(other, name)
                before = self.files(self.instance)
                with self.assertRaisesRegex(OSError, "identity in the instance"):
                    self.start(images)
                self.assertEqual(self.files(self.instance), before)
                self.assertTrue(name.samefile(other))
                other.unlink()
                name.chmod(0)
                try:
                    if not os.access(name, os.R_OK):
                        with self.assertRaisesRegex(OSError, "identity in the instance"):
                            self.start(images)
                finally:
                    name.chmod(0o600)
                self.assertEqual(self.files(self.instance), before)
                name.unlink()

    def test_something_else_under_the_seeds_name_stops_a_start_before_it_makes_anything(self):
        (self.instance / instances.IDENTITY).mkdir()
        before = self.files(self.instance)
        with self.assertRaisesRegex(OSError, "identity in the instance is not a file"):
            self.start(self.images(1001))
        self.assertEqual(self.files(self.instance), before, "a first start made no disks beside it")
        (self.instance / instances.IDENTITY).rmdir()
        self.start(self.images(1001))
        # A file there that is no seed is none, and the start writes one over it.
        (self.instance / instances.IDENTITY).write_text("not a seed\n")
        self.start(self.images(1001))
        self.assertRegex((self.instance / instances.IDENTITY).read_text(), r"\A[0-9a-f]{64}\n\Z")
        # A folder there stops a later start too, and nothing changes.
        (self.instance / instances.IDENTITY).unlink()
        (self.instance / instances.IDENTITY).mkdir()
        before = self.files(self.instance)
        with self.assertRaisesRegex(OSError, "identity in the instance is not a file"):
            self.start(self.images(1001))
        self.assertEqual(self.files(self.instance), before)

    def test_first_start_makes_a_confirmed_instance(self):
        self.assertEqual(self.state(), dict(state="none", clone="yes"))
        release, pending = self.start(self.images(1001))
        self.assertFalse(pending)
        self.assertEqual(release["rollback"], 1001)
        state = self.state()
        self.assertEqual(state["state"], "confirmed")
        self.assertEqual((state["label"], state["boot"], state["rollback"]), ("first", "green", "1001"))
        self.assertEqual(state["data-size"], str(1 << 30))
        self.assertEqual(state["patch-boot"], "2026-11-05")
        self.assertNotIn("attempts", state)
        self.assertNotIn("started", state)
        folder = instances.disks(self.instance, int(state["current"]))
        # The ticket is the engine's own, and is empty once Android runs from the folder.
        self.assertEqual(sorted(path.name for path in folder.iterdir()),
                         sorted(instances.SYSTEM + instances.DATA + ("started", "ticket")))
        self.assertEqual((folder / "ticket").read_bytes(), b"")
        # Another folder there changes nothing, and neither does a label.
        self.start(self.images(1002), label="other")
        self.assertEqual(self.state()["label"], "first")

    def test_a_refused_first_start_leaves_no_instance(self):
        with self.assertRaises(instances.Refusal) as refused:
            self.start(self.images(1001, "behaviour=refuse"))
        self.assertEqual(refused.exception.code, 78)
        self.assertEqual(self.state()["state"], "none")
        incomplete = self.images(1002)
        (incomplete / "super.img").unlink()
        with self.assertRaises(instances.Refusal):
            self.start(incomplete)
        self.assertEqual(self.state()["state"], "none")
        # Nothing is left of either: no folder, no manifest, no lock file, and no number.
        self.assertEqual(list(self.instance.iterdir()), [])
        self.start(self.images(1003))
        self.assertEqual(self.state()["current"], "1")

    def test_labels_are_checked_before_changing_the_instance(self):
        first, second = self.images(1001), self.images(1002)
        invalid = ("", "two words", "a/b", "ä", "x" * 129)
        for label in invalid:
            with self.subTest(label=label), self.assertRaisesRegex(ValueError, "--label"):
                self.start(first, label)
        self.assertEqual(list(self.instance.iterdir()), [])
        self.start(first, None)
        self.assertEqual(self.state()["label"], "-")
        manifest = self.instance / instances.MANIFEST
        before = manifest.read_bytes()
        for label in invalid:
            with self.subTest(label=label):
                code, _, error = self.update(second, label)
                self.assertNotEqual(code, 0)
                self.assertIn("--label", error)
                self.assertEqual(manifest.read_bytes(), before)
        label = "Build_1.2-rc".ljust(128, "-")
        self.assertEqual(self.update(second, label)[0], 0)
        self.assertEqual(self.state()["label"], label)

    def test_empty_system_images_cannot_be_installed_but_tiny_images_can(self):
        images = self.images(1001)
        for name in instances.SYSTEM:
            (images / name).write_bytes(name.encode())
        (images / "vbmeta.img").write_bytes(b"")
        with self.assertRaises(instances.Refusal):
            self.start(images)
        self.assertEqual(self.state()["state"], "none")
        (images / "vbmeta.img").write_bytes(b"vbmeta")
        self.start(images)
        before = self.state()
        (images / "boot.img").write_bytes(b"")
        self.assertEqual(self.update(images)[0], 78)
        self.assertEqual(self.state(), before)

    def test_the_minimum_applies_to_the_release_that_would_run(self):
        first, second = self.images(1001), self.images(1002)
        with self.assertRaisesRegex(instances.Refusal, "verified boot: vbmeta: rollback") as refused:
            self.start(first, minimum=1002)
        self.assertEqual(refused.exception.code, 78)
        self.assertEqual(self.state()["state"], "none")
        self.start(first, minimum=1001)
        before = self.state()
        self.assertEqual(before["current"], "1")
        with self.assertRaisesRegex(instances.Refusal, "verified boot: vbmeta: rollback"):
            self.start(second, minimum=1002)
        self.assertEqual(self.state(), before)

        checks = ("--instance", self.instance, "--avb-key", self.key, "--avb-min-rollback")
        self.assertEqual(self.engine("update", second, *checks, 1003)[0], 78)
        self.assertEqual(self.state(), before)
        self.assertEqual(self.engine("update", second, *checks, 1002)[0], 0)
        pending = self.state()
        self.assertEqual((pending["state"], pending["rollback"]), ("pending", "1001"))
        code, _, error = self.engine("update", "--revert", *checks, 1002)
        self.assertEqual((code, error), (78, "error: verified boot: vbmeta: rollback: simulated"))
        code, _, error = self.revert("--avb-min-rollback", 1002, "--if-unstarted", pending["current"])
        self.assertEqual((code, error), (78, "error: verified boot: vbmeta: rollback: simulated"))
        self.assertEqual(self.state(), pending)
        self.assertEqual(len(list(self.instance.glob("disks-*"))), 2)
        self.assertEqual(self.engine("update", "--revert", *checks, 1001)[0], 0)
        self.assertEqual(self.state(), before)

    def test_an_update_waits_until_its_confirm(self):
        self.start(self.images(1001))
        code, lines, _ = self.update(self.images(1002))
        self.assertEqual(code, 0)
        self.assertTrue(lines[-1].startswith("state=pending attempts=0 "), lines)
        state = self.state()
        self.assertEqual((state["label"], state["previous-label"]), ("second", "first"))
        self.assertGreater(int(state["current"]), int(state["previous"]))
        # The old index stays until the confirm.
        self.assertEqual(state["rollback"], "1001")
        old = instances.disks(self.instance, int(state["previous"]))
        new = instances.disks(self.instance, int(state["current"]))
        # The new Android runs on copies of the data disks.
        with (new / "userdata.img").open("rb") as disk:
            self.assertEqual(disk.read(20), b"opened by first\n    ")

        _, pending = self.start(self.images(1003))
        self.assertTrue(pending)
        self.assertEqual(self.state()["attempts"], "1")
        with (old / "userdata.img").open("rb") as disk:
            self.assertEqual(disk.read(16), b"opened by first\n")
        with self.assertRaisesRegex(ValueError, "the current disks are %s" % state["current"]):
            instances.confirm(self.instance, int(state["previous"]))
        instances.confirm(self.instance, int(state["current"]))
        after = self.state()
        self.assertEqual((after["state"], after["label"], after["rollback"]),
                         ("confirmed", "second", "1002"))
        self.assertFalse(old.exists())
        # Sending it twice is safe.
        instances.confirm(self.instance, int(state["current"]))
        self.assertEqual(self.state(), after)

    def test_update_preserves_data_across_each_sparse_disk(self):
        self.start(self.images(1001))
        old = instances.disks(self.instance, int(self.state()["current"]))
        for name in instances.DATA:
            with (old / name).open("r+b") as disk:
                size = disk.seek(0, os.SEEK_END)
                for offset in (8192, size // 2, size - len(name)):
                    disk.seek(offset)
                    disk.write(name.encode())

        self.assertEqual(self.update(self.images(1002))[0], 0)
        current = int(self.state()["current"])
        new = instances.disks(self.instance, current)
        for name in instances.DATA:
            with self.subTest(name=name):
                size = (old / name).stat().st_size
                self.assertEqual((new / name).stat().st_size, size)
                with (new / name).open("r+b") as disk:
                    for offset in (8192, size // 2, size - len(name)):
                        disk.seek(offset)
                        self.assertEqual(disk.read(len(name)), name.encode())
                    disk.seek(8192)
                    disk.write(b"changed")
                with (old / name).open("rb") as disk:
                    disk.seek(8192)
                    self.assertEqual(disk.read(len(name)), name.encode())
        instances.confirm(self.instance, current)
        self.assertFalse(old.exists())
        for name in instances.DATA:
            with (new / name).open("rb") as disk:
                disk.seek(-len(name), os.SEEK_END)
                self.assertEqual(disk.read(), name.encode())

    def test_state_rechecks_the_manifest_if_confirmation_removes_a_disk(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        lstat = instances.Name.lstat
        confirmed = False

        def confirm_after_last_name(path):
            nonlocal confirmed
            found = lstat(path)
            # A reader reaches the instance through its open folder, so by a relative path.
            if path.parts[-2:] == (old.name, instances.DATA[-1]) and not confirmed:
                confirmed = True
                instances.confirm(self.instance, int(pending["current"]))
            return found

        with patch.object(instances.Name, "lstat", confirm_after_last_name):
            line = instances.state_line(self.instance)
        self.assertFalse(old.exists())
        self.assertTrue(line.startswith("state=confirmed "), line)
        self.assertEqual(line, instances.state_line(self.instance))

    def test_state_tolerates_only_the_folder_being_retired(self):
        self.start(self.images(1001))
        remove = instances.Name.rmdir

        def inspect(folder, *more):
            seen.append(instances.state_line(self.instance))
            extra = self.instance / "disks-99"
            extra.mkdir()
            self.assertEqual(instances.state_line(self.instance),
                             "state=damaged reason=unknown-disks" + held)
            extra.rmdir()
            remove(folder, *more)
            seen.append(instances.state_line(self.instance))

        for revert in (True, False):
            with self.subTest(revert=revert):
                self.assertEqual(self.update(self.images(1002))[0], 0)
                current = int(self.state()["current"])
                # A revert holds the instance while it works. This confirm has no engine around it.
                held = " held=yes" if revert else ""
                seen = []
                with patch.object(instances.Name, "rmdir", inspect):
                    if revert:
                        instances.revert(self.instance, self.key)
                    else:
                        instances.confirm(self.instance, current)
                final = instances.state_line(self.instance)
                self.assertTrue(final.startswith("state=confirmed "), final)
                self.assertEqual(seen, [final + held, final + held])

    def test_next_update_finishes_interrupted_cleanup(self):
        for revert in (True, False):
            with self.subTest(revert=revert):
                self.instance = self.root / ("revert" if revert else "confirm")
                self.instance.mkdir(mode=0o700)
                self.start(self.images(1001))
                self.assertEqual(self.update(self.images(1002))[0], 0)
                pending = self.state()
                number = int(pending["current" if revert else "previous"])
                retired = instances.disks(self.instance, number)
                with patch.object(instances.Name, "unlink", autospec=True, side_effect=PermissionError) as remove:
                    if revert:
                        instances.revert(self.instance, self.key)
                    else:
                        instances.confirm(self.instance, int(pending["current"]))
                    self.assertEqual(remove.call_args.args[0].parent.name, retired.name)
                self.assertEqual(self.state()["state"], "confirmed")
                (retired / "boot.img").unlink()
                # An update that is refused finishes nothing, and one that goes through does.
                before = self.files(self.instance)
                self.assertEqual(self.update(self.images(1003), SMOKE_SPACE="no")[0], 80)
                self.assertEqual(self.files(self.instance), before)
                self.assertEqual(self.update(self.images(1003))[0], 0)
                self.assertFalse(retired.exists())
                instances.confirm(self.instance, int(self.state()["current"]))
                self.assertEqual(self.state()["state"], "confirmed")

    def test_interrupted_cleanup_keeps_old_disks_while_an_active_file_has_another_link(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        _, pending, _ = instances.read(self.instance)
        current = pending["current"]
        active = instances.disks(self.instance, current)
        old = instances.disks(self.instance, pending["previous"])
        with patch.object(instances.Name, "unlink", side_effect=PermissionError):
            instances.confirm(self.instance, current)
        manifest = self.instance / instances.MANIFEST
        before = manifest.read_bytes()
        saved = set(old.iterdir())
        for name in instances.SYSTEM + instances.DATA:
            with self.subTest(name=name):
                link = self.root / name
                os.link(active / name, link)
                with self.assertRaises(instances.Refusal) as refused:
                    self.start(self.images(1002))
                self.assertEqual(refused.exception.code, 81)
                with self.assertRaises(instances.Refusal):
                    instances.update(self.instance, self.images(1003), self.key, "third")
                instances.confirm(self.instance, current)
                self.assertEqual(manifest.read_bytes(), before)
                self.assertEqual(set(old.iterdir()), saved)
                link.unlink()
        self.start(self.images(1002))
        self.assertFalse(old.exists())
        self.assertNotIn("dropping", instances.read(self.instance)[1])

    def test_cleanup_waits_for_a_verified_current_release(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        _, pending, _ = instances.read(self.instance)
        current = pending["current"]
        old = instances.disks(self.instance, pending["previous"])
        active = instances.disks(self.instance, current)
        with patch.object(instances.Name, "unlink", side_effect=PermissionError):
            instances.confirm(self.instance, current)
        manifest = self.instance / instances.MANIFEST
        before = manifest.read_bytes()
        saved = set(old.iterdir())
        with self.assertRaisesRegex(instances.Refusal, "rollback"):
            self.start(self.images(1002), minimum=1003)
        self.assertEqual(set(old.iterdir()), saved)
        for name, contents, code in (("vbmeta.img", b"", 81), ("vbmeta.img", b"vbmeta", 78),
                                     ("init_boot.img", b"behaviour=refuse", 78)):
            with self.subTest(name=name, contents=contents):
                disk = active / name
                original = disk.read_bytes()
                disk.write_bytes(contents)
                with self.assertRaises(instances.Refusal) as refused:
                    self.start(self.images(1002))
                self.assertEqual(refused.exception.code, code)
                if code == 81:
                    # An update looks at the disks that are there, and not at their images.
                    self.assertEqual(self.update(self.images(1003))[0], code)
                instances.confirm(self.instance, current)
                self.assertEqual(manifest.read_bytes(), before)
                self.assertEqual(set(old.iterdir()), saved)
                disk.write_bytes(original)
        self.start(self.images(1002))
        self.assertFalse(old.exists())

    def test_confirmation_reports_only_failures_before_publication(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        # Load the smoke engine without leaving its service installed in other tests.
        with ExitStack() as stack:
            stack.enter_context(patch.object(sys, "path", sys.path.copy()))
            stack.enter_context(patch.object(sim, "Service", sim.Service))
            stack.enter_context(patch.object(socketserver.ThreadingUnixStreamServer, "daemon_threads", True))
            engine = stack.enter_context(runpy.run_path(str(ENGINE))["WindowSimulator"](self.root))
            engine.trace = stack.enter_context((self.root / "trace").open("w"))
            engine.instance = self.instance
            # Android has said that it reached its data. A confirm counts from then on.
            engine.reach("start", "data")
            sock = connect(stack, self.root / "control.sock", 2)
            replies = stack.enter_context(sock.makefile("rb"))
            confirm = "update-confirm " + pending["current"]
            self.assertTrue(self.start(self.images(1002))[1])
            unsaved = self.root / "trace.unsaved"
            unsaved.touch()
            with self.assertRaisesRegex(ValueError, "error not saved: No space left on device"):
                command(sock, replies, confirm)
            unsaved.unlink()
            with patch.object(instances, "save", side_effect=OSError("disk full")):
                with self.assertRaisesRegex(ValueError, "error not saved: disk full"):
                    command(sock, replies, confirm)
                self.assertEqual(self.state()["state"], "pending")
            with patch.object(instances.Name, "unlink", side_effect=PermissionError):
                command(sock, replies, confirm)
                self.assertTrue(old.is_dir())
                command(sock, replies, confirm)
                kind, manifest, _ = instances.read(self.instance)
                self.assertEqual((kind, manifest["dropping"]), ("confirmed", int(pending["previous"])))
            # A retry acknowledges the saved decision without trying to write or clean up.
            unsaved.touch()
            command(sock, replies, confirm)
            self.assertTrue(old.is_dir())
            self.assertEqual(instances.read(self.instance)[1], manifest)
            unsaved.unlink()
            command(sock, replies, confirm)
            self.assertTrue(old.is_dir())
        self.start(self.images(1002))
        self.assertFalse(old.exists())
        self.assertNotIn("dropping", instances.read(self.instance)[1])

    def test_confirmation_survives_a_failed_save_after_removal(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        _, pending, _ = instances.read(self.instance)
        save = instances.save

        def fail_cleanup(instance, manifest):
            if "dropping" not in manifest:
                raise OSError("disk full")
            save(instance, manifest)

        with patch.object(instances, "save", fail_cleanup):
            instances.confirm(self.instance, pending["current"])
            self.assertFalse(instances.disks(self.instance, pending["previous"]).exists())
            kind, manifest, _ = instances.read(self.instance)
            self.assertEqual((kind, manifest["dropping"]), ("confirmed", pending["previous"]))
        self.start(self.images(1002))
        self.assertNotIn("dropping", instances.read(self.instance)[1])

    def test_guarded_revert_succeeds_when_cleanup_stops_after_unlinking_the_disks(self):
        first = self.images(1001)
        self.start(first)
        self.assertEqual(self.update(self.images(1002))[0], 0)
        _, pending, _ = instances.read(self.instance)
        current = pending["current"]
        retired = instances.disks(self.instance, current)
        with patch.object(instances.Name, "rmdir", side_effect=PermissionError):
            instances.revert(self.instance, self.key, if_unstarted=current)
        kind, manifest, _ = instances.read(self.instance)
        self.assertEqual((kind, manifest["current"]), ("confirmed", pending["previous"]))
        self.assertEqual(manifest["dropping"], current)
        self.assertEqual(list(retired.iterdir()), [])
        self.assertFalse(self.start(first)[1])
        self.assertFalse(retired.exists())
        self.assertNotIn("dropping", instances.read(self.instance)[1])

    def test_a_folder_that_is_given_up_goes_with_whatever_is_in_it(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        current = int(self.state()["current"])
        new = instances.disks(self.instance, current)
        (new / "unexpected").write_bytes(b"not a disk")
        # The engine takes no stock of a folder that it made and that nothing has used.
        self.assertEqual(self.revert("--if-unstarted", current)[0], 0)
        self.assertFalse(new.exists())
        self.assertEqual(self.state()["state"], "confirmed")

    def test_cleanup_never_unlinks_a_file_added_after_inspection(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        _, manifest, _ = instances.read(self.instance)
        current = manifest["current"]
        old = instances.disks(self.instance, manifest["previous"])
        extra = old / "unexpected"
        unlink = instances.Name.unlink

        def add_file(path, *more):
            if not extra.exists():
                extra.write_bytes(b"keep")
            unlink(path, *more)

        with patch.object(instances.Name, "unlink", add_file):
            instances.confirm(self.instance, current)
        # The folder is given up and has lost its ticket, and something is in it. It
        # stays until somebody has looked.
        self.assertEqual(self.state(), dict(state="damaged", reason="leftover-disks", leftover=old.name))
        instances.confirm(self.instance, current)
        self.assertEqual(self.update(self.images(1003))[0], 81)
        self.assertEqual(extra.read_bytes(), b"keep")
        extra.unlink()
        self.assertEqual(self.state()["state"], "confirmed")
        self.assertTrue(old.is_dir())
        self.start(self.images(1002))
        self.assertFalse(old.exists())
        self.assertNotIn("dropping", instances.read(self.instance)[1])

    def test_damaged_manifest_cannot_discard_either_release(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        _, pending, _ = instances.read(self.instance)
        current, previous = pending["current"], pending["previous"]
        active = instances.disks(self.instance, current)
        old = instances.disks(self.instance, previous)
        with (active / "userdata.img").open("r+b") as disk:
            disk.write(b"new data")

        def contents():
            with (active / "userdata.img").open("rb") as new, (old / "userdata.img").open("rb") as saved:
                return new.read(4096), saved.read(4096)

        original = contents()
        for change in (dict(previous=current), dict(current=str(current)), dict(previous=True),
                       dict(vbmeta={}), dict(vbmeta={str(previous): None, str(current): "a" * 64}),
                       dict(labels={str(previous): "first", str(current): "x" * 129}),
                       dict(labels={str(previous): "first", str(current): 2}), dict(attempts=False)):
            with self.subTest(change=change):
                instances.save(self.instance, dict(pending, **change))
                self.assertEqual(self.state(), dict(state="damaged", reason="manifest"))
                self.assertEqual(self.revert("--if-unstarted", current)[0], 80)
                self.assertEqual(self.revert()[0], 81)
                with self.assertRaises(instances.Refusal):
                    instances.confirm(self.instance, current)
                self.assertEqual(contents(), original)

        instances.save(self.instance, pending)
        with patch.object(instances.Name, "unlink", side_effect=PermissionError):
            instances.confirm(self.instance, current)
        _, manifest, _ = instances.read(self.instance)
        for change in (dict(dropping=current), dict(dropping=manifest["next"]), dict(dropping=True),
                       dict(labels={}), dict(labels={str(current): 2}), dict(rollback=None)):
            with self.subTest(change=change):
                instances.save(self.instance, dict(manifest, **change))
                self.assertEqual(self.state(), dict(state="damaged", reason="manifest"))
                with self.assertRaises(instances.Refusal):
                    self.start(self.images(1002))
                self.assertEqual(self.update(self.images(1003))[0], 81)
                self.assertEqual(contents(), original)

        instances.save(self.instance, manifest)
        os.truncate(active / "metadata.img", 5)
        self.assertEqual(self.state(), dict(state="damaged", reason="disks"))
        with self.assertRaises(instances.Refusal):
            self.start(self.images(1002))
        self.assertEqual(contents(), original)

    def test_a_failed_manifest_save_keeps_both_folders(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        with patch.object(instances, "save", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                instances.confirm(self.instance, int(pending["current"]))
            with self.assertRaises(OSError):
                instances.revert(self.instance, self.key)
        self.assertEqual(self.state(), pending)

    def test_a_stop_that_somebody_asked_for_is_not_an_attempt(self):
        self.start(self.images(1001))
        self.update(self.images(1002))
        self.start(self.images(1002))
        self.start(self.images(1002))
        self.assertEqual(self.state()["attempts"], "2")
        instances.asked_to_stop(self.instance)
        self.assertEqual(self.state()["attempts"], "1")

    def assert_guard_refused(self, number):
        before = self.state()
        code, _, error = self.revert("--if-unstarted", number)
        self.assertEqual(code, 80, error)
        self.assertTrue(error.startswith("error: update: not-unused: "), error)
        self.assertEqual(self.state(), before)
        for name in ("current", "previous"):
            self.assertTrue(instances.disks(self.instance, int(before[name])).is_dir())

    def test_a_normal_stop_does_not_make_used_disks_safe_to_discard(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        self.start(self.images(1002))
        instances.asked_to_stop(self.instance)
        state = self.state()
        self.assertEqual((state["attempts"], state["started"]), ("0", "yes"))
        self.assert_guard_refused(state["current"])
        with open(instances.disks(self.instance, int(state["current"])) / "userdata.img", "rb") as disk:
            self.assertEqual(disk.readline(), b"opened by second\n")
        self.assertEqual(self.revert()[0], 0)

    def test_automatic_revert_requires_the_same_unused_disks_under_lock(self):
        self.start(self.images(1001))
        before = self.state()
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        self.assertEqual(pending["started"], "no")
        current = pending["current"]
        self.assert_guard_refused(pending["previous"])
        with instances.lock(self.instance):
            code, _, error = self.revert("--if-unstarted", current)
            self.assertEqual(code, 81)
            self.assertIn("instance: busy", error)
        self.assertEqual(self.state(), pending)
        self.assertEqual(self.revert("--avb-min-rollback", 1001, "--if-unstarted", current)[0], 0)
        self.assertEqual(self.state(), before)
        self.assertEqual(self.update(self.images(1003))[0], 0)
        self.assert_guard_refused(current)

    def test_an_interrupted_start_counts_even_without_a_marker(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        kind, manifest, _ = instances.read(self.instance)
        self.assertEqual(kind, "pending")
        manifest["attempts"] = 1
        instances.save(self.instance, manifest)
        self.assertEqual(self.state()["started"], "yes")
        self.assert_guard_refused(manifest["current"])

    def test_an_uncertain_marker_does_not_permit_automatic_revert(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        current = int(self.state()["current"])
        folder = instances.disks(self.instance, current)
        lstat = instances.Name.lstat

        def deny_marker(path):
            if path.parts[-2:] == (folder.name, "started"):
                raise PermissionError
            return lstat(path)

        with patch.object(instances.Name, "lstat", deny_marker):
            with self.assertRaisesRegex(instances.Refusal, "update: not-unused"):
                instances.revert(self.instance, self.key, if_unstarted=current)
        (folder / "started").symlink_to("missing")
        self.assert_guard_refused(current)

    def test_automatic_revert_keeps_both_releases_if_a_disk_is_missing_or_truncated(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        state = self.state()
        current = state["current"]
        manifest = self.instance / instances.MANIFEST
        before = manifest.read_bytes()
        folders = [instances.disks(self.instance, int(state[field])) for field in ("current", "previous")]
        for folder in folders:
            for name in ("userdata.img", "metadata.img", "super.img", "vbmeta.img"):
                with self.subTest(folder=folder, name=name):
                    disk = folder / name
                    saved = self.root / name
                    disk.rename(saved)
                    if name == "vbmeta.img":
                        disk.touch()
                    elif name != "super.img":
                        disk.write_bytes(b"short")
                    code, _, error = self.revert("--if-unstarted", current)
                    self.assertEqual(code, 80, error)
                    self.assertTrue(error.startswith("error: update: not-unused: "), error)
                    self.assertEqual(manifest.read_bytes(), before)
                    self.assertTrue(all(path.is_dir() for path in folders))
                    self.assertEqual(self.revert()[0], 81)
                    with self.assertRaises(instances.Refusal):
                        instances.confirm(self.instance, int(current))
                    self.assertEqual(manifest.read_bytes(), before)
                    saved.replace(disk)
        self.assertEqual(self.state(), state)

    def test_guard_is_only_valid_for_revert(self):
        self.start(self.images(1001))
        before = self.state()
        base = ("--instance", self.instance, "--avb-key", self.key)
        for args in [("state", "--instance", self.instance, "--if-unstarted", 1),
                     ("update", self.images(1002), *base, "--if-unstarted", 1),
                     ("update", "--revert", *base, "--if-unstarted", "bad")]:
            self.assertNotEqual(self.engine(*args)[0], 0)
        for bad in ["0", "-1", "+1", "1.0", "4294967296"]:
            self.assertIn("expected a positive disk number", self.revert("--if-unstarted", bad)[2])
        self.assertEqual(self.state(), before)

    def test_revert_requires_the_original_vbmeta_even_above_the_rollback_floor(self):
        self.start(self.images(1001))
        first = self.state()
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        new = instances.disks(self.instance, int(pending["current"]))
        manifest = self.instance / instances.MANIFEST
        before = manifest.read_bytes()
        for name in image_fixture.VBMETA:
            with self.subTest(name=name):
                disk = old / name
                original = disk.read_bytes()
                disk.write_bytes((self.images(1003) / name).read_bytes())
                for options in (("--if-unstarted", pending["current"]), ()):
                    code, _, error = self.revert(*options)
                    self.assertEqual((code, error), (78, "error: verified boot: vbmeta: hash: simulated"))
                    self.assertEqual(manifest.read_bytes(), before)
                    self.assertTrue(old.is_dir() and new.is_dir())
                disk.write_bytes(original)
        self.assertEqual(pending["previous-vbmeta"], first["vbmeta"])
        self.assertNotEqual(pending["vbmeta"], first["vbmeta"])
        self.assertEqual(self.revert("--if-unstarted", pending["current"])[0], 0)
        self.assertEqual(self.state(), first)

    def test_going_back_restores_the_old_release_and_its_data(self):
        self.start(self.images(1001))
        before = self.state()
        original = instances.disks(self.instance, int(before["current"])) / "userdata.img"
        # Leave the boot stamp alone.
        with original.open("r+b") as disk:
            disk.seek(1024)
            disk.write(b"first note")
        self.update(self.images(1002))
        pending = instances.disks(self.instance, int(self.state()["current"])) / "userdata.img"
        with pending.open("rb") as disk:
            disk.seek(1024)
            self.assertEqual(disk.read(10), b"first note")
        self.start(self.images(1002))
        with pending.open("r+b") as disk:
            disk.seek(1024)
            disk.write(b"newer note")
        code, lines, _ = self.revert()
        self.assertEqual(code, 0)
        self.assertEqual(self.state(), before)
        self.assertTrue(lines[-1].startswith("state=confirmed "))
        self.assertFalse(pending.exists())
        with original.open("rb") as disk:
            self.assertEqual(disk.read(16), b"opened by first\n")
            disk.seek(1024)
            self.assertEqual(disk.read(10), b"first note")
        self.assertEqual(len(list(self.instance.glob("disks-*"))), 1)
        code, _, error = self.revert()
        self.assertEqual((code, error), (80, "error: update: not-pending: nothing to go back from"))

    def test_a_release_that_fails_at_its_first_start_changes_nothing(self):
        self.start(self.images(1001))
        self.update(self.images(1002, "behaviour=refuse"))
        with self.assertRaises(instances.Refusal) as refused:
            self.start(self.images(1002))
        self.assertEqual(refused.exception.code, 78)
        self.assertEqual(refused.exception.line, "error: verified boot: vbmeta: hash: simulated")
        # The checks come before the count.
        pending = self.state()
        self.assertEqual((pending["attempts"], pending["started"]), ("0", "no"))
        self.assertEqual(self.revert("--if-unstarted", pending["current"])[0], 0)

    def test_failures_while_an_update_waits_have_their_own_codes(self):
        self.start(self.images(1001))
        for words, code in (("behaviour=crash", 70), ("behaviour=wipe", 82)):
            self.update(self.images(1002, words))
            with self.assertRaises(instances.Refusal) as refused:
                self.start(self.images(1002))
            self.assertEqual(refused.exception.code, code)
            self.assertEqual(self.state()["attempts"], "1")
            self.revert()

    def test_update_refusals_leave_the_state_as_it_was(self):
        code, _, error = self.update(self.images(1002))
        self.assertEqual((code, error), (81, "error: instance: none: simulated"))
        self.start(self.images(1001))
        before, kept = self.state(), self.files(self.instance)
        other = self.root / "other-key"
        other.write_bytes(b"another key")
        cases = [
            (self.update(self.images(1000)), 78, "verified boot: vbmeta: rollback"),
            (self.update(self.images(1002, "behaviour=unsigned")), 78, "verified boot: vbmeta: signature"),
            (self.update(self.images(1003, "boot=2026-10-05")), 80, "update: older"),
            (self.update(self.images(1004), SMOKE_CLONE="no"), 80, "update: no-clone"),
            (self.update(self.images(1005), SMOKE_SPACE="no"), 80, "update: no-space"),
            (self.engine("update", self.images(1006), "--instance", self.instance, "--avb-key", other), 79,
             str(self.instance)),
        ]
        for (code, _, error), expected, start in cases:
            self.assertEqual(code, expected, error)
            self.assertTrue(error.startswith("error: " + start), error)
            self.assertEqual(self.state(), before)
        # Not a byte is another, and no number is used up.
        self.assertEqual(self.files(self.instance), kept)
        self.assertEqual(self.state(SMOKE_CLONE="no")["clone"], "no")
        self.assertEqual(self.update(self.images(1007))[0], 0)
        self.assertEqual(int(self.state()["current"]), int(before["current"]) + 1)
        code, _, error = self.update(self.images(1008))
        self.assertEqual(code, 80)
        self.assertTrue(error.startswith("error: update: pending"), error)

    # The fourth review, finding 2
    def test_disks_that_android_used_stay_when_an_older_manifest_calls_them_unfinished(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        _, waiting, _ = instances.read(self.instance)
        self.start(self.images(1002), "second")
        new = instances.disks(self.instance, 2)
        used = self.files(new)
        # The manifest from the middle of that update comes back: to it, disks-2 is a
        # folder that is being made, and the engine may remove those.
        unfinished = dict(waiting, current=1, previous=None, making=[2],
                          labels={"1": waiting["labels"]["1"]}, vbmeta={"1": waiting["vbmeta"]["1"]})
        instances.save(self.instance, unfinished)
        self.assertEqual(self.state(), dict(state="damaged", reason="unknown-disks"))
        for arguments in (("cuttlefish", self.images(1001), "--instance", self.instance, "--runtime", self.root / "run",
                           "--avb-key", self.key),
                          ("update", self.images(1003), "--instance", self.instance, "--avb-key", self.key)):
            self.assertEqual(self.engine(*arguments)[0], 81)
        self.assertEqual(self.files(new), used)

    # The fourth review, findings 4 and 5, and what the search found beside them
    def test_a_command_that_is_refused_changes_nothing(self):
        self.start(self.images(1001))
        other = self.root / "other-key"
        other.write_bytes(b"another key")
        here = ("--instance", self.instance, "--avb-key")
        refused = [
            (("update", self.images(1000), *here, self.key), {}, 78),
            (("update", self.images(1002, "behaviour=unsigned"), *here, self.key), {}, 78),
            (("update", self.images(1003, "boot=2026-10-05"), *here, self.key), {}, 80),
            (("update", self.images(1004), *here, self.key), dict(SMOKE_CLONE="no"), 80),
            (("update", self.images(1005), *here, self.key), dict(SMOKE_SPACE="no"), 80),
            (("update", self.images(1006), *here, other), {}, 79),
            (("update", "--revert", *here, self.key), {}, 80),
            (("update", "--revert", "--if-unstarted", 1, *here, self.key), {}, 80),
            (("update", "--revert", *here, other), {}, 79),
            (("adopt", *here, other), {}, 79),
            (("cuttlefish", self.images(1001), "--runtime", self.root / "run", *here, other), {}, 79),
        ]
        manifest = self.instance / instances.MANIFEST
        older = {key: value for key, value in json.loads(manifest.read_text()).items()
                 if key not in ("folder", "inodes")} | {"layout": 1}

        def everything():
            """Every name in the instance, and what each file holds."""
            return sorted(str(path.relative_to(self.instance)) for path in self.instance.rglob("*")), self.files(self.instance)

        for layout, lock in ((2, True), (2, False), (1, False), (1, True)):
            if layout == 1:
                manifest.write_text(json.dumps(older))
            if lock:
                (self.instance / "vm.lock").touch()
            else:
                (self.instance / "vm.lock").unlink(missing_ok=True)
            before = everything()
            for arguments, environment, code in refused:
                with self.subTest(layout=layout, lock=lock, command=arguments[:2]):
                    self.assertEqual(self.engine(*arguments, **environment)[0], code)
                    self.assertEqual(everything(), before)
        # While an update waits, and from disks that Android has used.
        self.assertEqual(self.update(self.images(1002))[0], 0)
        self.start(self.images(1002), "second")
        before = everything()
        for arguments in (("update", self.images(1003), *here, self.key),
                          ("update", "--revert", "--if-unstarted", 2, *here, self.key)):
            self.assertEqual(self.engine(*arguments)[0], 80)
            self.assertEqual(everything(), before)
        # What an update left that was cut off is not for a refused one to remove, nor is
        # the unfinished copy of a manifest.
        self.assertEqual(self.revert()[0], 0)
        with patch.object(instances, "copy_data", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            instances.update(self.instance, self.images(1002), self.key, "second")
        (self.instance / (instances.MANIFEST + ".partial")).write_bytes(b"cut off")
        (self.instance / "vm.lock").unlink(missing_ok=True)
        before = everything()
        self.assertIn("disks-3", before[0])
        for arguments, environment, code in refused[:6]:
            with self.subTest(left=arguments[:2]):
                self.assertEqual(self.engine(*arguments, **environment)[0], code)
                self.assertEqual(everything(), before)
        # The one that goes through clears up.
        self.assertEqual(self.update(self.images(1002))[0], 0)
        self.assertEqual(sorted(path.name for path in self.instance.iterdir()),
                         ["disks-1", "disks-4", instances.IDENTITY, instances.MANIFEST, "vm.lock"])

    # The storage author's finding on round 5
    def test_a_leftover_folder_is_named_as_it_is_there(self):
        self.start(self.images(1001))
        # An update that was cut off when its folder was on record and empty.
        with patch.object(instances, "issue", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            instances.update(self.instance, self.images(1002), self.key, "second")
        hidden, shown = self.instance / ".disks-2.new", self.instance / "disks-2"
        self.assertTrue(hidden.is_dir() and not shown.exists())
        self.assertEqual(self.state()["state"], "confirmed", "empty, it is in nobody's way")
        # With a ticket that is not the manifest's, it is nothing that may go.
        (hidden / "ticket").write_text("0" * 32 + "\n")
        named = lambda name: dict(state="damaged", reason="leftover-disks", leftover=name)
        self.assertEqual(self.state(), named(".disks-2.new"), "only the folder that is there is named")
        before = self.files(self.instance)
        self.assertEqual(self.update(self.images(1003))[::2], (81, "error: instance: leftover: simulated"))
        self.assertEqual(self.files(self.instance), before)
        # Both are there: the one under the name that a person knows comes first.
        shown.mkdir(mode=0o700)
        (shown / "userdata.img").write_bytes(b"somebody's")
        self.assertEqual(self.state(), named("disks-2"))
        shown.rename(self.root / "looked-at")
        self.assertEqual(self.state(), named(".disks-2.new"), "and the other one after it")
        # Something under the name that is no folder, and a folder that nobody can open.
        hidden.rename(self.root / "aside")
        hidden.write_bytes(b"no folder")
        self.assertEqual(self.state(), named(".disks-2.new"))
        hidden.unlink()
        (self.root / "aside").rename(hidden)
        hidden.chmod(0)
        try:
            self.assertEqual(self.state(), named(".disks-2.new"))
        finally:
            hidden.chmod(0o700)
        # It goes between the finding and the answer. Then no name is said.
        find = instances.leftover

        def then_gone(*arguments):
            name = find(*arguments)
            hidden.rename(self.root / "gone")
            return name

        with patch.object(instances, "leftover", then_gone):
            self.assertEqual(instances.state_line(self.instance), "state=damaged reason=leftover-disks")
        self.assertEqual(self.state()["state"], "confirmed")
        self.assertEqual(self.update(self.images(1002))[0], 0)
        self.assertEqual(self.state()["current"], "3")

    def test_states_that_never_start(self):
        (self.instance / "disks.manifest").write_text("old")
        self.assertEqual(self.state(), dict(state="old-layout"))
        with self.assertRaises(instances.Refusal) as refused:
            self.start(self.images(1001))
        self.assertEqual((refused.exception.code, refused.exception.line),
                         (81, "error: instance: old-layout: simulated"))
        (self.instance / "disks.manifest").unlink()

        self.start(self.images(1002))
        manifest = self.instance / instances.MANIFEST
        saved = manifest.read_text()
        manifest.unlink()
        # A lost manifest never counts as a first start, so nothing is made anew.
        self.assertEqual(self.state(), dict(state="damaged", reason="no-manifest"))
        with self.assertRaises(instances.Refusal):
            self.start(self.images(1003))
        manifest.write_text("{")
        self.assertEqual(self.state()["reason"], "manifest")
        manifest.write_text(saved)
        self.assertEqual(self.state()["state"], "confirmed")
        (self.instance / "disks-9").mkdir()
        self.assertEqual(self.state()["reason"], "unknown-disks")
        (self.instance / "disks-9").rmdir()
        folder = next(self.instance.glob("disks-*"))
        os.truncate(folder / "userdata.img", 5)
        self.assertEqual(self.state()["reason"], "disks")
        manifest.write_text(saved.replace('"layout": 2', '"layout": 3'))
        self.assertEqual(self.state(), dict(state="new-layout"))

    def test_only_one_engine_or_update_holds_an_instance(self):
        held, _, _ = instances.start(self.instance, self.images(1001), self.key, "first", 1)
        code, _, error = self.update(self.images(1002))
        self.assertEqual(code, 81)
        self.assertTrue(error.startswith("error: instance: busy"), error)
        # `state` takes no lock.
        self.assertEqual(self.state()["state"], "confirmed")
        held.close()
        self.assertEqual(self.update(self.images(1002))[0], 0)

    def test_a_folder_that_others_can_read_is_refused(self):
        os.chmod(self.instance, 0o755)
        self.assertEqual(self.engine("state", "--instance", self.instance)[0], 1)

    def test_a_folder_that_cannot_be_searched_is_a_leftover(self):
        named = lambda name: dict(state="damaged", reason="leftover-disks", leftover=name)
        # One that a confirm gave up and that is still there, with its ticket.
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        with patch.object(instances, "SYNC_FAILS", True):
            instances.confirm(self.instance, int(pending["current"]))
        self.assertEqual(instances.read(self.instance)[1]["dropping"], 1)
        self.assertEqual(self.state()["state"], "confirmed")
        try:
            for mode in (0o400, 0):
                with self.subTest(kind="dropping", mode=oct(mode)):
                    old.chmod(mode)
                    self.assertEqual(self.state(), named("disks-1"))
                    for arguments in (
                        ("cuttlefish", self.images(1002), "--instance", self.instance, "--runtime", self.root / "run",
                         "--avb-key", self.key),
                        ("update", self.images(1003), "--instance", self.instance, "--avb-key", self.key),
                    ):
                        self.assertEqual(self.engine(*arguments)[::2], (81, "error: instance: leftover: simulated"))
        finally:
            old.chmod(0o700)
        # Once somebody can look again, it has its ticket and goes.
        self.start(self.images(1002))
        self.assertFalse(old.exists())
        self.assertEqual(sorted(p.name for p in self.instance.glob("disks-*")), ["disks-2"])

        # One that an update was making when it was cut off.
        self.instance = self.root / "unsearchable-made"
        self.instance.mkdir(mode=0o700)
        self.start(self.images(1001))
        with patch.object(instances, "copy_data", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            instances.update(self.instance, self.images(1002), self.key, "second")
        new = instances.disks(self.instance, 2)
        self.assertIn(2, instances.read(self.instance)[1]["making"])
        self.assertTrue((new / "boot.img").is_file())
        try:
            for mode in (0o400, 0):
                with self.subTest(kind="making", mode=oct(mode)):
                    new.chmod(mode)
                    self.assertEqual(self.state(), named("disks-2"))
                    for arguments in (
                        ("cuttlefish", self.images(1001), "--instance", self.instance, "--runtime", self.root / "run",
                         "--avb-key", self.key),
                        ("update", self.images(1003), "--instance", self.instance, "--avb-key", self.key),
                    ):
                        self.assertEqual(self.engine(*arguments)[::2], (81, "error: instance: leftover: simulated"))
                    code, _, error = self.engine("adopt", "--instance", self.instance, "--avb-key", self.key)
                    self.assertEqual((code, error), (0, ""))
                    self.assertEqual(self.state(), named("disks-2"))
        finally:
            new.chmod(0o700)
        self.assertTrue((new / "boot.img").is_file(), "nothing took it")

    def test_the_leftover_with_the_lowest_number_is_named(self):
        named = lambda name: dict(state="damaged", reason="leftover-disks", leftover=name)
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        with patch.object(instances, "SYNC_FAILS", True):
            instances.confirm(self.instance, 2)
        with patch.object(instances, "copy_data", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            instances.update(self.instance, self.images(1003), self.key, "third")
        _, manifest, _ = instances.read(self.instance)
        self.assertEqual((manifest["dropping"], manifest["making"]), (1, [3]))
        self.assertEqual(self.state()["state"], "confirmed", "each has its ticket")
        old, made = instances.disks(self.instance, 1), instances.disks(self.instance, 3)
        for folder in (old, made):
            (folder / instances.TICKET).write_text("0" * 32 + "\n")
        # Both are in the way: the lower number comes first, even though making is listed first.
        self.assertEqual(self.state(), named("disks-1"))
        self.assertEqual(self.update(self.images(1004))[::2], (81, "error: instance: leftover: simulated"))
        old.rename(self.root / "looked-at-1")
        self.assertEqual(self.state(), named("disks-3"))
        # Under one number, disks-<n> still comes before .disks-<n>.new.
        hidden = self.instance / ".disks-3.new"
        hidden.mkdir(mode=0o700)
        (hidden / "userdata.img").write_bytes(b"somebody's")
        self.assertEqual(self.state(), named("disks-3"))
        made.rename(self.root / "looked-at-3")
        self.assertEqual(self.state(), named(".disks-3.new"))

    def test_a_ticket_that_may_not_be_on_the_disk_gives_no_folder_up(self):
        # Confirm waits for the release folder sync after placing the ticket.
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        self.start(self.images(1002))
        manifest = self.instance / instances.MANIFEST
        before = manifest.read_bytes()
        with patch.object(instances, "RELEASE_SYNC_FAILS", True):
            with self.assertRaises(OSError):
                instances.confirm(self.instance, 2)
        self.assertEqual(manifest.read_bytes(), before, "no manifest names that ticket")
        self.assertEqual(sorted(p.name for p in self.instance.glob("disks-*")), ["disks-1", "disks-2"])
        instances.confirm(self.instance, 2)
        self.assertEqual(self.state()["state"], "confirmed")
        self.assertEqual(sorted(p.name for p in self.instance.glob("disks-*")), ["disks-2"])

        # Going back is the same the other way around.
        self.assertEqual(self.update(self.images(1003))[0], 0)
        self.start(self.images(1003))
        before = manifest.read_bytes()
        with patch.object(instances, "RELEASE_SYNC_FAILS", True):
            with self.assertRaises(OSError):
                instances.revert(self.instance, self.key)
        self.assertEqual(manifest.read_bytes(), before)
        self.assertEqual(sorted(p.name for p in self.instance.glob("disks-*")), ["disks-2", "disks-3"])
        self.assertEqual(self.revert()[0], 0)
        self.assertEqual((self.state()["state"], self.state()["current"]), ("confirmed", "2"))
        self.assertEqual(sorted(p.name for p in self.instance.glob("disks-*")), ["disks-2"])

        # An update whose ticket's folder cannot sync fails without leaving the instance damaged.
        with patch.object(instances, "RELEASE_SYNC_FAILS", True):
            with self.assertRaises(OSError):
                instances.update(self.instance, self.images(1004), self.key, "fourth")
        self.assertEqual((self.state()["state"], self.state()["current"]), ("confirmed", "2"))
        self.assertEqual(self.update(self.images(1004))[0], 0)

        # A start whose release folder cannot sync has not begun, so confirm refuses it.
        current = int(self.state()["current"])
        held, current_manifest, migrated = instances.prepare(self.instance, self.images(1004), self.key, "first", 1)
        with held:
            release = instances.verify(held, current_manifest)
            with patch.object(instances, "RELEASE_SYNC_FAILS", True):
                with self.assertRaises(OSError):
                    instances.begin(held, current_manifest, migrated, release)
            self.assertEqual(self.state()["attempts"], "0")
            with self.assertRaisesRegex(ValueError, "^Android has not started from these disks yet$"):
                instances.confirm(self.instance, current, held)

    def test_update_revert_and_adopt_report_io_errors_with_status_80(self):
        missing = self.root / "missing"
        self.assertEqual(self.engine("state", "--instance", missing)[:2], (0, ["state=none clone=yes"]))
        for arguments in (
            ("update", self.images(1001), "--instance", missing, "--avb-key", self.key),
            ("update", "--revert", "--instance", missing, "--avb-key", self.key),
            ("update", "--revert", "--if-unstarted", "1", "--instance", missing, "--avb-key", self.key),
            ("adopt", "--instance", missing, "--avb-key", self.key),
        ):
            self.assertEqual(self.engine(*arguments)[::2], (81, "error: instance: none: simulated"), arguments)

        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        kept = self.files(self.instance)

        # Mode 0755 folder, symlink to the folder, and a regular file at the path.
        link = self.root / "link"
        link.symlink_to(self.instance)
        regular = self.root / "regular"
        regular.write_bytes(b"not a folder")

        def check_bad(target, why):
            with self.subTest(why=why):
                self.assertEqual(self.engine("state", "--instance", target)[0], 1)
                for arguments in (
                    ("update", self.images(1003), "--instance", target, "--avb-key", self.key),
                    ("update", "--revert", "--instance", target, "--avb-key", self.key),
                    ("adopt", "--instance", target, "--avb-key", self.key),
                ):
                    code, _, error = self.engine(*arguments)
                    self.assertEqual(code, 80, (why, arguments, error))
                    self.assertTrue(error.startswith("error: update: io: "), (why, arguments, error))
                code, _, error = self.engine(
                    "update", "--revert", "--if-unstarted", "2", "--instance", target, "--avb-key", self.key)
                self.assertEqual(code, 80, (why, error))
                self.assertTrue(error.startswith("error: update: not-unused: "), (why, error))
                self.assertEqual(self.files(self.instance), kept)

        self.instance.chmod(0o755)
        try:
            check_bad(self.instance, "mode 0755")
        finally:
            self.instance.chmod(0o700)
        check_bad(link, "symlink")
        check_bad(regular, "regular file")

        # Bad vm.lock also exits 80 for adopt and update --revert.
        lock = self.instance / "vm.lock"
        for kind in ("fifo", "symlink", "hardlink"):
            lock.unlink(missing_ok=True)
            other = self.root / "lock-other"
            other.unlink(missing_ok=True)
            if kind == "fifo":
                os.mkfifo(lock)
            elif kind == "symlink":
                lock.symlink_to(other)
            else:
                lock.touch()
                os.link(lock, other)
            with self.subTest(lock=kind):
                for arguments in (
                    ("adopt", "--instance", self.instance, "--avb-key", self.key),
                    ("update", "--revert", "--instance", self.instance, "--avb-key", self.key),
                ):
                    code, _, error = self.engine(*arguments)
                    self.assertEqual(code, 80, (kind, arguments, error))
                    self.assertTrue(error.startswith("error: update: io: "), (kind, arguments, error))
                code, _, error = self.revert("--if-unstarted", "2")
                self.assertEqual(code, 80, (kind, error))
                self.assertTrue(error.startswith("error: update: not-unused: "), (kind, error))
        lock.unlink(missing_ok=True)

    def test_adopt_reads_its_flags_apart_from_their_values(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        # Flag-named folders and a flag-named key file work when passed as values.
        for name in ("--revert", "--label", "--if-unstarted", "--copy"):
            with self.subTest(name=name):
                work = self.root / ("work-" + name.lstrip("-"))
                work.mkdir(mode=0o700)
                copied = work / name
                copy_fixture(self.instance, copied)
                (copied / "vm.lock").unlink(missing_ok=True)
                copied.chmod(0o700)
                key_name = "--label" if name == "--copy" else "--copy"
                key_path = work / key_name
                key_path.write_bytes(self.key.read_bytes())
                result = subprocess.run(
                    [*self.engine_command, "adopt", "--instance", name,
                     "--avb-key", key_name, "--avb-min-rollback", "1001"],
                    cwd=work, capture_output=True, text=True, timeout=120)
                self.assertEqual((result.returncode, result.stderr.strip()), (0, ""))
                self.assertTrue(result.stdout.strip().startswith("state=pending "), result.stdout)
                taken = json.loads((copied / instances.MANIFEST).read_text())
                self.assertEqual((taken["layout"], taken["folder"]), (2, copied.stat().st_ino))
                self.assertEqual((copied / instances.IDENTITY).read_bytes(),
                                 (self.instance / instances.IDENTITY).read_bytes())

        # Flag-position rejections and invalid rollback values exit 2 without changing the instance.
        copied = self.root / "copied"
        copy_fixture(self.instance, copied)
        (copied / "vm.lock").unlink(missing_ok=True)
        copied.chmod(0o700)
        before = self.files(copied)
        for bad in (
            ("adopt", "--instance", copied, "--avb-key", self.key, "--revert"),
            ("adopt", "--instance", copied, "--avb-key", self.key, "--label", "x"),
            ("adopt", "--instance", copied, "--avb-key", self.key, "--if-unstarted", "2"),
            ("adopt", self.images(1001), "--instance", copied, "--avb-key", self.key),
            ("adopt", "--instance", copied),
            ("adopt", "--instance", copied, "--avb-key", self.key, "--avb-min-rollback", "-1"),
            ("adopt", "--instance", copied, "--avb-key", self.key, "--avb-min-rollback", "18446744073709551616"),
        ):
            with self.subTest(bad=bad):
                self.assertEqual(self.engine(*bad)[0], 2)
                self.assertEqual(self.files(copied), before)
        # Rollback floor still refuses adopt with 78 and changes nothing.
        code, _, error = self.engine("adopt", "--instance", copied, "--avb-key", self.key,
                                     "--avb-min-rollback", "1002")
        self.assertEqual((code, error), (78, "error: verified boot: vbmeta: rollback: simulated"))
        self.assertEqual(self.files(copied), before)

    def test_a_start_that_ends_before_android_runs_leaves_the_instance_as_it_was(self):
        # A refused first start removes the directory it created; bad --runtime creates nothing.
        fresh = self.root / "fresh"
        bad_runtime = self.root / "bad-run"
        bad_runtime.mkdir()
        bad_runtime.chmod(0o755)  # mkdir alone can leave it private under umask 077.
        self.assertEqual(self.engine(
            "cuttlefish", self.images(1001), "--instance", fresh, "--runtime", bad_runtime,
            "--avb-key", self.key)[0], 1)
        self.assertFalse(fresh.exists())
        good_runtime = self.root / "good-run"
        self.assertEqual(self.engine(
            "cuttlefish", self.images(1001, "behaviour=refuse"), "--instance", fresh,
            "--runtime", good_runtime, "--avb-key", self.key)[0], 78)
        self.assertFalse(fresh.exists(), "a refused first start removes the folder it made")

        # Existing instance with a pending update (so started/attempts/ticket are observable),
        # a boot-recovery BCB in misc.img, and no vm.lock.
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        current = instances.disks(self.instance, 2)
        misc = current / "misc.img"
        with misc.open("r+b") as disk:
            disk.write(b"boot-recovery" + b"\0" * 51 + b"recovery\n")
        bcb = misc.read_bytes()[:instances.BCB_SIZE]
        # No identity yet. An early refusal must leave that true.
        (self.instance / instances.IDENTITY).unlink()
        (self.instance / "vm.lock").unlink(missing_ok=True)
        everything = lambda: (
            sorted(str(path.relative_to(self.instance)) for path in self.instance.rglob("*")),
            self.files(self.instance),
        )
        before = everything()
        self.assertNotIn("vm.lock", before[0])

        # Prepare closed before begin removes vm.lock and leaves misc.img untouched.
        held, _, _ = instances.prepare(self.instance, self.images(1002), self.key, "first", 1)
        held.close()
        self.assertEqual(everything(), before)

        # CLI refusals before begin: rollback floor (78), wrong key (79), tampered vbmeta (78),
        # bad runtime (0755, symlink, 0500 -> 1), and failing trace open after verify (1).
        other_key = self.root / "other-key"
        other_key.write_bytes(b"another key")
        link_runtime = self.root / "link-run"
        link_runtime.symlink_to(good_runtime)
        readonly_runtime = self.root / "ro-run"
        readonly_runtime.mkdir(mode=0o500)
        occupied = self.root / "occupied"
        occupied.mkdir(mode=0o700)
        (occupied / "vsock.sock").write_bytes(b"in use")
        trace_dir = self.root / "trace-dir"
        trace_dir.mkdir(mode=0o700)
        try:
            cases = [
                ("rollback", ("cuttlefish", self.images(1002), "--instance", self.instance,
                              "--runtime", good_runtime, "--avb-key", self.key, "--avb-min-rollback", "1003"), {}, 78),
                ("wrong-key", ("cuttlefish", self.images(1002), "--instance", self.instance,
                               "--runtime", good_runtime, "--avb-key", other_key), {}, 79),
                ("runtime-0755", ("cuttlefish", self.images(1002), "--instance", self.instance,
                                  "--runtime", bad_runtime, "--avb-key", self.key), {}, 1),
                ("runtime-link", ("cuttlefish", self.images(1002), "--instance", self.instance,
                                  "--runtime", link_runtime, "--avb-key", self.key), {}, 1),
                ("runtime-0500", ("cuttlefish", self.images(1002), "--instance", self.instance,
                                  "--runtime", readonly_runtime, "--avb-key", self.key), {}, 1),
                ("second-listener", ("cuttlefish", self.images(1002), "--instance", self.instance,
                                     "--runtime", occupied, "--avb-key", self.key), {}, 1),
                ("trace-open", ("cuttlefish", self.images(1002), "--instance", self.instance,
                                "--runtime", good_runtime, "--avb-key", self.key),
                 dict(SMOKE_TRACE=str(trace_dir)), 1),
            ]
            for label, arguments, env, expected in cases:
                with self.subTest(case=label):
                    self.assertEqual(self.engine(*arguments, **env)[0], expected)
                    self.assertEqual(everything(), before)
                    self.assertEqual(misc.read_bytes()[:instances.BCB_SIZE], bcb)
                    self.assertFalse((self.instance / "vm.lock").exists())
        finally:
            readonly_runtime.chmod(0o700)
        self.assertEqual(self.files(occupied), {"vsock.sock": b"in use"})
        self.assertFalse((occupied / "control.sock").exists())

        # Tampered vbmeta.img fails verification with 78 and leaves misc.img and vm.lock untouched.
        vbmeta = current / "vbmeta.img"
        saved_vbmeta = vbmeta.read_bytes()
        vbmeta.write_bytes(b"tampered")
        try:
            self.assertEqual(self.engine(
                "cuttlefish", self.images(1002), "--instance", self.instance,
                "--runtime", good_runtime, "--avb-key", self.key)[0], 78)
            self.assertEqual(misc.read_bytes()[:instances.BCB_SIZE], bcb)
            self.assertFalse((self.instance / "vm.lock").exists())
            self.assertEqual((self.state()["attempts"], self.state()["started"]), ("0", "no"))
        finally:
            vbmeta.write_bytes(saved_vbmeta)

        # Also check a confirmed instance with a retired folder waiting: refused start
        # does not remove the retired folder, clear misc.img, or leave vm.lock.
        self.assertEqual(self.revert()[0], 0)
        self.assertEqual(self.update(self.images(1002))[0], 0)
        with patch.object(instances, "SYNC_FAILS", True):
            instances.confirm(self.instance, 3)
        old_retired = instances.disks(self.instance, 1)
        self.assertTrue(old_retired.is_dir())
        active = instances.disks(self.instance, 3)
        active_misc = active / "misc.img"
        with active_misc.open("r+b") as disk:
            disk.write(b"boot-recovery" + b"\0" * 51 + b"recovery\n")
        (self.instance / "vm.lock").unlink(missing_ok=True)
        before_retired = everything()
        self.assertEqual(self.engine(
            "cuttlefish", self.images(1002), "--instance", self.instance,
            "--runtime", good_runtime, "--avb-key", self.key, "--avb-min-rollback", "1003")[0], 78)
        self.assertEqual(everything(), before_retired)
        self.assertTrue(old_retired.is_dir())
        self.assertEqual(active_misc.read_bytes()[:instances.BCB_SIZE], bcb)
        self.assertFalse((self.instance / "vm.lock").exists())

        # Once verified and started, begin clears the recovery request on misc.img and retires disks-1.
        self.start(self.images(1002))
        self.assertFalse(old_retired.exists())
        self.assertEqual(active_misc.read_bytes()[:instances.BCB_SIZE], bytes(instances.BCB_SIZE))

        # A layout-1 manifest with boot-recovery in misc.img is neither migrated nor altered on refusal.
        manifest_path = self.instance / instances.MANIFEST
        older = {key: value for key, value in json.loads(manifest_path.read_text()).items()
                 if key not in ("folder", "inodes")} | {"layout": 1}
        manifest_path.write_text(json.dumps(older))
        with active_misc.open("r+b") as disk:
            disk.write(b"boot-recovery" + b"\0" * 51 + b"recovery\n")
        (self.instance / "vm.lock").unlink(missing_ok=True)
        before_older = everything()
        self.assertEqual(self.engine(
            "cuttlefish", self.images(1002), "--instance", self.instance,
            "--runtime", good_runtime, "--avb-key", self.key, "--avb-min-rollback", "1003")[0], 78)
        self.assertEqual(everything(), before_older)
        self.assertEqual(json.loads(manifest_path.read_text())["layout"], 1)
        self.assertEqual(active_misc.read_bytes()[:instances.BCB_SIZE], bcb)
        self.assertFalse((self.instance / "vm.lock").exists())


if __name__ == "__main__":
    unittest.main()
