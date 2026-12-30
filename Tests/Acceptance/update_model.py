"""What the engine promises about an instance, as a model that steps are checked against.

The rules come from the section "Instance storage" of Tools/Engine/README.md and from
contract.json, and not from the engine's code. The model knows what the steps did: which
folder is which, what a start wrote into it, and what the person chose to discard. From
the engine it takes only answers and files. How it keeps its record is its own matter.

A world has room for two instances, "a" and "b". See STEPS for what can happen there.

P1  No data that a start wrote is deleted, except what the person chose to discard: at a
    confirm the release before, at a going back by hand the release that goes, each as it
    is at that moment. What is written later has to survive.
P2  A command that is refused leaves every name, size and content as it was. A form that
    has to be refused is refused: another key, an older release, no space, a held instance,
    and going back unasked from disks that Android has used.
P3  If an instance's folders are not the ones that the engine left with its manifest,
    `state` says `damaged`, and no command removes anything there.
P4  A start boots one whole release with its own data, or it is refused. After nothing but
    interruptions it is not refused.
P5  An instance's seed, the file `identity` beside the manifest, is written by a start that
    goes ahead and by nothing else. No command changes it or takes it away, except an adopt
    that is told that the instance is a copy, which removes it, and before it takes the
    instance: wherever such an adopt is cut off, a copy that it took has no seed. Android
    never runs in an instance without one.
"""

from dataclasses import dataclass, field
from functools import cached_property
import re

IMAGES = ("boot.img", "init_boot.img", "vendor_boot.img", "super.img",
          "vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")
WRITTEN = ("userdata.img", "metadata.img", "misc.img")  # by what stands in for Android
DATA = WRITTEN + ("frp.img",)
MANIFEST = "instance.manifest"
IDENTITY = "identity"
KEY, OTHER_KEY = "ours", "theirs"
# Words that say nothing by themselves, only where they come again: inodes, whatever an engine
# makes up at random, and what the starts wrote.
LONG = re.compile(r"\b(?:[0-9a-f]{10,}|start-\d+)\b")
NEWEST = 9

# What a step is. All of them are inside the README's promise. "engine" steps can end with the
# number of the change before which the engine is cut off, or with "save" and the number of
# the change before which somebody makes a copy of the manifest. Outside is only what
# update_search.meanwhile does to an instance in the middle of an operation.
STEPS = {
    "start": "engine",       # makes the first release, or starts the current one. Android writes
    "confirm": "engine",     # a start, and update-confirm while it runs. The cut is in the confirm
    "update": "engine",
    "revert": "engine",      # a going back that the person asked for
    "guarded": "engine",     # --revert --if-unstarted
    "adopt": "engine",
    "adopt-copy": "engine",  # an adopt that is told that the instance is a copy of another one
    "stop": "engine",        # a start that ends because somebody asked
    "swap": "person",        # disks-<n> of both instances change places, or the one that is there moves
    "copy": "person",        # an instance is copied over the other one, without vm.lock
    "manifest": "person",    # the manifest alone is copied over the other one's
    "put": "person",         # the copy that "save" made is put back
    "older": "person",       # the instance is one of an engine before layout 2
    "exchange": "person",    # both instance folders change places
    "confirm-swap": "both",      # like "confirm", and `swap` while Android runs, before the confirm
    "confirm-exchange": "both",  # likewise with `exchange`
}

# Forms that have to be refused: the command, and what the answer may be.
REFUSED = {
    "start-key": "start {x} r1 theirs none",
    "update-key": "update {x} {next} theirs",
    "update-older": "update {x} older ours",
    "update-lower": "update {x} lower ours",
    "update-space": "update {x} {next} ours",
    "revert-key": "revert {x} theirs",
    "guarded-key": "guarded {x} theirs {current}",
    "guarded-number": "guarded {x} ours 77",
    "adopt-key": "adopt {x} theirs",
}


def release_tag(index, android="17", patch=None):
    patch = patch or "20%02d-01-05" % (26 + index)
    return f"r{index} {index} {android} {patch} {patch} {patch}"


