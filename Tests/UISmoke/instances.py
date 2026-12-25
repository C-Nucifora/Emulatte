"""The engine's half of "Instances and updates", as files in a folder.

No Android runs. The layout, the state line, the exit codes and the answers to
update-confirm follow the engine's protocol, so the app's half can be walked
without a real engine. The images are the made-up ones of Tests/Fixtures.

An image set says how it behaves in init_boot.img, as words such as
"behaviour=refuse". The words are:

boots    starts, is unlocked and answers image.info (the default)
locked   finishes booting and waits at the lock screen, so its service is silent
hang     starts init and gets no further
refuse   fails verification when it starts, with exit 78
unsigned fails verification in update, with exit 78
crash    Android runs and the engine ends with exit 70
wipe     Android asks to erase its data
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import struct

SYSTEM = ("boot.img", "init_boot.img", "vendor_boot.img", "super.img", "vbmeta.img",
          "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")
DATA = ("userdata.img", "metadata.img", "misc.img", "frp.img")
MANIFEST = "instance.manifest"
# What Tests/Fixtures/image_fixture.py puts in every facts file.
PATCH = dict(system="2026-12-05", vendor="2026-12-05", boot="2026-11-05")
# The start of a data disk that the simulated update carries over.
HEAD = 4096


class Refusal(Exception):
    """An exit code with the last line that the engine prints for it."""

    def __init__(self, code, subject, word=None, reason="simulated"):
        self.code = code
        self.line = "error: " + ": ".join(part for part in (subject, word, reason) if part)
        super().__init__(self.line)


def facts(folder):
    """What a set of made-up images says about itself."""
    head = (folder / "vbmeta.img").read_bytes()[:120]
    index = struct.unpack_from(">Q", head, 112)[0] if head[:4] == b"AVB0" and len(head) == 120 else 0
    text = (folder / "init_boot.img").read_bytes()[:4096].decode(errors="replace")
    words = dict(word.split("=", 1) for word in text.split() if "=" in word)
    return dict(
        rollback=index, behaviour=words.get("behaviour", "boots"), android=words.get("android", "17"),
        patch=dict(PATCH, **{name: words[name] for name in PATCH if name in words}),
        fingerprint="emulatte/aosp_player_cf_arm64/player_arm64:17/TEST/%d:user/release-keys" % index)


def digest(key):
    return hashlib.sha256(Path(key).read_bytes()).hexdigest()


def disks(instance, number):
    return instance / ("disks-%d" % number)


def started(folder, attempts):
    """A recorded attempt counts even if the engine stopped before writing its marker."""
    if attempts != 0:
        return True
    try:
        (folder / "started").lstat()
    except FileNotFoundError:
        return False
    except OSError:
        # If the marker cannot be checked, keep both releases.
        pass
    return True


def read(instance, *, guarded=False):
    """The state word, the manifest if it is readable, and the reason for damage."""
    if (instance / "disks.manifest").exists() or (instance / "userdata.img").exists():
        return "old-layout", None, None
    folders = {path.name for path in instance.glob("disks-*")}
    path = instance / MANIFEST
    if not path.exists():
        return ("damaged", None, "no-manifest") if folders else ("none", None, None)
    try:
        manifest = json.loads(path.read_text())
        current, previous = manifest["current"], manifest["previous"]
        size = manifest["data_size"]
    except (ValueError, KeyError, TypeError):
        return "damaged", None, "manifest"
    if manifest.get("layout") != 1:
        return "new-layout", None, None
    named = [number for number in (current, previous) if number]
    dropping = manifest.get("dropping")
    if dropping is not None:
        numbers = named + [dropping]
        if (not current or type(manifest.get("next")) is not int
                or any(type(n) is not int or not 0 < n < manifest["next"] for n in numbers)
                or len(set(numbers)) != len(numbers)):
            return "damaged", None, "manifest"
    for number in named:
        folder = disks(instance, number)
        if not all((folder / name).is_file() for name in SYSTEM + DATA):
            return "damaged", None, "disks"
        if (folder / "userdata.img").stat().st_size != size:
            return "damaged", None, "disks"
        if guarded or dropping is not None:
            # The other simulated data disks have a fixed size.
            if folder.is_symlink() or any((folder / name).is_symlink() for name in SYSTEM + DATA):
                return "damaged", None, "disks"
            if any((folder / name).stat().st_size != 1 << 20 for name in DATA if name != "userdata.img"):
                return "damaged", None, "disks"
    # During cleanup the retired folder can still exist. The manifest names
    # exactly which one may go away while a reader is inspecting the others.
    if dropping is not None:
        retired = disks(instance, dropping)
        try:
            if not stat.S_ISDIR(retired.lstat().st_mode):
                return "damaged", None, "unknown-disks"
        except FileNotFoundError:
            pass
        folders.discard(retired.name)
    if folders != {"disks-%d" % number for number in named}:
        return "damaged", None, "unknown-disks"
    if current is None:
        return "none", manifest, None
    return ("pending" if previous else "confirmed"), manifest, None


def state_line(instance):
    """A reader takes no lock. Discard its answer if the disks changed underneath it."""
    def snapshot():
        try:
            return (instance / MANIFEST).read_bytes()
        except FileNotFoundError:
            return None

    before = snapshot()
    while True:
        try:
            line = describe(instance)
        except FileNotFoundError:
            # A disk can disappear between checking its name and reading it.
            line = "state=damaged reason=disks"
        after = snapshot()
        if before == after:
            return line
        before = after


def describe(instance):
    kind, manifest, reason = read(instance, guarded=True)
    clone = os.environ.get("SMOKE_CLONE", "yes")
    if kind == "none":
        return "state=none clone=" + clone
    if manifest is None:
        return "state=" + kind + (" reason=" + reason if reason else "")
    current, previous = manifest["current"], manifest["previous"]
    labels = manifest["labels"]
    fields = ["state=" + kind]
    if previous:
        fields.append("attempts=%d" % manifest["attempts"])
        used = started(disks(instance, current), manifest["attempts"])
        fields.append("started=" + ("yes" if used else "no"))
    fields += ["current=%d" % current, "label=" + labels[str(current)], "vbmeta=" + "5b" * 32]
    release = facts(disks(instance, current))
    if manifest["boot"] == "green":
        fields += ["android=" + release["android"]]
        fields += ["patch-%s=%s" % item for item in release["patch"].items()]
    if previous:
        fields += ["previous=%d" % previous, "previous-label=" + labels[str(previous)],
                   "previous-vbmeta=" + "77" * 32]
    if manifest["boot"] == "green":
        fields += ["rollback=%d" % manifest["rollback"], "boot=green", "key=" + manifest["key"]]
    else:
        fields.append("boot=orange")
    fields += ["data-size=%d" % manifest["data_size"], "clone=" + clone]
    return " ".join(fields)


def save(instance, manifest):
    """One rename, so a crash leaves the old state or the new one."""
    partial = instance / (MANIFEST + ".partial")
    partial.write_text(json.dumps(manifest))
    os.replace(partial, instance / MANIFEST)


def reserve(instance, manifest):
    """Even a rejected copy uses up its number. A revert never gives it back."""
    number = manifest["next"]
    manifest["next"] += 1
    save(instance, manifest)
    return number


def check_folder(instance):
    """A folder that is not the caller's with mode 0700 is exit 1."""
    try:
        info = instance.stat()
    except OSError:
        raise SystemExit(1)
    if info.st_uid != os.getuid() or info.st_mode & 0o777 != 0o700:
        raise SystemExit(1)


