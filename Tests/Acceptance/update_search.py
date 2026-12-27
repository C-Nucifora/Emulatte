#!/usr/bin/env python3
"""Looks for sequences of steps that break a rule of update_model.py.

    update_search.py ENGINE [--simulator-only] [--long] [--seed N] [--steps "[...]"]

ENGINE is the engine/hvf folder of a checkout by Tools/Engine/engine-source.sh. The search
has parts with bounds of their own, all fixed, so that a run is the same every time:

- every step in every order up to a length, with every interruption of every operation
- longer sequences around one way of moving things, with at most one interruption, or one
  copy of the manifest that somebody makes in the middle of an operation
- what somebody else does while an operation runs: commands on the held instance, which the
  engine has to answer, and moves of its folders, which are outside its promise
- random sequences of every step on real files

A world counts once, by `World.key`. Whatever breaks a rule is run again from nothing, on
real files, and made as short as it gets. The exit status is 1 if a rule broke that the
README promises. `--steps` runs one sequence, as they are printed.
"""

import argparse
import ast
from collections import namedtuple
import contextlib
import functools
import multiprocessing
import multiprocessing.util
import os
from pathlib import Path
import random
import shutil
import sys
import tempfile
import time

import update_machines
from update_model import IDENTITY, KEY, REFUSED, STEPS, World, make_images, said

ENGINE_STEPS = tuple(name for name, kind in STEPS.items() if kind == "engine" and name != "stop")
CONFIRMED = (("start", "a"),)
WAITS = (*CONFIRMED, ("update", "a"))
RAN = (*WAITS, ("start", "a"))
COPY = (("copy", "a", "b"),)

# Where to begin, which steps follow, how many of them may be interrupted, and how many follow.
Part = namedtuple("Part", "name begin steps interrupted length")
Bounds = namedtuple("Bounds", "parts sequences steps")

ALL = ("swap", "copy", "manifest", "older", *ENGINE_STEPS)
# The seed is beside the release folders and no part of which folder is which. With an adopt
# that takes it away, every world of these parts would come twice, with a seed and without.
# That adopt is in the parts that try everything, and in the random sequences. The rule about
# the seed is checked after every command of every part.
PLAIN = tuple(name for name in ENGINE_STEPS if name != "adopt-copy")
MOVED, COPIED, PUT = ("swap", *PLAIN), ("manifest", *PLAIN), ("put", *PLAIN)


def parts(whole, begun, moved, moved_ran, copied, put):
    return (
        Part("everything", (), ALL, 99, whole),
        Part("everything after an update of a copied instance", (*WAITS, *COPY), ALL, 99, begun),
        Part("everything after a new release ran in a copied instance", (*RAN, *COPY), ALL, 99, begun),
        Part("release folders move, from an update that waits", (*WAITS, *COPY), MOVED, 1, moved),
        Part("release folders move, from a new release that ran", (*RAN, *COPY), MOVED, 1, moved_ran),
        Part("manifests are copied, from a confirmed release", (*CONFIRMED, *COPY), COPIED, 1, copied),
        Part("a manifest is saved during an operation and put back", CONFIRMED, PUT, 1, put),
    )


# For a hosted runner with four cores, about three minutes for both. See the README.
ENGINE_BOUNDS = Bounds(parts(3, 2, 6, 5, 5, 5), 1200, 14)
SIMULATOR_BOUNDS = Bounds(parts(2, 1, 3, 3, 4, 4), 300, 14)
LONG_ENGINE = Bounds(parts(4, 3, 8, 7, 7, 7), 20000, 24)
LONG_SIMULATOR = Bounds(parts(3, 2, 6, 5, 6, 6), 4000, 24)
# Where somebody else does something while an operation runs.
DURING = (CONFIRMED, (*CONFIRMED, *COPY), (*WAITS, *COPY), (*RAN, *COPY), ())


@contextlib.contextmanager
def world(machine):
    """A world on a machine that `machine` makes in a new folder, in memory where there is some."""
    shared = Path("/dev/shm")
    root = Path(tempfile.mkdtemp(prefix="update-model.", dir=shared if shared.is_dir() else None))
    made = None
    try:
        (root / "images").mkdir()
        make_images(root / "images")
        made = machine(root)
        yield World(made)
    finally:
        if made:
            made.close()
        shutil.rmtree(root, ignore_errors=True)


# ---- what can happen in a world

