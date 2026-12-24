#!/usr/bin/env python3
"""Crash model of the proposed image swap for an Emulatte instance.

It is a model, not the engine. It replays the proposed order of file
operations on a small in-memory file system, stops at every operation, and
checks what a restart finds.

What a crash can do here:
  * Names (create, rename, remove) reach the disk in order. A crash keeps the
    ones a folder sync has confirmed, plus any prefix of the later ones.
  * The contents of a file that was never synced are lost. It reads as GARBAGE.
  * A full disk makes any operation that needs space fail.
  * A crash can also hit the recovery that follows a crash (two levels).

What must hold after every restart:
  * The manifest is readable and names a complete system folder whose files
    all come from one release.
  * Data that the new system has written to is never started under the old
    system.
  * While going back is still offered, the untouched copies of all four data
    disks are there.

Run it: python3 -I swap_model.py
It prints one line per scenario and exits 0 when no case fails. The last line
counts what the same crashes do to today's layout when each file is renamed
into place.

python3 -I swap_model.py --mistakes runs three deliberate mistakes in the
order of operations and exits 0 only if the checks catch each of them.
"""

import copy

SYSTEM = ["boot.img", "init_boot.img", "vendor_boot.img", "vbmeta.img",
          "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img", "super.img"]
DATA = ["userdata.img", "metadata.img", "misc.img", "frp.img"]
MANIFEST = "instance.manifest"
GARBAGE = "GARBAGE"
# Deliberate mistakes, to show the checks catch them (--mistakes).
MISTAKES = set()


class Crash(Exception):
    pass


class Full(OSError):
    pass


class Disk:
    """Files are path -> [value, synced]. Folders are a set of paths."""

    def __init__(self):
        self.files, self.dirs = {}, {""}
        self.durable = None      # (files, dirs) at the last folder sync
        self.pending = []        # name operations since then
        self.count = 0
        self.crash_at = None     # stop before this operation
        self.full_at = None      # this operation finds the disk full
        self.commit()

    # Bookkeeping
    def commit(self):
        self.durable = (copy.deepcopy(self.files), set(self.dirs))
        self.pending = []

    def step(self, needs_space=False):
        if self.crash_at is not None and self.count == self.crash_at:
            raise Crash()
        if needs_space and self.full_at is not None and self.count == self.full_at:
            self.count += 1
            raise Full("no space")
        self.count += 1

    def log(self, op):
        self.pending.append(op)
        op(self.files, self.dirs)

    # Operations the engine uses
    def mkdir(self, path):
        self.step(needs_space=True)
        self.log(lambda f, d: d.add(path))

    def write(self, path, value):
        """A new file. Its contents are not safe until fsync."""
        self.step(needs_space=True)
        cell = [value, False]
        self.log(lambda f, d: f.__setitem__(path, cell))

    def fsync(self, path):
        self.step()
        self.files[path][1] = True

    def sync_dir(self):
        self.step()
        self.commit()

    def rename(self, old, new):
        self.step()

        def op(f, d):
            if old in d:
                for store in (f, d):
                    moved = [p for p in list(store) if p == old or p.startswith(old + "/")]
                    for p in moved:
                        target = new + p[len(old):]
                        if store is f:
                            f[target] = f.pop(p)
                        else:
                            d.discard(p)
                            d.add(target)
            elif old in f:
                f[new] = f.pop(old)
        self.log(op)

    def remove(self, path):
        self.step()

        def op(f, d):
            for p in [p for p in list(f) if p == path or p.startswith(path + "/")]:
                del f[p]
            for p in [p for p in list(d) if p == path or p.startswith(path + "/")]:
                d.discard(p)
        self.log(op)

    def overwrite(self, path, value):
        """A guest write into a disk that exists. The old blocks stay until it lands."""
        self.step()
        self.log(lambda f, d: f.__setitem__(path, [value, True]) if path in f else None)

    def read(self, path):
        return self.files[path][0] if path in self.files else None

    def children(self, folder=""):
        prefix = folder + "/" if folder else ""
        names = {p[len(prefix):].split("/")[0] for p in list(self.files) + list(self.dirs)
                 if p.startswith(prefix) and p != folder}
        return sorted(n for n in names if n)

    def after_crash(self, kept):
        """The disk a restart finds if `kept` of the pending name operations survived."""
        files, dirs = copy.deepcopy(self.durable[0]), set(self.durable[1])
        for op in self.pending[:kept]:
            op(files, dirs)
        disk = Disk()
        disk.files = {p: [v if synced else GARBAGE, True] for p, (v, synced) in files.items()}
        disk.dirs = dirs
        disk.commit()
        return disk


# The proposed engine side ---------------------------------------------------

def read_manifest(disk):
    text = disk.read(MANIFEST)
    if text is None or text == GARBAGE:
        raise AssertionError("the manifest is missing or unreadable")
    return dict(item.split("=") for item in text.split())