def lock(instance):
    """Held for as long as the returned file stays open."""
    held = open(instance / "vm.lock", "a")
    try:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        held.close()
        raise Refusal(81, "instance", "busy", "an engine or an update holds vm.lock")
    return held


def unusable(kind):
    if kind in ("old-layout", "new-layout", "damaged"):
        raise Refusal(81, "instance", kind)


def copy_system(images, folder):
    for name in SYSTEM:
        if not (images / name).is_file():
            raise Refusal(78, "verified boot: " + name.removesuffix(".img"), "missing")
    if facts(images)["behaviour"] == "unsigned":
        raise Refusal(78, "verified boot: vbmeta", "signature")
    folder.mkdir()
    for name in SYSTEM:
        shutil.copyfile(images / name, folder / name)


def data_disk(path, size, head=b""):
    """Sparse, like the real ones. Only the first block holds anything."""
    with open(path, "wb") as disk:
        disk.write(head)
        disk.truncate(size)


def key_matches(instance, manifest, key):
    made = manifest["key"] if manifest["boot"] == "green" else None
    now = digest(key) if key else None
    if made != now:
        raise Refusal(79, str(instance), None, "another key or boot state than the instance's")


def start(instance, images, key, label, size_gib, minimum=0):
    """What `cuttlefish` does before Android runs. Returns the lock, the facts of
    the release that starts and whether an update waits."""
    held = lock(instance)
    try:
        return (held, *prepare(instance, images, key, label, size_gib, minimum))
    except BaseException:
        held.close()
        raise


