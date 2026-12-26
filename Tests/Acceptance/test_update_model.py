"""Searches the engine's instance code and its simulator for sequences of steps that break
what the README promises. See update_model.py for the rules and update_search.py for the search.

There is no list of known failures. The search prints each broken rule with the shortest
steps that show it."""

import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import unittest

import update_machines
from update_model import Violation
import update_search

HERE = Path(__file__).resolve().parent
# Only a safety net. Whoever reaches it has to lower the bounds in update_search.py.
LIMIT = 240


@unittest.skipUnless(sys.platform == "linux", "needs Linux")
class SearchTests(unittest.TestCase):
    """The search itself: it has to see what is broken, and nothing else."""

    @classmethod
    def setUpClass(cls):
        cls.simulator = cls.enterClassContext(update_search.world(update_machines.Simulator))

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
            if command.split(" ")[0] == steps[-1][0]:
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
        """Also what somebody else does in the middle of an operation. Outside the promise, so it stays that way."""
        steps = [("start", "a"), ("update", "a"), ("copy", "a", "b"), ("confirm", "a", "while", 2, "move a/disks-1 b/disks-11")]
        found = update_search.run(steps, self.simulator)
        self.assertEqual([(violation.rule, violation.inside, violation.steps) for violation in found], [("P1", False, steps)])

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