def release_tags():
    sets = {f"r{index}": release_tag(index) for index in range(1, NEWEST + 1)}
    # A new enough index with an older Android, and an index that is too low.
    sets["older"] = "older 90 16 2020-01-05 2020-01-05 2020-01-05"
    sets["lower"] = "lower 0 17 2099-01-05 2099-01-05 2099-01-05"
    return sets


def make_images(folder):
    """Every image of a release says which one it is."""
    for name, tag in release_tags().items():
        (folder / name).mkdir(parents=True)
        for image in IMAGES:
            (folder / name / image).write_bytes(tag.encode())


@dataclass
class Disks:
    """A snapshot of a disks-<n> folder. Each read of the tree builds a new one."""
    who: int
    files: dict

    @cached_property
    def data(self):
        """What Android wrote, if all four disks are there and agree. Otherwise None."""
        if any(name not in self.files for name in DATA):
            return None
        heads = {self.files[name][1] for name in WRITTEN}
        return heads.pop() if len(heads) == 1 else None

    @cached_property
    def release(self):
        """The release of the images, if they are all there and of one. Otherwise None."""
        heads = {" ".join(self.files.get(name, (0, ""))[1].split(" ")[:6]) or None for name in IMAGES}
        return heads.pop() if len(heads) == 1 else None


@dataclass
class Instance:
    who: int
    disks: dict = field(default_factory=dict)
    files: dict = field(default_factory=dict)
    odd: tuple = ()  # folders with a name that is no release's

    @property
    def manifest(self):
        return self.files.get(MANIFEST, (0, None))[1]


@dataclass
class Record:
    """An instance as the engine left it with this manifest. It goes where the manifest goes."""
    who: int
    disks: dict           # number: who
    live: frozenset       # the numbers that `state` named
    older: bool = False   # a manifest that has no record of folders, by the README


@dataclass
class Book:
    """What the steps so far mean. Folders are known by a number of the model's own."""
    folders: int = 0
    starts: int = 0
    written: dict = field(default_factory=dict)    # who: what a start wrote there
    holds: dict = field(default_factory=dict)      # who: what has to be in the data disks
    record: dict = field(default_factory=dict)     # who (an instance): Record
    saved: dict = field(default_factory=dict)      # "a" or "b": the Record of a saved manifest
    discarded: frozenset = frozenset()             # (who of an instance, what)
    touched: frozenset = frozenset()               # instances that a person changed

    def copy(self):
        return Book(self.folders, self.starts, dict(self.written), dict(self.holds), dict(self.record),
                    dict(self.saved), self.discarded, self.touched)


@dataclass
class Violation:
    rule: str
    inside: bool
    text: str
    steps: list

    def key(self):
        """The same for everything that breaks in the same way."""
        text = re.sub(r" and changed .*", " and changed something", self.text)
        text = re.sub(r"\b[ab]/disks-\d+", "a release", text)
        return self.rule, self.inside, re.sub(r"\d+", "#", text)


def said(state, name):
    found = re.search(rf"(?:^| ){name}=(\S+)", state)
    return found[1] if found else None