def prepare(instance, images, key, label, size_gib, minimum):
    kind, manifest, _ = read(instance)
    unusable(kind)
    if kind == "none":
        if manifest is None:
            manifest = dict(layout=1, current=None, previous=None, next=1, data_size=0)
        number = reserve(instance, manifest)
        partial = instance / ("disks-%d.partial" % number)
        shutil.rmtree(partial, ignore_errors=True)
        copy_system(images, partial)
        release = facts(partial)
        if release["rollback"] < minimum:
            shutil.rmtree(partial)
            raise Refusal(78, "verified boot: vbmeta", "rollback")
        if release["behaviour"] == "refuse":
            shutil.rmtree(partial)
            raise Refusal(78, "verified boot: vbmeta", "hash")
        size = size_gib << 30
        for name in DATA:
            data_disk(partial / name, size if name == "userdata.img" else 1 << 20)
        manifest.update(current=number, attempts=0, labels={str(number): label or "-"},
                        boot="green" if key else "orange", key=digest(key) if key else None,
                        rollback=release["rollback"], data_size=size)
        # The manifest names the folder before the folder has its name.
        save(instance, manifest)
        os.replace(partial, disks(instance, number))
    key_matches(instance, manifest, key)
    clear_retired(instance, manifest)
    folder = disks(instance, manifest["current"])
    release = facts(folder)
    if release["rollback"] < minimum:
        raise Refusal(78, "verified boot: vbmeta", "rollback")
    if release["behaviour"] == "refuse":
        raise Refusal(78, "verified boot: vbmeta", "hash")
    pending = bool(manifest["previous"])
    if pending:
        # After every check, right before Android runs.
        manifest["attempts"] += 1
        save(instance, manifest)
    (folder / "started").touch()
    if release["behaviour"] == "crash":
        raise Refusal(70, "vcpu", None, "a virtual CPU stopped")
    if release["behaviour"] == "wipe":
        if pending:
            raise Refusal(82, "android", "wipe", "Android asked to erase its data")
        raise Refusal(76, "android", None, "Android asked for a factory reset")
    # Android notes on its data disk which release last opened it.
    with open(folder / "userdata.img", "r+b") as disk:
        disk.write(("opened by %s\n" % manifest["labels"][str(manifest["current"])]).encode().ljust(64))
    return release, pending


def asked_to_stop(instance):
    """A stop that somebody asked for is not a failed start."""
    kind, manifest, _ = read(instance)
    if kind == "pending" and manifest["attempts"] > 0:
        manifest["attempts"] -= 1
        save(instance, manifest)


def clear_retired(instance, manifest):
    """Finish an interrupted removal before another change can replace its marker."""
    if (number := manifest.get("dropping")) is None:
        return
    folder = disks(instance, number)
    try:
        entries = list(folder.iterdir())
    except FileNotFoundError:
        pass
    else:
        for path in entries:
            if path.name not in SYSTEM + DATA + ("started",) or not stat.S_ISREG(path.lstat().st_mode):
                raise Refusal(81, "instance", "damaged")
        shutil.rmtree(folder)
    del manifest["dropping"]
    save(instance, manifest)


def retire(instance, manifest, number):
    """Publish the change before removing any files from the old release."""
    del manifest["labels"][str(number)]
    manifest["dropping"] = number
    save(instance, manifest)
    clear_retired(instance, manifest)