def person_steps(here):
    numbers = sorted({number for place in here.place.values() for number in place.disks})
    yield from (("swap", number) for number in numbers if len(here.place) == 2)
    for x, y in ("ab", "ba"):
        if x in here.place:
            yield "copy", x, y
            if y in here.place and here.place[x].manifest is not None:
                yield "manifest", x, y
            if here.can_be_older(x):
                yield "older", x
            if here.possible(("put", x)):
                yield "put", x


def engine_steps(here):
    for x in "ab":
        yield "start", x
        if x in here.place:
            yield "adopt", x
            # Without a seed it is the same as `adopt`.
            if IDENTITY in here.place[x].files:
                yield "adopt-copy", x
            yield "update", x
            if here.state(x).startswith("state=pending"):
                yield from (("confirm", x), ("revert", x), ("guarded", x))


def steps_while_running(here):
    """A folder moves while Android runs, and then comes the confirm. For real files only."""
    for x in sorted(here.place) if len(here.place) == 2 else ():
        state = here.state(x)
        if state.startswith("state=pending"):
            yield from (("confirm-swap", x, int(said(state, name))) for name in ("current", "previous"))
            yield "confirm-exchange", x


def refuse(here, name, x):
    """A form that has to be refused. It changes nothing, so it is no step that others follow."""
    here.steps.append(("refuse", name, x))
    state = here.state(x)
    if state.startswith("state=none") and name == "start-key":
        return  # there is no instance yet that has a key
    if name == "update-space":
        here.machine.space(False)
    answer = here.command(x, REFUSED[name].format(x=x, next=here.next(x), current=said(state, "current") or 1), None)
    here.machine.space(True)
    if state.startswith(("state=confirmed", "state=pending")) and not answer.startswith("refused"):
        here.complain("P2", f"{name} was not refused")


# ---- the processes that do the work, each with worlds of its own

HERE = REAL = None


def begin(machine):
    """`HERE` remembers what the machine did, and `REAL` does it on files each time."""
    global HERE, REAL
    for name, made in (("HERE", world(lambda root: update_machines.Remembered(machine(root)))), ("REAL", world(machine))):
        globals()[name] = made.__enter__()
        multiprocessing.util.Finalize(None, made.__exit__, args=(None, None, None), exitpriority=1)


def only(found):
    """The first of each kind."""
    kinds = {}
    for violation in found:
        kinds.setdefault(violation.key(), violation)
    return list(kinds.values())


def start_from(steps):
    HERE.forget()
    for step in steps:
        HERE.step(step)
        if HERE.found:
            return None, HERE.found
    return (HERE.key(), HERE.keep()), []


def expand(job):
    """Everything of `steps` that can happen next, with every interruption if one more is allowed."""
    kept, steps, interrupted, more = job
    here, found, after = HERE, [], {}

    def one(step, left):
        here.resume(kept)
        answer = here.step(step)
        changes = here.changes
        if here.found:
            found.extend(here.found)  # and what follows from a broken world says nothing
        elif here.tree != kept[0]:
            key = here.key()
            if after.get(key, (-1,))[0] < left:
                # The last level still checks every step and counts each world.
                # No worker needs to resume those worlds.
                after[key] = left, here.keep() if more else None
        return answer, changes

    here.resume(kept)
    possible = [step for step in (*person_steps(here), *engine_steps(here)) if step[0] in steps]
    if steps == ALL:
        for x in sorted(here.place):
            for name in REFUSED:
                refuse(here, name, x)
                found.extend(here.found)
                here.resume(kept)
    for step in possible:
        answer, changes = one(step, interrupted)
        if interrupted and answer and answer.startswith("ok"):
            for cut in range(changes):
                one((*step, cut), interrupted - 1)
                if "put" in steps:
                    one((*step, "save", cut), interrupted - 1)
    return [(key, left, kept) for key, (left, kept) in after.items()], only(found)


def explore(pool, part, found, worlds, say):
    """Breadth first. A world comes again only if more interruptions are left for it."""
    first, broken = pool.apply(start_from, (part.begin,))
    found += broken
    frontier, seen = [(first[1], part.interrupted)] if first else [], {}
    for depth in range(1, part.length + 1):
        more = depth < part.length
        following = {}
        # Consume results in order so equivalent worlds keep the same first
        # history. Discard duplicates before the whole level is in memory.
        jobs = ((kept, part.steps, left, more) for kept, left in frontier)
        for after, broken in pool.imap(expand, jobs, chunksize=4):
            found += broken
            for key, left, kept in after:
                if seen.get(key, -1) < left:
                    seen[key] = left
                    if more:
                        following[key] = kept, left
        frontier = list(following.values())
    worlds.update(seen)
    say(f"{part.name}: every sequence up to {part.length} more steps, {len(seen)} worlds")


