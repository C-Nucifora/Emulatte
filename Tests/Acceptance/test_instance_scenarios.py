"""The scenarios of instance_scenarios.json, run against the engine's instance code and against
the simulator of the UI smoke test, with the same expected answers for both.

The table is data. A scenario is a list of steps, and a step is what is done and what has to
come of it. Both sides get the same steps and are held to the same answers, so one of them
cannot drift from the other without a scenario saying so. The machines are those of
update_machines.py: one command at a time on real files.

What a step can be:

    "start a r1 one"        a start of instance a with the images r1. Android writes "one"
    "confirm 2", "stop"     to the engine that runs
    "update a r2", "revert a", "guarded a 2", "adopt a"    with the instance's key
    "... theirs"            the same with another key, where a command takes one
    "state a"               the keys of the state line that say what the instance is
    "copy a b"              a copy of the instance without vm.lock, as a backup makes one
    "move a/disks-2 b/disks-2", "remove a/vm.lock", "file a.instance.manifest b/instance.manifest"
    "save a", "put a"       a copy of the manifest beside the instance, and that copy put back
    "older a"               the manifest as an engine before layout 2 wrote it
    "space no", "space yes" whether the volume has room for an update
    "folders a"             the numbers of the release folders that are there
    "data a 2"              what Android wrote last into disks-2
    "has PATH", "lacks PATH"
    "ticket a 2"            whether disks-2 has a ticket: none, live, or spent
    "saved a making"        whether the saved manifest has that word
    "layout a"              the layout that the manifest is written in
    "next a"                the number that the next new folder gets
    "adopt a copy"          an adopt that is told that the instance is a copy of another one
    "seed a"                which seed the instance has: none, or s1, s2 and so on for the
                            seeds of this scenario in the order in which they were seen

A step that is a dict runs a command up to a point in the middle of it:

    {"cut": "update a r2", "when": [...]}                 the engine ends there
    {"during": "start a r1 one", "others": ["adopt a"]}   somebody else's commands there

The two sides make different numbers of changes, so the point is not a number. It is the
first one after which every line of "when" holds, and those lines are steps with their
answers. Without "when" it is the second change. "unchanged" in place of an answer means that
the command is refused and that no name, size or content in the world is another afterwards.
"""

import json
import os
from pathlib import Path
import re
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE)]
try:
    import update_machines
    from update_model import KEY, MANIFEST, OTHER_KEY, make_images
except ImportError:  # the search is not in this checkout
    update_machines = None

SCENARIOS = json.loads((HERE / "instance_scenarios.json").read_text())
SAID = ("state", "reason", "attempts", "started", "current", "previous", "leftover", "held")
# Further than any operation gets.
FAR = 80


def told(answer):
    """An answer without what differs between an engine and its simulator by design."""
    if answer.startswith("state="):
        pairs = dict(pair.split("=", 1) for pair in answer.split(" "))
        return " ".join(f"{name}={pairs[name]}" for name in SAID if name in pairs)
    words = answer.split(" ")
    if words[0] == "ok":
        return " ".join(words[:2]) if len(words) > 1 and words[1].isdigit() else "ok"
    if words[:2] in (["refused", "boot-state"], ["refused", "79"]):
        return "refused key"
    return " ".join(words[:2])