def write_manifest(disk, **fields):
    """Whole or not at all: a synced temporary file, one rename, a folder sync."""
    text = " ".join(f"{k}={v}" for k, v in sorted(fields.items()))
    disk.remove("." + MANIFEST)
    disk.write("." + MANIFEST, text)
    if "unsynced manifest" not in MISTAKES:
        disk.fsync("." + MANIFEST)
    disk.rename("." + MANIFEST, MANIFEST)
    disk.sync_dir()


def recover(disk):
    """Runs first in every engine start, whatever the mode."""
    m = read_manifest(disk)
    if m["state"] == "reverting":
        finish_revert(disk, m)
        m = read_manifest(disk)
    named = {m["current"], m.get("previous"), m.get("undo")}
    for name in disk.children():
        if name.startswith((".emulatte-update", "system-", "undo-", "." + MANIFEST)) and name not in named:
            disk.remove(name)
    disk.sync_dir()
    return m


def update(disk, release):
    m = recover(disk)
    if m["state"] != "confirmed":
        raise RuntimeError("an update is already waiting")
    stage = ".emulatte-update-1"
    try:
        # 1. Stage and sync the new system. Nothing names it yet.
        disk.mkdir(stage)
        disk.mkdir(stage + "/system")
        for name in SYSTEM:
            disk.write(f"{stage}/system/{name}", f"{release}:{name}")
            disk.fsync(f"{stage}/system/{name}")
        # 2. Verify the staged bytes, as a first start would (not modelled).
        # 3. Keep untouched copies of the four data disks.
        disk.mkdir(stage + "/undo")
        for name in DATA:
            disk.write(f"{stage}/undo/{name}", disk.read(name))
            if "unsynced undo copies" not in MISTAKES:
                disk.fsync(f"{stage}/undo/{name}")
        disk.sync_dir()
        # 4. Give both folders their names. Still nothing names them.
        disk.rename(stage + "/system", f"system-{release}")
        disk.rename(stage + "/undo", f"undo-{release}")
        disk.sync_dir()
        # 5. The one step that changes what starts.
        write_manifest(disk, current=f"system-{release}", previous=m["current"],
                       undo=f"undo-{release}", state="pending", attempts=0)
    except Full:
        recover(disk)
        return False
    disk.remove(stage)
    disk.sync_dir()
    return True


def boot(disk):
    """Returns the release that ran. It writes to the data disks."""
    m = recover(disk)
    if m["state"] == "pending":
        fields = dict(m, attempts=int(m["attempts"]) + 1)
        write_manifest(disk, **fields)
    release = m["current"][len("system-"):]
    for name in DATA:
        disk.overwrite(name, f"written-by-{release}")
    return release


def confirm(disk):
    m = recover(disk)
    if m["state"] != "pending":
        return
    write_manifest(disk, current=m["current"], state="confirmed")
    # The rollback indexes go up here, after the manifest (not modelled).
    recover(disk)


def revert(disk):
    m = recover(disk)
    if m["state"] != "pending":
        return
    if "old system before old data" in MISTAKES:
        write_manifest(disk, current=m["previous"], state="confirmed")
        for name in DATA:
            disk.rename(f"{m['undo']}/{name}", name)
        disk.sync_dir()
        return
    write_manifest(disk, **dict(m, state="reverting"))
    finish_revert(disk, read_manifest(disk))


def finish_revert(disk, m):
    """Safe to run again after a crash: a copy that is gone was already put back."""
    for name in DATA:
        if disk.read(f"{m['undo']}/{name}") is not None:
            disk.rename(f"{m['undo']}/{name}", name)
    disk.sync_dir()
    write_manifest(disk, current=m["previous"], state="confirmed")


# What must hold --------------------------------------------------------------

def check(disk, old, new):
    m = read_manifest(disk)
    assert m["state"] in ("confirmed", "pending"), f"left in state {m['state']}"
    release = m["current"][len("system-"):]
    for name in SYSTEM:
        value = disk.read(f"{m['current']}/{name}")
        assert value == f"{release}:{name}", f"{m['current']}/{name} holds {value}"
    data = [disk.read(name) for name in DATA]
    assert None not in data and GARBAGE not in data, f"data disks {data}"
    if release == old:
        assert f"written-by-{new}" not in data, f"old system over data the new one wrote: {data}"
    if m["state"] == "pending":
        for name in DATA:
            value = disk.read(f"{m['undo']}/{name}")
            assert value == f"written-by-{old}", f"undo copy of {name} holds {value}"
        for name in SYSTEM:
            assert disk.read(f"{m['previous']}/{name}") == f"{old}:{name}", "the old system is incomplete"
    stray = [n for n in disk.children()
             if n.startswith((".emulatte", "system-", "undo-")) and n not in {m["current"], m.get("previous"), m.get("undo")}]
    return release, stray


