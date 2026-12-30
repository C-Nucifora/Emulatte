"""Searches the engine's instance code and its simulator for sequences of steps that break
what the README promises. See update_model.py for the rules and update_search.py for the search.

There is no list of known failures. The search prints each broken rule with the shortest
steps that show it."""

import ast
import contextlib
import io
import os
from pathlib import Path
import random
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

import update_machines
from update_model import Violation
import update_search

HERE = Path(__file__).resolve().parent
# Only a safety net. Whoever reaches it has to lower the bounds in update_search.py.
LIMIT = 480


class PlantedFault(update_machines.Simulator):
    """The simulator with a fault put in on purpose. A folder that somebody moves away in the
    middle of a confirm loses its userdata.img at the new place.

    Only test_what_is_printed_can_be_run_again uses it. It is here and not beside the other
    machines, so that neither the search nor the UI smoke test can choose it."""

    confirming = False

    def do(self, command, cut=None, during=None):
        self.confirming = command.startswith("confirm ")
        return super().do(command, cut, during)

    def one(self, words):
        answer = super().one(words)
        if self.confirming and words[0] == "move" and answer.startswith("ok"):
            (self.world / words[2] / "userdata.img").unlink()
        return answer


class LateSeed(update_machines.Simulator):
    """The simulator with a fault put in on purpose. An adopt of a copy takes the instance
    first and its seed afterwards, so one that is cut off in between leaves a copy that
    starts as the device that the original is.

    Only test_an_adopt_of_a_copy_that_takes_it_before_its_seed_is_seen uses it."""

    def one(self, words):
        if words[0] != "adopt" or words[3:] != ["copy"]:
            return super().one(words)
        answer = super().one(words[:3])
        seed = self.instances.opened(self.world / words[1]) / self.instances.IDENTITY
        if answer.startswith("ok") and seed.exists():
            seed.unlink()
        return answer