class World:
    """Two instances behind an engine or its simulator, and the book about them.

    `machine` runs commands and gives `tree`, a text with a line for each name: path, kind,
    inode, size, and what is in it."""

    def __init__(self, machine):
        self.machine = machine
        self.forget()

    # ---- looking

    def see(self, tree):
        """Reads the tree. A folder that was not there before gets a number of its own."""
        self.tree, self.place, self.saved, names = tree, {}, {}, {}
        for line in tree.splitlines():
            path, kind, inode, size, head = line.split("\t")
            parts = path.split("/")
            if kind == "d":
                who = self.names.get(inode)
                if who is None:
                    self.book.folders += 1
                    who = self.book.folders
                names[inode] = who
                if len(parts) == 1:
                    self.place[path] = Instance(who)
                elif re.fullmatch(r"disks-[1-9]\d*", parts[1]):
                    self.place[parts[0]].disks[int(parts[1][6:])] = Disks(who, {})
                else:
                    self.place[parts[0]].odd += (parts[1],)
            elif len(parts) == 1:
                self.saved[path[0]] = head
            elif len(parts) == 2:
                self.place[parts[0]].files[parts[1]] = (int(size), head)
            elif parts[1].startswith("disks-") and int(parts[1][6:]) in self.place[parts[0]].disks:
                self.place[parts[0]].disks[int(parts[1][6:])].files[parts[2]] = (int(size), head)
        self.names = names

    def state(self, x):
        return self.machine.do(f"state {x}")[0][0]

    def keep(self):
        """All that is needed to go on from here in another process."""
        # A remembered ticket or seed is a hash of a fresh number. The largest
        # visible inode can be older than both, so pass on the counter too.
        counter = None if self.machine.moves else self.machine.next
        return self.tree, self.book, self.names.copy(), tuple(self.steps), counter

    def forget(self):
        """Back to an empty world."""
        self.book, self.names, self.steps, self.found, self.changes = Book(), {}, [], [], 0
        self.during, self.heard = None, []
        self.last_kept, self.last_view = None, None
        self.see(self.machine.restore(""))

    def resume(self, kept):
        tree, book, names, steps, counter = kept
        now = self.machine.restore(tree)
        if self.machine.moves:
            # The same folders under new inodes, in the same order.
            old = [line.split("\t")[2] for line in tree.splitlines() if "\td\t" in line]
            new = [line.split("\t")[2] for line in now.splitlines() if "\td\t" in line]
            names = {inode: names[was] for was, inode in zip(old, new)}
        else:
            self.machine.next = max(self.machine.next, counter)
        self.book, self.names, self.steps, self.found = book.copy(), names, list(steps), []
        # The search tries each possible step from the same snapshot. On a
        # remembered machine the inodes stay put and see() replaces the view
        # on every change. Real folders get new inodes on every restore.
        if self.last_kept is kept:
            self.tree = now
            self.place, self.saved = self.last_view
        else:
            self.see(now)
            if not self.machine.moves:
                self.last_kept, self.last_view = kept, (self.place, self.saved)

    # ---- the rules

    def complain(self, rule, text, inside=True):
        self.found.append(Violation(rule, inside, text, list(self.steps)))

    def mismatch(self, x):
        """Why the folders of `x` are not the ones that belong to its manifest, or None."""
        here = self.place.get(x)
        if here is None:
            return None
        if here.manifest is None:
            return "there is no manifest" if here.disks else None
        record = self.book.record.get(here.who)
        if record is None or record.older and len(record.live) == 1:
            return None
        for number, disks in sorted(here.disks.items()):
            # An empty folder has nothing to lose, and the engine may say nothing about it.
            if record.disks.get(number) != disks.who and (disks.files or number in record.live):
                return f"disks-{number} is another folder"
        for number in sorted(record.live):
            if number not in here.disks:
                return f"disks-{number} is gone"
        if record.older:
            return "nobody can say which of two folders is which"
        if record.who != here.who and here.disks:
            return "the instance is in another folder"
        return None

    def survivors(self, before, x, rewritten=None, inside=True):
        """P1, after an engine worked on `x`."""
        now = {disks.who: disks for place in self.place.values() for disks in place.disks.values()}
        for name, place in before.items():
            for number, disks in place.disks.items():
                data = self.book.written.get(disks.who)
                if data is None or disks.who == rewritten:
                    continue
                if disks.who in now and now[disks.who].data == data:
                    continue
                if disks.data != data or (before[x].who, data) in self.book.discarded:
                    continue  # it went before, or it was given up
                self.complain("P1", f"data of a start in {name}/disks-{number} was deleted", inside)

    def removed(self, before):
        """Names in release folders that are not there any more."""
        def names(places):
            return {(disks.who, name) for place in places.values() for disks in place.disks.values()
                    for name in (*disks.files, ".")}
        return names(before) - names(self.place)

    def leave(self, x):
        """The engine is done with `x`: this is what its manifest is about from now on."""
        here = self.place.get(x)
        if here is None or here.manifest is None:
            return
        state = self.state(x)
        live = {int(said(state, name)) for name in ("current", "previous") if said(state, name)}
        self.book.record[here.who] = Record(here.who, {number: disks.who for number, disks in here.disks.items()},
                                            frozenset(live), self.machine.layout(here.manifest) == 1)

    def key(self):
        """The world up to names: which folder is which, and what is in them. Two worlds with
        the same key behave alike, also if "a" and "b" have changed places."""
        return min(self.told("a", "b"), self.told("b", "a"))

    def told(self, *order):
        label, tags, text, long = {}, set(), {}, {}

        def words(content):
            return LONG.sub(lambda found: long.setdefault(found[0], f"w{len(long)}"), content)
        for x, name in zip(order, "xy"):
            if x in self.place:
                label[self.place[x].who] = name
                for number, disks in self.place[x].disks.items():
                    label[disks.who] = f"{name}{number}"
                    tags.add(disks.release)
        rank = {tag: str(position) for position, tag in enumerate(sorted(tag for tag in tags if tag))}

        def data(value):
            if value and value not in text:
                text[value] = f"d{len(text)}"
            return text.get(value, "")

        def manifest(content):
            return words(self.machine.normal(content, lambda inode: label.get(self.names.get(inode), "gone"), rank))

        def folder(disks):
            if disks.release and disks.data is not None:
                state = f"{rank[disks.release]} {data(disks.data)}"
            else:
                # Being made or being removed. How many files are there makes no difference to
                # what may happen to it, only whether some of each kind are.
                state = "part " + " ".join(str((any(name in disks.files for name in kind), all(name in disks.files for name in kind)))
                                           for kind in (IMAGES, DATA))
            others = sorted(f"{name}={words(content)}" for name, (_, content) in disks.files.items() if name not in IMAGES + DATA)
            holds, written = (data(known.get(disks.who)) for known in (self.book.holds, self.book.written))
            return f"{state} {others} holds {holds} written {written}"
        lines = []
        for x in order:
            place = self.place.get(x)
            if place is None:
                lines.append("nothing")
                continue
            record = self.book.record.get(place.who)
            lines += [
                manifest(place.manifest) if place.manifest is not None else "none",
                *(f"{number} {folder(disks)}" for number, disks in sorted(place.disks.items())),
                " ".join(sorted(re.sub(r"\d+", "#", name) for name in (*place.files, *place.odd))),
                f"{self.mismatch(x)} {place.who in self.book.touched} {sorted(record.live) if record else None}",
                " ".join(sorted(data(what) for who, what in self.book.discarded if who == place.who and what in text)),
            ]
            if x in self.saved:
                record = self.book.saved[x]
                folders = sorted((number, label.get(who, "gone")) for number, who in record.disks.items())
                lines.append(f"saved {manifest(self.saved[x])} {sorted(record.live)} {folders}")
        return "\n".join(lines)

    def look(self):
        """What has to hold of a world at rest."""
        for x in sorted(self.place):
            state, why = self.state(x), self.mismatch(x)
            if why and not state.startswith("state=damaged"):
                self.complain("P3", f"{why}, and state says {state.split(' ')[0]}")
            here = self.place[x]
            if not why and here.who not in self.book.touched and state.startswith("state=damaged"):
                self.complain("P4", f"nobody but the engine touched it, and state says {' '.join(state.split(' ')[:2])}")

    # ---- the steps

    def can_be_older(self, x):
        """An older engine made this instance: it is sound, and it has no update of today's under way."""
        here = self.place.get(x)
        return (here is not None and here.manifest is not None and self.machine.layout(here.manifest) == 2
                and self.state(x).startswith(("state=confirmed", "state=pending")) and here.who in self.book.record
                and set(here.disks) == self.book.record[here.who].live)

    def possible(self, step):
        """Whether the step has what it needs here. When steps before it are left out, it may not."""
        kind, *rest = step
        names = [name for name in rest if name in ("a", "b")]
        both = kind in ("swap", "manifest", "exchange", "confirm-swap", "confirm-exchange")
        if both and len(self.place) < 2 or (both or kind in ("copy", "older")) and names and names[0] not in self.place:
            return False
        if kind == "manifest":
            return self.place[rest[0]].manifest is not None
        if kind in ("swap", "confirm-swap"):
            return any(rest[-1 if kind == "swap" else 1] in place.disks for place in self.place.values())
        if kind == "older":
            return self.can_be_older(rest[0])
        if kind == "put":
            return names[0] in self.place and names[0] in self.saved
        return kind in ("start", "copy", "refuse") or not names or names[0] in self.place

    def step(self, step):
        """Does one step and checks it. Gives the engine's answer, or None for a person's."""
        kind, *rest = step
        self.steps.append(tuple(step))
        if STEPS[kind] == "person":
            getattr(self, "do_" + kind)(*rest)
            self.see(self.machine.tree())
            answer = None
        else:
            answer = self.engine(kind, *rest)
        self.look()
        return answer

    def engine(self, kind, x, *rest):
        between = None
        if kind == "confirm-swap":
            between, *rest = (lambda number: lambda: self.do_swap(number))(rest[0]), *rest[1:]
        elif kind == "confirm-exchange":
            between = self.do_exchange
        if rest and rest[0] == "save":
            return self.saving(kind, x, rest[1])
        cut = rest[0] if rest else None
        state = self.state(x) if x in self.place else "state=none"
        current = said(state, "current")
        if kind in ("start", "stop", "confirm", "confirm-swap", "confirm-exchange"):
            answer = self.start(x, cut if kind == "start" else None)
            if not answer.startswith("ok"):
                return answer
            if kind == "stop":
                self.command(x, "asked", None)
            if kind.startswith("confirm"):
                running = x
                if between:
                    who = self.place[x].who
                    between()
                    self.see(self.machine.tree())
                    running = next(name for name, place in self.place.items() if place.who == who)
                answer = self.confirm(running, answer.split(" ")[1], cut)
            self.machine.do("stop")
            return answer
        if kind == "update":
            return self.command(x, f"update {x} {self.next(x)} {KEY}", cut)
        if kind == "revert":
            return self.command(x, f"revert {x} {KEY}", cut, gives_up=current)
        if kind == "guarded":
            used = current and self.book.written.get(self.place[x].disks[int(current)].who)
            answer = self.command(x, f"guarded {x} {KEY} {current or 1}", cut)
            if used and not answer.startswith("refused"):
                self.complain("P2", "a return that nobody asked for was not refused although Android ran from the disks")
            return answer
        self.touch(x)  # a person says that this is their instance as it is
        return self.command(x, f"adopt {x} {KEY}" + (" copy" if kind == "adopt-copy" else ""), cut)

    def saving(self, kind, x, at):
        """An operation of which somebody saves the manifest on the way. That changes nothing in
        the instance, so the operation is as good as without.

        The copy is of the manifest as it is at that moment. A manifest belongs to the folders
        that it names, and those need not be the ones in the instance after the operation: a
        copy of an instance has the manifest of the original until `adopt`, an instance whose
        folders were moved has the manifest of the old ones, and an update adds a folder that
        the manifest from before it did not name. If the manifest is still the one from before
        the operation, the copy keeps the record that the manifest had then."""
        before = self.place.get(x)
        was = before.manifest if before else None
        own = self.book.record.get(before.who) if before else None
        self.during = kind, at, [f"save {x}", f"state {x}"], True
        answer = self.engine(kind, x)
        if len(self.heard) == 2 and self.heard[0][0] == "ok" and x in self.place:
            state, here = self.heard[1][0], self.place[x]
            live = frozenset(int(said(state, name)) for name in ("current", "previous") if said(state, name))
            if own is not None and self.saved[x] == was:
                self.book.saved[x] = own
            else:
                self.book.saved[x] = Record(here.who, {number: disks.who for number, disks in here.disks.items()}, live,
                                            self.machine.layout(self.saved[x]) == 1)
        self.during, self.heard = None, []
        return answer

    def next(self, x):
        """The release after the newest that is there."""
        here = self.place.get(x)
        tags = [disks.release for disks in here.disks.values()] if here else []
        newest = max([int(tag.split(" ")[1]) for tag in tags if tag], default=0)
        return f"r{min(newest + 1, NEWEST)}"

    def command(self, x, command, cut, gives_up=None):
        """One command of the engine on `x`, with everything that has to hold of it.
        `gives_up` is the number of the release that the person discards by asking."""
        before, tree, why = self.place, self.tree, self.mismatch(x)
        who = before[x].who if x in before else None
        discarded = self.book.discarded
        disks = before[x].disks.get(int(gives_up)) if gives_up and x in before else None
        # What a person gives up is the release that they know, and not one that took its place.
        if disks and not why and disks.who in self.book.written:
            self.book.discarded |= {(who, self.book.written[disks.who])}
        source = before[x].disks.get(int(said(self.state(x), "current") or 0)) if x in before else None
        # What somebody else does in the middle of it. A confirm comes after a start, which is not meant.
        during, self.during = (self.during, None) if self.during and self.during[0] == command.split(" ")[0] else (None, self.during)
        replies, self.changes = self.machine.do(command, cut, during and during[1:3])
        self.heard = replies[1:]
        answer, inside = replies[0], during is None or during[3]
        self.see(self.machine.tree())
        if answer.startswith("refused"):
            self.book.discarded = discarded
            if self.tree != tree:
                self.complain("P2", f"{command.split(' ')[0]} was refused ({answer[8:]}) and changed {self.difference(tree)}", inside)
                old, new = (place[x].manifest if x in place else None for place in (before, self.place))
                if old and new and self.machine.layout(old) != self.machine.layout(new):
                    self.complain("P2", f"{command.split(' ')[0]} was refused ({answer[8:]}) and wrote a manifest of layout "
                                        f"{self.machine.layout(old)} as layout {self.machine.layout(new)}", inside)
        self.seeded(before, x, command, answer, inside)
        if x in before:
            # What a start writes takes the place of what was in its own disks.
            started = command.startswith("start ") and answer.startswith("ok ")
            rewritten = self.booted(before, x, answer).who if started else None
            self.survivors(before, x, rewritten, inside)
            if why and inside:
                gone = self.removed(before)
                if gone:
                    self.complain("P3", f"{why}, and {command.split(' ')[0]} removed files", inside)
        self.hold(x, source)
        was, now = before.get(x), self.place.get(x)
        if now and (was is None or was.manifest != now.manifest or not why and was.disks.keys() != now.disks.keys()):
            self.leave(x)
        return answer

    def seed(self, place, x):
        """What is in the seed's file of `x`, or None."""
        return place[x].files.get(IDENTITY, (0, None))[1] if x in place else None

    def seeded(self, before, x, command, answer, inside):
        """P5, after an engine worked on `x`."""
        was, now = self.seed(before, x), self.seed(self.place, x)
        kind, copy = command.split(" ")[0], command.endswith(" copy")
        if was is not None and now != was and not (kind == "adopt" and copy and now is None):
            self.complain("P5", f"{kind} {'removed' if now is None else 'changed'} the instance's seed", inside)
        elif was is None and now is not None and kind != "start":
            self.complain("P5", f"{kind} wrote a seed, which only a start does", inside)
        if kind == "start" and answer.startswith("ok ") and now is None:
            self.complain("P5", "Android runs in an instance without a seed", inside)
        if kind == "adopt" and copy and now is not None:
            manifests = [place[x].manifest if x in place else None for place in (before, self.place)]
            if answer.startswith("ok") or manifests[0] != manifests[1]:
                self.complain("P5", "an adopt of a copy took it and left it the seed of the original", inside)

    def booted(self, before, x, answer):
        """The folder that Android runs from, also if somebody moved it during the start."""
        number = int(answer.split(" ")[1])
        return self.place[x].disks.get(number) or before[x].disks[number]

    def hold(self, x, source):
        """A new folder in `x` gets the data of the release that was current, if there was one."""
        for disks in self.place[x].disks.values() if x in self.place else ():
            if disks.who not in self.book.holds:
                self.book.holds[disks.who] = self.book.holds.get(source.who, "") if source else ""

    def start(self, x, cut):
        self.book.starts += 1
        data = f"start-{self.book.starts}"
        before, touched = self.place, x in self.place and self.place[x].who in self.book.touched
        why = self.mismatch(x)
        answer = self.command(x, f"start {x} r1 {KEY} {data}", cut)
        if answer.startswith("refused") and not touched and not why and not self.heard:
            self.complain("P4", f"nobody but the engine touched it, and a start answers {answer[8:]}")
        if not answer.startswith("ok"):
            return answer
        _, number, found = answer.split(" ", 2)
        release, *disks = found.split("|")
        folder = self.booted(before, x, answer)
        if len(set(disks)) != 1:
            self.complain("P4", "a start found data disks of different starts")
        elif disks[0] != self.book.holds[folder.who]:
            self.complain("P4", "a start found data that is not its release's")
        if folder.release is None or folder.release.split(" ")[0] != release:
            self.complain("P4", "a start found images of two releases")
        if why:
            self.complain("P3", f"{why}, and a start went ahead")
        self.book.written[folder.who] = self.book.holds[folder.who] = data
        return answer

    def confirm(self, x, number, cut):
        state = self.state(x)
        return self.command(x, f"confirm {number}", cut, gives_up=said(state, "previous"))

    def difference(self, tree):
        def lines(text):
            return {line.split("\t")[0]: line for line in text.splitlines()}
        old, new = lines(tree), lines(self.tree)
        names = {name[2:] for name in old.keys() | new.keys() if old.get(name) != new.get(name)}
        return " and ".join(sorted({"release folders" if name.startswith("disks-") else "the instance's folder" if not name else
                                    name if name in (MANIFEST, "vm.lock") else "other files" for name in names}))

    # ---- what a person does

    def touch(self, *names):
        self.book.touched |= {self.place[name].who for name in names if name in self.place}

    def do_swap(self, number):
        self.touch("a", "b")
        self.machine.swap(f"a/disks-{number}", f"b/disks-{number}")

    def do_exchange(self):
        self.machine.swap("a", "b")
        self.machine.swap("a." + MANIFEST, "b." + MANIFEST)
        self.book.saved = {{"a": "b", "b": "a"}[x]: record for x, record in self.book.saved.items()}

    def do_put(self, x):
        self.machine.copy_file(f"{x}.{MANIFEST}", f"{x}/{MANIFEST}")
        self.book.record[self.place[x].who] = self.book.saved[x]
        self.touch(x)

    def do_copy(self, x, y):
        """Copies have the same data and are other folders. So they are data that a start wrote too."""
        old, book = self.place[x], self.book
        self.machine.copy(x, y)
        self.see(self.machine.tree())
        new = self.place[y]
        for number, disks in old.disks.items():
            for known in (book.written, book.holds):
                if disks.who in known:
                    known[new.disks[number].who] = known[disks.who]
        if old.who in book.record:
            book.record[new.who] = book.record[old.who]
        self.touch(y)

    def do_manifest(self, x, y):
        self.machine.copy_file(f"{x}/{MANIFEST}", f"{y}/{MANIFEST}")
        source, target = self.place[x].who, self.place[y].who
        self.book.record.pop(target, None)
        if source in self.book.record:
            self.book.record[target] = self.book.record[source]
        self.touch(y)

    def do_older(self, x):
        here = self.place[x]
        self.machine.older(x)
        self.book.record[here.who] = Record(here.who, dict(self.book.record[here.who].disks),
                                            self.book.record[here.who].live, True)
        self.touch(x)