def fresh(old):
    disk = Disk()
    disk.mkdir(f"system-{old}")
    for name in SYSTEM:
        disk.write(f"system-{old}/{name}", f"{old}:{name}")
        disk.fsync(f"system-{old}/{name}")
    for name in DATA:
        disk.write(name, f"written-by-{old}")
        disk.fsync(name)
    write_manifest(disk, current=f"system-{old}", state="confirmed")
    disk.count = 0
    return disk


def run(actions, disk):
    """A full disk ends the action that met it. The engine reports it and exits."""
    for action in actions:
        try:
            action(disk)
        except Full:
            pass


def explore(name, actions, old="r1", new="r2"):
    """Crash before every operation, keep every prefix of unsynced names, then
    crash once more inside the recovery. Also fill the disk at every operation."""
    total = len_of(actions, old)
    cases = failures = 0
    for at in range(total + 1):
        disk = fresh(old)
        disk.crash_at = at
        try:
            run(actions, disk)
        except Crash:
            pass
        for kept in range(len(disk.pending) + 1):
            found = disk.after_crash(kept)
            # A second crash, anywhere in the recovery.
            probe = copy.deepcopy(found)
            try:
                recover(probe)
            except AssertionError as problem:
                cases += 1
                failures += 1
                if failures <= 5:
                    print(f"  FAIL {name}: crash before op {at}, kept {kept}: {problem}")
                continue
            for again in range(probe.count + 1):
                second = copy.deepcopy(found)
                second.crash_at = again
                try:
                    recover(second)
                except Crash:
                    pass
                for kept2 in range(len(second.pending) + 1):
                    final = second.after_crash(kept2)
                    cases += 1
                    try:
                        recover(final)
                        check(final, old, new)
                        boot(final)
                        check(final, old, new)
                    except AssertionError as problem:
                        failures += 1
                        if failures <= 5:
                            print(f"  FAIL {name}: crash before op {at}, kept {kept}, again {again}/{kept2}: {problem}")
    full = 0
    for at in range(total):
        disk = fresh(old)
        disk.full_at = at
        try:
            run(actions, disk)
            recover(disk)
            check(disk, old, new)
            full += 1
        except (AssertionError, Full) as problem:
            failures += 1
            if failures <= 5:
                print(f"  FAIL {name}: full disk at op {at}: {problem!r}")
    print(f"{name:34} {total:3} operations, {cases:5} crash cases, {full:3} full-disk cases, {failures} failures")
    return failures


def len_of(actions, old):
    disk = fresh(old)
    run(actions, disk)
    return disk.count


# Today's layout, replaced file by file, for comparison ----------------------

def naive(old="r1", new="r2"):
    """super.img and vbmeta.img beside the data disks, the rest in Images/,
    each renamed into place. No record says an update is under way."""
    places = {n: (n if n in ("super.img", "vbmeta.img") else f"Images/{n}") for n in SYSTEM}

    def build():
        disk = Disk()
        disk.mkdir("Images")
        disk.mkdir("stage")
        for name, place in places.items():
            disk.write(place, f"{old}:{name}")
            disk.fsync(place)
            disk.write(f"stage/{name}", f"{new}:{name}")
            disk.fsync(f"stage/{name}")
        disk.sync_dir()
        disk.count = 0
        return disk

    def swap(disk):
        for name, place in places.items():
            disk.rename(f"stage/{name}", place)
        disk.sync_dir()

    total = len(places) + 1
    cases = mixed = 0
    for at in range(total + 1):
        disk = build()
        disk.crash_at = at
        try:
            swap(disk)
        except Crash:
            pass
        for kept in range(len(disk.pending) + 1):
            found = disk.after_crash(kept)
            cases += 1
            releases = {found.read(place).split(":")[0] for place in places.values()}
            mixed += len(releases) > 1
    print(f"{'each file renamed into place':34} {total:3} operations, {cases:5} crash cases, {mixed} leave a mix of two releases")
    return mixed


if __name__ == "__main__":
    scenarios = {
        "update": [lambda d: update(d, "r2")],
        "update, first boot": [lambda d: update(d, "r2"), boot],
        "update, first boot, confirm": [lambda d: update(d, "r2"), boot, confirm],
        "update, first boot, go back": [lambda d: update(d, "r2"), boot, revert],
        "update, go back before a boot": [lambda d: update(d, "r2"), revert],
        "update, two boots, go back, boot": [lambda d: update(d, "r2"), boot, boot, revert, boot],
    }
    import sys
    if "--mistakes" in sys.argv:
        # Each deliberate mistake must make at least one case fail.
        missed = 0
        for mistake in ("unsynced manifest", "unsynced undo copies", "old system before old data"):
            MISTAKES.clear()
            MISTAKES.add(mistake)
            print(f"with the mistake '{mistake}':")
            found = sum(explore(name, actions) for name, actions in scenarios.items())
            missed += found == 0
        raise SystemExit(1 if missed else 0)
    bad = sum(explore(name, actions) for name, actions in scenarios.items())
    naive()
    raise SystemExit(1 if bad else 0)