@unittest.skipUnless(sys.platform == "linux", "needs Linux")
class SearchTests(unittest.TestCase):
    """The search itself: it has to see what is broken, and nothing else."""

    @classmethod
    def setUpClass(cls):
        stack = contextlib.ExitStack()
        cls.addClassCleanup(stack.close)
        cls.simulator = stack.enter_context(update_search.world(update_machines.Simulator))

    def steps(self, *steps):
        self.simulator.forget()
        for step in steps:
            self.simulator.step(step)
            self.assertEqual(self.simulator.found, [], step)
        return self.simulator

    def broken(self, sabotage, *steps):
        """What the last step breaks if the machine does `sabotage` in the middle of it."""
        here = self.steps(*steps[:-1])
        do = here.machine.do

        def worse(command, *more):
            done = do(command, *more)
            if command.split(" ")[0] == steps[-1][0].split("-")[0]:
                sabotage(here.machine.world)
            return done
        here.machine.do = worse
        try:
            here.step(steps[-1])
        finally:
            del here.machine.do
        return {violation.rule for violation in here.found}

    def test_a_deleted_file_of_a_start_is_seen(self):
        for name in ("userdata.img", "metadata.img", "misc.img", "frp.img"):
            self.assertIn("P1", self.broken(lambda world: (world / "a/disks-1" / name).unlink(),
                                            ("start", "a"), ("update", "a")), name)

    def test_changed_data_of_a_start_is_seen(self):
        self.assertIn("P1", self.broken(lambda world: (world / "a/disks-1/userdata.img").write_bytes(b"x"),
                                        ("start", "a"), ("update", "a")))

    def test_a_seed_that_a_command_changes_or_takes_is_seen(self):
        def other(world):
            (world / "a/identity").write_text("0123456789abcdef" * 4 + "\n")

        def none(world):
            (world / "a/identity").unlink()
        waits = (("start", "a"), ("update", "a"))
        for name, sabotage, steps in (
            ("an update writes another", other, waits),
            ("an update takes it", none, waits),
            ("a going back takes it", none, (*waits, ("revert", "a"))),
            ("a confirm writes another", other, (*waits, ("confirm", "a"))),
            ("an adopt takes it without being told", none, (("start", "a"), ("adopt", "a"))),
            ("an adopt of a copy leaves another", other, (("start", "a"), ("adopt-copy", "a"))),
            ("a start takes it", none, (("start", "a"), ("start", "a"))),
        ):
            self.assertEqual(self.broken(sabotage, *steps), {"P5"}, name)

    def test_a_seed_that_only_a_start_may_write_is_seen_from_others(self):
        def write(world):
            (world / "a/identity").write_text("0123456789abcdef" * 4 + "\n")
        # After the adopt of a copy there is none, and only the next start writes one.
        copied = (("start", "a"), ("adopt-copy", "a"))
        self.assertEqual(self.broken(write, *copied, ("update", "a")), {"P5"})
        self.assertEqual(self.broken(write, *copied, ("adopt", "a")), {"P5"})
        here = self.steps(*copied)
        self.assertNotIn("identity", here.place["a"].files)
        first = self.steps(("start", "a")).place["a"].files["identity"]
        here = self.steps(*copied, ("start", "a"), ("update", "a"), ("confirm", "a"))
        self.assertNotIn(here.place["a"].files["identity"], (None, first))

    def test_an_adopt_of_a_copy_that_takes_it_before_its_seed_is_seen(self):
        def broken(machine):
            found = set()
            with update_search.world(machine) as here:
                for cut in range(12):
                    steps = [("start", "a"), ("copy", "a", "b"), ("adopt-copy", "b", cut)]
                    found |= {(violation.rule, violation.text) for violation in update_search.run(steps, here)}
            return found
        self.assertEqual(broken(LateSeed), {("P5", "an adopt of a copy took it and left it the seed of the original")})
        self.assertEqual(broken(update_machines.Simulator), set())

    def test_a_remembered_confirm_keeps_what_its_start_made(self):
        """A confirm is learnt as a start and the confirm. The seed that this start wrote is the
        one that the world has, and not another one."""
        steps = [("start", "a"), ("adopt-copy", "a"), ("update", "a"), ("confirm", "a")]
        with update_search.world(lambda root: update_machines.Remembered(update_machines.Simulator(root))) as remembered:
            for here in (self.simulator, remembered):
                self.assertEqual(update_search.run(steps, here), [])
                self.assertIn("identity", here.place["a"].files)
            self.assertEqual(remembered.key(), self.simulator.key())
            # And a start that somebody ends, which is learnt the same way.
            for here in (self.simulator, remembered):
                self.assertEqual(update_search.run([*steps[:3], ("stop", "a"), ("confirm", "a")], here), [])
            self.assertEqual(remembered.key(), self.simulator.key())

    def test_what_the_person_gave_up_may_go(self):
        here = self.steps(("start", "a"), ("update", "a"), ("start", "a"), ("confirm", "a"))
        self.assertEqual(sorted(here.place["a"].disks), [2])
        here = self.steps(("start", "a"), ("update", "a"), ("start", "a"), ("revert", "a"))
        self.assertEqual(sorted(here.place["a"].disks), [1])

    def test_what_a_guarded_revert_deletes_was_given_up_by_nobody(self):
        def forget_that_it_ran(world):
            (world / "a/disks-2/started").unlink()
        here = self.steps(("start", "a"), ("update", "a"), ("start", "a"), ("stop", "a"))
        # Deleting the mark can make used disks look unused, says the README. Then the data goes.
        manifest = here.machine.world / "a/instance.manifest"
        manifest.write_text(manifest.read_text().replace('"attempts": 1', '"attempts": 0'))
        forget_that_it_ran(here.machine.world)
        here.see(here.machine.tree())
        here.step(("guarded", "a"))
        self.assertIn("P1", {violation.rule for violation in here.found})

    def test_a_mix_of_releases_is_seen(self):
        here = self.steps(("start", "a"), ("update", "a"))
        world = here.machine.world
        (world / "a/disks-2/metadata.img").write_bytes(bytes(1 << 20))
        here.see(here.machine.tree())
        here.step(("start", "a"))
        self.assertIn("P4", {violation.rule for violation in here.found})

    def test_a_silent_state_is_seen(self):
        here = self.steps(("start", "a"), ("copy", "a", "b"))
        do = here.machine.do
        here.machine.do = lambda command, *more: (["state=confirmed current=1"], 0) if command == "state b" else do(command, *more)
        try:
            here.look()
        finally:
            del here.machine.do
        self.assertEqual({violation.rule for violation in here.found}, {"P3"})

    def test_a_restored_world_is_the_same(self):
        here = self.steps(("start", "a"), ("update", "a"), ("copy", "a", "b"), ("start", "a"), ("revert", "a", 9))
        kept, key, states = here.keep(), here.key(), [here.state(x) for x in "ab"]
        here.resume(kept)
        self.assertEqual((here.key(), [here.state(x) for x in "ab"], here.machine.tree()), (key, states, here.tree))

    def test_each_trial_resumes_the_original_view_and_state(self):
        with update_search.world(lambda root: update_machines.Remembered(update_machines.Simulator(root))) as here:
            self.assertEqual(update_search.run([("start", "a")], here), [])
            first, key, state = here.keep(), here.key(), here.state("a")
            for step in [("older", "a"), ("copy", "a", "b"), ("update", "a")]:
                here.resume(first)
                self.assertEqual((here.key(), here.state("a"), here.machine.tree()), (key, state, first[0]))
                here.step(step)
                self.assertNotEqual(here.key(), key)
            pending = here.keep()
            for kept in (pending, first, first, pending):
                here.resume(kept)
                self.assertEqual(here.machine.tree(), kept[0])
                self.assertEqual(here.state("a").startswith("state=pending"), kept is pending)
                self.assertEqual(here.key() == key, kept is first)

    def test_a_competing_start_retries_the_lock_without_sleeping(self):
        here = self.steps(("start", "a"))
        instances = here.machine.instances
        lock, busy = instances.fcntl.flock, []

        def attempt(file, flags):
            try:
                return lock(file, flags)
            except BlockingIOError:
                busy.append(file)
                raise

        with unittest.mock.patch.object(instances, "sleep") as pause, \
                unittest.mock.patch.object(instances.fcntl, "flock", attempt):
            self.assertTrue(update_search.step_while(here, "update", "a", 0, ["start a r1 ours never"]))
            self.assertEqual(here.heard, [("refused busy", "same")])
            self.assertEqual(len(busy), 20)
            pause.assert_not_called()
            self.assertIs(instances.sleep, pause)

    def test_another_worker_cannot_reuse_a_saved_ticket(self):
        def worker(root):
            return update_machines.Remembered(update_machines.Simulator(root))

        # Both workers have learnt this update. One saves the first release's
        # manifest during another start and the other creates the next release.
        save, update = ("start", "a", "save", 2), ("update", "a")
        with update_search.world(worker) as first, update_search.world(worker) as second:
            for here in (first, second, self.simulator):
                self.assertEqual(update_search.run([save, update], here), [])
            self.assertEqual(update_search.run([save], first), [])
            second.resume(first.keep())
            second.step(update)
            self.assertEqual(second.found, [])
            self.assertEqual(second.key(), self.simulator.key())

    def test_random_words_count_only_by_where_they_come_again(self):
        """An engine may put one in its manifest and in a folder. No two runs have the same."""
        def key(in_a, in_b):
            here = self.steps(("start", "a"), ("copy", "a", "b"))
            for x, word in (("a", in_a), ("b", in_b)):
                (here.machine.world / x / "disks-1/ticket").write_text(word)
            here.see(here.machine.tree())
            return here.key()
        one, other, third = ("%032x" % number for number in (7 ** 40, 7 ** 41, 7 ** 42))
        self.assertEqual(key(one, one), key(other, other))
        self.assertEqual(key(one, other), key(other, third))
        self.assertNotEqual(key(one, one), key(one, other))

    def test_remembered_tickets_and_seeds_can_be_all_digits(self):
        steps = [("start", "a"), ("update", "a", 4)]
        with update_search.world(lambda root: update_machines.Remembered(update_machines.Simulator(root))) as remembered:
            # The interrupted update leaves a ticket in the manifest.
            with unittest.mock.patch.object(os, "urandom", side_effect=lambda size: b"\x12" * size):
                for here in (self.simulator, remembered):
                    self.assertEqual(update_search.run(steps, here), [])
                    self.assertEqual(here.steps, steps)
                    size, seed = here.place["a"].files["identity"]
                    self.assertEqual(len(seed), size)
                    self.assertRegex(seed, r"^[0-9a-f]{64}\x1f$")
            self.assertEqual(remembered.key(), self.simulator.key())

    def test_remembering_makes_no_difference(self):
        dice = random.Random(3)
        with update_search.world(lambda root: update_machines.Remembered(update_machines.Simulator(root))) as remembered:
            for _ in range(12):
                self.simulator.forget()
                remembered.forget()
                for _ in range(8):
                    step = dice.choice([*update_search.person_steps(self.simulator), *update_search.engine_steps(self.simulator)])
                    seen = [(here.step(step), here.key(), [violation.key() for violation in here.found])
                            for here in (self.simulator, remembered)]
                    self.assertEqual(*seen, self.simulator.steps)
                    if self.simulator.found:
                        break

    def test_what_is_printed_can_be_run_again(self):
        """The search finds the planted fault, and the steps that it prints show it again."""
        # Only what somebody else does during an operation, from one beginning.
        bounds, output = update_search.Bounds((), 0, 0), io.StringIO()
        with unittest.mock.patch.object(update_search, "DURING", ((*update_search.WAITS, *update_search.COPY),)):
            results = update_search.search(PlantedFault, bounds, 1, lambda text: None)
        with contextlib.redirect_stdout(output):
            update_search.report("planted", results)
        printed = re.findall(r"^planted: (P\d) ([^:]+): ([^\n]+)\n    (\[.*?\])$", output.getvalue(), re.M | re.S)
        lost = "a folder that was moved away during confirm lost files at its new place"
        self.assertEqual([found[:3] for found in printed], [("P1", "outside the promise", lost)], output.getvalue())
        steps = ast.literal_eval(printed[0][3])  # as --steps reads them
        self.assertIn("while", steps[-1])
        with update_search.world(PlantedFault) as planted:
            again = update_search.run(steps, planted)
        self.assertEqual([(violation.rule, violation.inside, violation.text, violation.steps) for violation in again],
                         [("P1", False, lost, steps)])
        self.assertEqual(update_search.run(steps, self.simulator), [], "without the fault nothing breaks")

    def test_a_saved_manifest_belongs_to_the_folders_that_it_names(self):
        """The long search called these two broken. In both, somebody saves the manifest of an
        instance whose folders are not that manifest's own, during an `adopt` and before it is
        through. The copy is still the old manifest. Later it is with its own folders again,
        and `confirmed` is then the right answer."""
        copied = [("start", "b"), ("copy", "b", "a"), ("adopt", "a", "save", 1), ("put", "a"), ("manifest", "a", "b")]
        moved = [("start", "b"), ("start", "a"), ("swap", 1), ("adopt", "a", "save", 1), ("exchange",), ("put", "b"), ("swap", 1)]
        for steps in (copied, moved):
            self.assertEqual(update_search.run(steps, self.simulator), [], steps)
        # The manifest of the copy is the original's, so it is right for the original.
        here = self.steps(*copied)
        self.assertTrue(here.state("b").startswith("state=confirmed current=1 "), here.state("b"))
        self.assertIsNone(here.mismatch("b"))
        # And wrong for the copy, which says so.
        self.assertIsNotNone(here.mismatch("a"))
        self.assertTrue(here.state("a").startswith("state=damaged reason=replaced-disks"), here.state("a"))

    def test_a_saved_manifest_keeps_the_disks_from_before_the_change(self):
        """Saving the manifest before an update writes its new one records the disks from before
        the change, even when the instance matched its manifest then. Putting that saved manifest
        back leaves the new folder outside its record, so a silent `confirmed` breaks P3."""
        here = self.steps(("start", "a"), ("update", "a", "save", 0), ("put", "a"))
        self.assertEqual(here.mismatch("a"), "disks-2 is another folder")
        do = here.machine.do
        here.machine.do = lambda command, *more: (["state=confirmed current=1"], 0) if command == "state a" else do(command, *more)
        try:
            here.look()
        finally:
            del here.machine.do
        self.assertEqual({violation.rule for violation in here.found}, {"P3"})

    def test_simulator_open_does_not_count_without_a_working_simulator(self):
        """Writing through instances.Name.open when no Simulator.do is active must not read a
        None Simulator.working, and Simulator.do must restore Simulator.working when it returns."""
        instances = self.simulator.machine.instances
        previous = update_machines.Simulator.working
        update_machines.Simulator.working = None
        try:
            with tempfile.TemporaryDirectory() as folder:
                with instances.Folder.open(Path(folder)) as opened:
                    with (opened / "probe").open("wb") as file:
                        file.write(b"ok")
                self.assertEqual((Path(folder) / "probe").read_bytes(), b"ok")
            self.simulator.machine.do("state a")
            self.assertIsNone(update_machines.Simulator.working)
        finally:
            update_machines.Simulator.working = previous

    def test_steps_are_shortened_to_what_matters(self):
        real, update_search.REAL = update_search.REAL, self.simulator
        run, update_search.run = update_search.run, lambda steps, here: (
            [Violation("P1", True, "it broke", steps)] if [step for step in steps if step[0] in ("start", "revert")] ==
            [("start", "a"), ("revert", "a")] else [])
        try:
            steps = [("start", "a"), ("copy", "a", "b"), ("update", "a", 3), ("swap", 1), ("revert", "a")]
            self.assertEqual(update_search.shorten(Violation("P1", True, "it broke", steps)), [("start", "a"), ("revert", "a")])
        finally:
            update_search.REAL, update_search.run = real, run


@unittest.skipUnless(sys.platform == "linux" and "RUNNER_TEMP" in os.environ, "needs the Linux CI engine checkout")
class PromiseTests(unittest.TestCase):
    def test_no_sequence_breaks_the_promise(self):
        with tempfile.TemporaryDirectory() as folder:
            program = update_machines.build(Path(os.environ["RUNNER_TEMP"]) / "engine/engine/hvf", Path(folder) / "build")
            command = [sys.executable, "-B", str(HERE / "update_search.py"), "--program", program]
            try:
                done = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                      timeout=None if os.environ.get("UPDATE_MODEL_LONG") else LIMIT)
            except subprocess.TimeoutExpired as late:
                self.fail(f"The search took {LIMIT} seconds. Lower its bounds in update_search.py.\n{(late.stdout or b'').decode()}")
        print(done.stdout)
        self.assertEqual(done.returncode, 0, done.stdout)


if __name__ == "__main__":
    unittest.main()