class Run:
    """The steps of a scenario on one machine."""

    def __init__(self, machine):
        self.machine, self.world, self.heard = machine, machine.world, []

    def reset(self):
        """An empty world, with room."""
        self.machine.do("stop")
        self.machine.restore("")
        self.machine.space(True)
        self.seeds = {}

    def rows(self):
        return self.machine.tree().splitlines()

    def command(self, words):
        key = OTHER_KEY if words[-1] == "theirs" else KEY
        words = words[:-1] if words[-1] == "theirs" else words
        kind, rest = words[0], words[1:]
        if kind == "start":
            return f"start {rest[0]} {rest[1]} {key} {rest[2] if len(rest) > 2 else 'none'}"
        if kind == "update":
            return f"update {rest[0]} {rest[1]} {key}"
        if kind == "guarded":
            return f"guarded {rest[0]} {key} {rest[1]}"
        if kind == "adopt" and rest[1:] == ["copy"]:
            return f"adopt {rest[0]} {key} copy"
        if kind in ("revert", "adopt"):
            return f"{kind} {rest[0]} {key}"
        return " ".join(words)

    def step(self, step, cut=None, during=None):
        words = step.split(" ")
        kind, rest = words[0], words[1:]
        if kind == "copy":
            self.machine.copy(*rest)
        elif kind == "file":
            self.machine.copy_file(*rest)
        elif kind == "put":
            self.machine.copy_file(f"{rest[0]}.{MANIFEST}", f"{rest[0]}/{MANIFEST}")
        elif kind == "move":
            (self.world / rest[0]).rename(self.world / rest[1])
        elif kind == "remove":
            (self.world / rest[0]).unlink()
        elif kind == "older":
            self.machine.older(rest[0])
        elif kind == "space":
            self.machine.space(rest[0] == "yes")
        elif kind == "folders":
            return " ".join(sorted(path.name[6:] for path in (self.world / rest[0]).glob("disks-*")))
        elif kind == "data":
            with open(self.world / rest[0] / f"disks-{rest[1]}" / "metadata.img", "rb") as disk:
                return disk.read(64).rstrip(b"\0").decode()
        elif kind in ("has", "lacks"):
            return "yes" if (self.world / rest[0]).exists() == (kind == "has") else "no"
        elif kind == "seed":
            file = self.world / rest[0] / "identity"
            if not file.exists():
                return "none"
            text = file.read_text()
            if not re.fullmatch(r"[0-9a-f]{64}\n", text) or file.stat().st_mode & 0o777 != 0o600:
                return "not a seed"
            return self.seeds.setdefault(text, f"s{len(self.seeds) + 1}")
        elif kind == "ticket":
            ticket = self.world / rest[0] / f"disks-{rest[1]}" / "ticket"
            return "none" if not ticket.exists() else "live" if ticket.stat().st_size else "spent"
        elif kind == "saved":
            return "yes" if rest[1] in (self.world / f"{rest[0]}.{MANIFEST}").read_text() else "no"
        elif kind == "layout":
            return str(self.machine.layout((self.world / rest[0] / MANIFEST).read_text().replace("\n", "\x1f")))
        elif kind == "next":
            text = (self.world / rest[0] / MANIFEST).read_text()
            found = re.search(r'"next": (\d+)', text)
            return found[1] if found else str(int(re.search(r"(?m)^last (\d+)$", text)[1]) + 1)
        else:
            replies, _ = self.machine.do(self.command(words), cut, during)
            self.heard = [f"{told(answer)} {changed}" for answer, changed in replies[1:]]
            return told(replies[0])
        return "ok"

    def within(self, step, point):
        """A command up to a point in the middle of it, or with other commands there."""
        if "cut" in step:
            return self.step(step["cut"], cut=point)
        others = [self.command(other.split(" ")) for other in step["others"]]
        return " | ".join([self.step(step["during"], during=(point, others)), *self.heard])


class Scenarios:
    """The table on one machine. A subclass says which."""

    def play(self, name, steps, points, checked=True):
        """Runs the steps from nothing. `points` are the places of the steps that have one."""
        here, points = self.here, list(points)
        here.reset()
        for step, expected in steps:
            if isinstance(step, dict):
                answer = here.within(step, points.pop(0))
            elif expected.split(" ")[0] == "unchanged":
                before = here.rows()
                answer = here.step(step)
                if checked:
                    self.assertTrue(answer.startswith("refused"), f"{name}: {step} answered {answer}")
                    self.assertEqual(here.rows(), before, f"{name}: {step} was refused ({answer}) and changed something")
                answer = " ".join(["unchanged", *([answer] if " " in expected else [])])
            else:
                answer = here.step(step)
            if checked:
                self.assertEqual(answer, expected, f"{name}: {step}")
        return here

    def scenario(self, name, steps):
        points = []
        for index, (step, _) in enumerate(steps):
            if not isinstance(step, dict):
                continue
            # The place in this operation: the first one after which every line of
            # "when" holds. Without one it is the second change.
            for point in range(1, FAR) if "when" in step else (2,):
                here = self.play(name, steps[:index], points, checked=False)
                here.within(step, point)
                if all(here.step(line) == wanted for line, wanted in step.get("when", [])):
                    break
            else:
                self.fail(f"{name}: no place in {step} where {step.get('when')}")
            points.append(point)
        self.play(name, steps, points)

    def test_every_scenario(self):
        for scenario in SCENARIOS:
            with self.subTest(scenario["name"]):
                self.scenario(scenario["name"], scenario["steps"])

    @classmethod
    def temporary_folder(cls):
        folder = tempfile.TemporaryDirectory(prefix="scenarios.", dir=os.environ.get("RUNNER_TEMP"))
        cls.addClassCleanup(folder.cleanup)
        return Path(folder.name)

    @classmethod
    def begin(cls, machine):
        root = cls.temporary_folder()
        (root / "images").mkdir()
        make_images(root / "images")
        cls.here = Run(machine(root))
        cls.addClassCleanup(cls.here.machine.close)


@unittest.skipUnless(update_machines and sys.platform == "linux", "needs Linux")
class SimulatorScenarios(Scenarios, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.begin(update_machines.Simulator)


@unittest.skipUnless(update_machines and sys.platform == "linux" and "RUNNER_TEMP" in os.environ, "needs the Linux CI engine checkout")
class EngineScenarios(Scenarios, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        engine = Path(os.environ["RUNNER_TEMP"]) / "engine/engine/hvf"
        program = update_machines.build(engine, cls.temporary_folder() / "build")
        cls.begin(lambda root: update_machines.Engine(program, root))


if __name__ == "__main__":
    unittest.main()