def wander(seed, number, length):
    """One random sequence on real files. An operation is often cut off, and what is possible
    only while an engine runs is in it too."""
    here, dice = REAL, random.Random(f"{seed}/{number}")
    here.forget()
    for _ in range(length):
        possible = [*person_steps(here), *engine_steps(here), *steps_while_running(here), *(("stop", x) for x in here.place)]
        if len(here.place) == 2:
            possible.append(("exchange",))
        kinds = sorted({step[0] for step in possible})
        kind = dice.choice(kinds)
        step = dice.choice([step for step in possible if step[0] == kind])
        if kind in ENGINE_STEPS and dice.random() < 0.35:
            step = (*step, dice.randrange(30))
        elif kind in ENGINE_STEPS and dice.random() < 0.15:
            step = (*step, "save", dice.randrange(30))
        here.step(step)
        if not here.found and here.place and dice.random() < 0.3:
            refuse(here, dice.choice(sorted(REFUSED)), dice.choice(sorted(here.place)))
            if not here.found:
                here.steps.pop()
        if here.found:
            break
    return here.key(), only(here.found)


def judge(here, kind, command, answer, tree):
    """What somebody else's command got while `kind` ran, and whether it changed the instance."""
    name = command.split(" ")[0]
    if tree != "same":
        here.complain("P2", f"{name} during {kind} changed the instance")
    if name == "state":
        if not answer.endswith(" held=yes"):
            here.complain("P2", f"state during {kind} does not say held=yes")
    # `update` and `--revert` need an instance, and a first start has none yet.
    elif answer != "refused busy" and not (answer == "refused none" and len(here.steps) == 1 and name not in ("adopt", "start")):
        here.complain("P2", f"{name} during {kind} answers {answer} and not busy")


def judge_move(here, kind, command, answer):
    """Outside the promise. Whoever moved a folder has all of it only if nothing goes after that."""
    number = int(command.rpartition("-")[2])
    place = here.place["b"].disks.get(number) if "b" in here.place else None
    if answer.startswith("ok ") and place and len(place.files) < int(answer[3:]):
        here.complain("P1", f"a folder that was moved away during {kind} lost files at its new place", False)


def step_while(here, kind, x, at, commands):
    """One operation, with `commands` of somebody else right before its change `at`. False if
    it has no such change. Only what they mean counts here: the operation has parts of its own."""
    moves = commands[0].startswith("move ")
    here.during, here.heard = (kind, at, commands, not moves), []
    here.step((kind, x))
    here.found, last = [], here.steps[-1]
    for command, (answer, tree) in zip(commands, here.heard):
        here.steps[-1] = (*last, "while", at, command)
        if moves:
            judge_move(here, kind, command, answer)
        else:
            judge(here, kind, command, answer, tree)
    return bool(here.heard)


def meanwhile(steps, kind):
    """What somebody else does before each change of one operation on "a"."""
    here, found, times = REAL, [], 0
    here.forget()
    for step in steps:
        here.step(step)
    if not here.possible((kind, "a")) or kind != "start" and not steps:
        return found, times
    state, kept = here.state("a"), here.keep()
    if kind in ("confirm", "revert", "guarded") and not state.startswith("state=pending"):
        return found, times
    commands = [f"adopt a {KEY}", f"start a r1 {KEY} never", f"update a {here.next('a')} {KEY}", f"revert a {KEY}",
                f"guarded a {KEY} {said(state, 'current') or 1}", "state a"]
    moves = [[f"move a/disks-{number} b/disks-{number + 10}"] for number in (1, 2, 3)] if "b" in here.place else []
    for other in (commands, *moves):
        for at in range(99):
            here.resume(kept)
            if not step_while(here, kind, "a", at, other):
                break
            times += 1
            found += here.found
    return only(found), times


# ---- one sequence, from nothing and on real files

def run(steps, here):
    """Does the steps. Gives what the first broken rule was, or nothing."""
    here.forget()
    for step in steps:
        if "while" in step and here.possible(step[:2]):
            step_while(here, *step[:2], step[3], [step[4]])
        elif not here.possible(step):
            return []
        elif step[0] == "refuse":
            refuse(here, *step[1:])
        else:
            here.step(step)
        if here.found:
            return here.found
    return []