def confirm(instance, number):
    """The answer to `update-confirm <number>`, without "ok" or "error"."""
    kind, manifest, _ = read(instance)
    if manifest is None or manifest["current"] != number:
        raise ValueError("the current disks are %s" % (manifest["current"] if manifest else "gone"))
    if kind != "pending":
        return
    old = manifest["previous"]
    release = facts(disks(instance, number))
    clear_retired(instance, manifest)
    manifest.update(previous=None, attempts=0, rollback=max(manifest["rollback"], release["rollback"]))
    retire(instance, manifest, old)


def update(instance, images, key, label, minimum=0):
    """`update IMAGES`. Prints what it does and leaves the update waiting."""
    with lock(instance):
        make_update(instance, images, key, label, minimum)


def make_update(instance, images, key, label, minimum):
    kind, manifest, _ = read(instance)
    unusable(kind)
    if kind == "none":
        raise Refusal(81, "instance", "none")
    if kind == "pending":
        raise Refusal(80, "update", "pending", "confirm the update that waits or go back")
    if manifest["boot"] != "green":
        raise Refusal(80, "update", "developer")
    if os.environ.get("SMOKE_CLONE", "yes") == "no":
        raise Refusal(80, "update", "no-clone", "the volume can't clone files")
    key_matches(instance, manifest, key)
    clear_retired(instance, manifest)
    current = manifest["current"]
    old = facts(disks(instance, current))
    number = reserve(instance, manifest)
    partial = instance / ("disks-%d.partial" % number)
    shutil.rmtree(partial, ignore_errors=True)
    print("checking the new images")
    try:
        copy_system(images, partial)
        new = facts(partial)
        floor = max(minimum, manifest["rollback"])
        if new["rollback"] < floor:
            raise Refusal(78, "verified boot: vbmeta", "rollback",
                          "index %d is below %d" % (new["rollback"], floor))
        if int(new["android"]) < int(old["android"]) or any(
                new["patch"][name] < old["patch"][name] for name in PATCH):
            raise Refusal(80, "update", "older", "a lower Android version or security patch")
        if os.environ.get("SMOKE_SPACE") == "no":
            raise Refusal(80, "update", "no-space",
                          "needs %d bytes and 0 are free" % (2 << 30))
        print("cloning the data disks")
        for name in DATA:
            source = disks(instance, current) / name
            with open(source, "rb") as disk:
                data_disk(partial / name, source.stat().st_size, disk.read(HEAD))
    except Refusal:
        shutil.rmtree(partial, ignore_errors=True)
        raise
    manifest.update(current=number, previous=current, attempts=0)
    manifest["labels"][str(number)] = label or "-"
    save(instance, manifest)
    os.replace(partial, disks(instance, number))


def revert(instance, key, minimum=0, if_unstarted=None):
    """`update --revert`. The old folder is current again and the new one goes."""
    with lock(instance):
        go_back(instance, key, minimum, if_unstarted)


def go_back(instance, key, minimum, if_unstarted):
    try:
        kind, manifest, _ = read(instance, guarded=if_unstarted is not None)
    except OSError as error:
        if if_unstarted is None:
            raise
        raise Refusal(80, "update", "not-unused", "cannot check the disks") from error
    if if_unstarted is not None and kind == "damaged":
        raise Refusal(80, "update", "not-unused", "cannot verify the pending disks")
    unusable(kind)
    if kind == "none":
        raise Refusal(81, "instance", "none")
    if kind != "pending":
        raise Refusal(80, "update", "not-pending", "nothing to go back from")
    key_matches(instance, manifest, key)
    new, old = manifest["current"], manifest["previous"]
    if if_unstarted is not None and (new != if_unstarted
                                     or started(disks(instance, new), manifest["attempts"])):
        raise Refusal(80, "update", "not-unused", "the current disks changed or may have been used")
    print("checking the previous images")
    previous = facts(disks(instance, old))
    if previous["rollback"] < minimum:
        raise Refusal(78, "verified boot: vbmeta", "rollback")
    if previous["behaviour"] in ("refuse", "unsigned"):
        raise Refusal(78, "verified boot: vbmeta", "hash")
    clear_retired(instance, manifest)
    manifest.update(current=old, previous=None, attempts=0)
    retire(instance, manifest, new)