def shorten(violation):
    """Leaves out steps and interruptions for as long as the same rule breaks in the same way.
    None if it does not break on real files at all."""
    wanted, steps = violation.key(), list(violation.steps)

    def breaks(steps):
        return any(found.key() == wanted for found in run(steps, REAL))
    if not breaks(steps):
        return None
    shorter = True
    while shorter:
        shorter = False
        for size in (3, 2, 1):
            for at in range(len(steps) - size, -1, -1):
                if breaks(steps[:at] + steps[at + size:]):
                    del steps[at:at + size]
                    shorter = True
        for at, step in enumerate(steps):
            if step[0] in ENGINE_STEPS and len(step) > 2 and "while" not in step and breaks([*steps[:at], step[:2], *steps[at + 1:]]):
                steps[at], shorter = step[:2], True
    return steps


# ---- all of it

def search(machine, bounds, seed, say):
    """Gives [(violation, its shortest steps)], the inside ones first."""
    began, found, worlds, tell = time.monotonic(), [], {}, say

    def say(text):
        tell(f"{time.monotonic() - began:4.0f} s  {text}")
    with multiprocessing.get_context("fork").Pool(os.cpu_count(), begin, (machine,)) as pool:
        for part in bounds.parts:
            explore(pool, part, found, worlds, say)
        times = 0
        for broken, tried in pool.starmap(meanwhile, [(steps, kind) for steps in DURING for kind in ENGINE_STEPS if kind != "adopt-copy"], chunksize=1):
            found += broken
            times += tried
        say(f"somebody else during an operation: {times} moments")
        wandered = pool.starmap(wander, [(seed, number, bounds.steps) for number in range(bounds.sequences)], chunksize=4)
        for key, broken in wandered:
            found += broken
        say(f"random: {bounds.sequences} sequences of up to {bounds.steps} steps, seed {seed}")
        shortest = {}
        for violation in found:
            known = shortest.get(violation.key())
            if known is None or len(violation.steps) < len(known.steps):
                shortest[violation.key()] = violation
        # By far the most of them say the same in other words. The first few of each rule will do.
        results = list(zip(shortest.values(), pool.map(shorten, shortest.values(), chunksize=1)))
        pool.close()
        pool.join()
    say(f"{len(worlds)} distinct worlds in all, and the broken rules shortened")
    return sorted(results, key=lambda result: (not result[0].inside, result[0].rule, len(result[1] or ())))


def report(name, results):
    """Prints what broke. Gives how many of them the README rules out."""
    broken = 0
    for violation, steps in results:
        if steps is None:
            print(f"{name}: only in the remembered engine, so this search is wrong: {violation.rule}: {violation.text}: {violation.steps}")
            broken += 1
            continue
        broken += violation.inside
        print(f"{name}: {violation.rule} {'broken' if violation.inside else 'outside the promise'}: {violation.text}")
        print("    [" + ",\n     ".join(map(repr, steps)) + "]")
    return broken


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("engine", type=Path, nargs="?")
    parser.add_argument("--build", type=Path, help="a folder for the build, to use again")
    parser.add_argument("--program", help="what an earlier build gave, in place of ENGINE")
    parser.add_argument("--simulator-only", action="store_true")
    parser.add_argument("--long", action="store_true", default=bool(os.environ.get("UPDATE_MODEL_LONG")))
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--steps", type=ast.literal_eval)
    args = parser.parse_args()
    if not (args.engine or args.program or args.simulator_only):
        parser.error("needs ENGINE, --program or --simulator-only")
    with tempfile.TemporaryDirectory() as folder:
        machines = [("simulator", update_machines.Simulator, LONG_SIMULATOR if args.long else SIMULATOR_BOUNDS)]
        if not args.simulator_only:
            program = args.program or update_machines.build(args.engine, args.build or Path(folder) / "build")
            machines.insert(0, ("engine", functools.partial(update_machines.Engine, program), LONG_ENGINE if args.long else ENGINE_BOUNDS))
        broken = 0
        for name, machine, bounds in machines:
            if args.steps:
                with world(machine) as here:
                    broken += report(name, [(violation, args.steps) for violation in run(args.steps, here)])
                continue
            broken += report(name, search(machine, bounds, args.seed, lambda text: print(f"{name}: {text}", flush=True)))
    print(f"{broken} ways to break the promise" if broken else "nothing broke the promise")
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
