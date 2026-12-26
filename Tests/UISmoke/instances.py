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

from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import threading
import time

VBMETA = ("vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")
SYSTEM = ("boot.img", "init_boot.img", "vendor_boot.img", "super.img") + VBMETA
DATA = ("userdata.img", "metadata.img", "misc.img", "frp.img")
MANIFEST = "instance.manifest"
# What Tests/Fixtures/image_fixture.py puts in every facts file.
PATCH = dict(system="2026-12-05", vendor="2026-12-05", boot="2026-11-05")


class Refusal(Exception):
    """An exit code with the last line that the engine prints for it."""

    def __init__(self, code, subject, word=None, reason="simulated"):
        self.code, self.word = code, word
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


def vbmeta_digest(folder):
    """The fixture has a fixed chain of four vbmeta images."""
    digest = hashlib.sha256()
    for name in VBMETA:
        digest.update((folder / name).read_bytes())
    return digest.hexdigest()


def verified_release(folder, minimum):
    release = facts(folder)
    if release["rollback"] < minimum:
        raise Refusal(78, "verified boot: vbmeta", "rollback")
    if release["behaviour"] in ("refuse", "unsigned"):
        raise Refusal(78, "verified boot: vbmeta", "hash")
    return release


def installed_release(instance, manifest, number, minimum=0):
    folder = disks(instance, number)
    release = verified_release(folder, max(minimum, manifest["rollback"]))
    if vbmeta_digest(folder) != manifest["vbmeta"][str(number)]:
        raise Refusal(78, "verified boot: vbmeta", "hash")
    return release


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


def valid_label(label):
    return isinstance(label, str) and re.fullmatch(r"[A-Za-z0-9._-]{1,128}", label) is not None


def disk_label(label):
    if label is None:
        return "-"
    if not valid_label(label):
        raise ValueError("bad --label (1-128 of A-Z, a-z, 0-9, ., _ and -)")
    return label


def valid_manifest(manifest):
    """Check the whole live release before trusting a number marked for removal."""
    current, previous = manifest["current"], manifest["previous"]
    dropping = manifest.get("dropping")
    limit, size = manifest["next"], manifest["data_size"]
    if type(limit) is not int or limit < 1 or type(size) is not int:
        return False
    if current is None:
        # A first start reserves its number before it has any disks.
        return previous is None and dropping is None and size == 0
    for number in (current, previous, dropping):
        if number is not None and (type(number) is not int or not 0 < number < limit):
            return False
    if previous is not None and (previous >= current or dropping is not None):
        return False
    if dropping == current or size <= 0:
        return False
    labels = manifest["labels"]
    if not isinstance(labels, dict) or set(labels) != {str(n) for n in (current, previous) if n}:
        return False
    if not all(valid_label(label) for label in labels.values()):
        return False
    vbmeta = manifest["vbmeta"]
    if not isinstance(vbmeta, dict) or vbmeta.keys() != labels.keys():
        return False
    if not all(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) for value in vbmeta.values()):
        return False
    for field in ("attempts", "rollback"):
        if type(manifest[field]) is not int or manifest[field] < 0:
            return False
    key = manifest["key"]
    if manifest["boot"] == "orange":
        return key is None
    return manifest["boot"] == "green" and isinstance(key, str) and bool(re.fullmatch(r"[0-9a-f]{64}", key))


def whole(folder, data_size):
    """Like the engine, require each disk to be a regular file with just one name."""
    try:
        if not stat.S_ISDIR(folder.lstat().st_mode):
            return False
        for name in SYSTEM + DATA:
            info = (folder / name).lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size == 0:
                return False
            if name in DATA and info.st_size != (data_size if name == "userdata.img" else 1 << 20):
                return False
    except FileNotFoundError:
        return False
    return True


def read(instance, *, confirming=None):
    """The state word, the manifest if it is readable, and the reason for damage."""
    if (instance / "disks.manifest").exists() or (instance / "userdata.img").exists():
        return "old-layout", None, None
    folders = {path.name for path in instance.glob("disks-*")}
    text = manifest_bytes(instance)
    if text is None:
        return ("damaged", None, "no-manifest") if folders else ("none", None, None)
    try:
        manifest = json.loads(text)
        if type(manifest["layout"]) is not int:
            return "damaged", None, "manifest"
        if manifest["layout"] != 1:
            return "new-layout", None, None
        if not valid_manifest(manifest):
            return "damaged", None, "manifest"
    except (ValueError, KeyError, TypeError):
        return "damaged", None, "manifest"
    current, previous = manifest["current"], manifest["previous"]
    # A repeated confirmation only acknowledges the published manifest.
    if confirming is not None and confirming == current and previous is None:
        return "confirmed", manifest, None
    named = [number for number in (current, previous) if number]
    dropping = manifest.get("dropping")
    for number in named:
        if not whole(disks(instance, number), manifest["data_size"]):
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


def manifest_bytes(instance):
    """The manifest's bytes, or None without one. Like the engine: through no link, and
    without waiting for whoever writes a FIFO. What is no file reads as empty."""
    try:
        file = os.open(instance / MANIFEST, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    except OSError:
        return b""
    with os.fdopen(file, "rb") as manifest:
        return manifest.read() if stat.S_ISREG(os.fstat(file).st_mode) else b""


def state_line(instance):
    """A reader takes no lock. Discard its answer if the disks changed underneath it.
    It opens the folder once and reads from there, as the engine does."""
    try:
        folder = Held(instance)
    except FileNotFoundError:
        return "state=none clone=" + os.environ.get("SMOKE_CLONE", "yes")
    with folder, folder.inside() as instance:
        before = manifest_bytes(instance)
        # The engine gives up on a manifest that never holds still.
        for _ in range(64):
            try:
                line = describe(instance)
            except FileNotFoundError:
                # A disk can disappear between checking its name and reading it.
                line = "state=damaged reason=disks"
            after = manifest_bytes(instance)
            if before == after:
                # The last key, and only there while an engine or an update holds the instance.
                return line + (" held=yes" if is_held(instance) else "")
            before = after
        raise OSError("instance.manifest keeps changing")


def taken(file):
    """Whether somebody else has it locked, asked with a shared lock that goes at once."""
    try:
        fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError:
        return True
    fcntl.flock(file, fcntl.LOCK_UN)
    return False


def is_held(instance):
    """A holder has two locks, on the folder and on vm.lock, and either says so: a restore
    may have put another vm.lock there, which nobody has locked. The question makes no
    file, follows no link and does not wait for the other end of a FIFO."""
    for name in (".", "vm.lock"):
        try:
            asking = os.open(instance / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            continue
        try:
            kind = stat.S_ISDIR if name == "." else stat.S_ISREG
            if kind(os.fstat(asking).st_mode) and taken(asking):
                return True
        finally:
            os.close(asking)
    return False


def describe(instance):
    kind, manifest, reason = read(instance)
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
    vbmeta = manifest["vbmeta"]
    fields += ["current=%d" % current, "label=" + labels[str(current)], "vbmeta=" + vbmeta[str(current)]]
    release = facts(disks(instance, current))
    if manifest["boot"] == "green":
        fields += ["android=" + release["android"]]
        fields += ["patch-%s=%s" % item for item in release["patch"].items()]
    if previous:
        fields += ["previous=%d" % previous, "previous-label=" + labels[str(previous)],
                   "previous-vbmeta=" + vbmeta[str(previous)]]
    if manifest["boot"] == "green":
        fields += ["rollback=%d" % manifest["rollback"], "boot=green", "key=" + manifest["key"]]
    else:
        fields.append("boot=orange")
    fields += ["data-size=%d" % manifest["data_size"], "clone=" + clone]
    return " ".join(fields)


# Whether the disk gives up at every sync, as a test or the UI driver says.
SYNC_FAILS = False


def sync(folder):
    """Puts a folder's names on the disk for good."""
    if SYNC_FAILS:
        raise OSError("the folder cannot be synced")
    file = os.open(folder, os.O_RDONLY)
    try:
        os.fsync(file)
    finally:
        os.close(file)


def save(instance, manifest):
    """One rename, so a crash leaves the old state or the new one. The rename may be done
    and only the sync after it fail. Then everybody reads the change, so it counts, and
    `clear_retired` removes nothing before a sync has worked."""
    text = json.dumps(manifest)
    partial = instance / (MANIFEST + ".partial")
    with open(partial, "w") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    os.replace(partial, instance / MANIFEST)
    try:
        sync(instance)
    except OSError:
        if manifest_bytes(instance) != text.encode():
            raise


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


# One thread at a time is inside a folder: the working directory is the whole process's.
INSIDE = threading.RLock()


class Held:
    """An instance's folder, open: first to look at, then with the instance's two locks,
    on the folder itself and on vm.lock. A restore replaces vm.lock, and the folder's lock
    goes along when the folder moves. Whoever has this reaches the instance through
    `inside`, and never again by its path."""

    def __init__(self, instance):
        # The one use of the path. Its last name has to be the folder and no link to one.
        self.path = instance
        self.folder = os.open(instance, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK)
        self.file = None

    def close(self):
        """Lets go of both locks."""
        if self.file is not None:
            os.close(self.file)
            self.file = None
        if self.folder is not None:
            os.close(self.folder)
            self.folder = None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    @contextmanager
    def inside(self):
        """The instance as a path that leads to the open folder, wherever that is by now
        and whatever has its old path: the working directory, for as long as this lasts.
        Every other path of the process has to be absolute meanwhile."""
        with INSIDE:
            before = os.open(".", os.O_RDONLY)
            try:
                os.fchdir(self.folder)
                yield Path(".")
            finally:
                os.fchdir(before)
                os.close(before)

    def take(self):
        """Both locks, or the engine's `busy`. `state` holds a shared lock for the moment
        of its question. That is no engine, so each lock is tried again for a while."""
        self.wait(self.folder)
        # Through no link, and without waiting for the other end of a FIFO.
        self.file = os.open("vm.lock", os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600,
                            dir_fd=self.folder)
        found = os.fstat(self.file)
        if not stat.S_ISREG(found.st_mode) or found.st_nlink != 1:
            raise OSError("vm.lock: must be a regular file without links")
        self.wait(self.file)

    @staticmethod
    def wait(file):
        for _ in range(20):
            try:
                return fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                time.sleep(0.005)
        raise Refusal(81, "instance", "busy", "an engine or an update holds vm.lock")

    def release(self):
        """Unlocks and keeps the folder open, to say how it is now."""
        if self.file is not None:
            os.close(self.file)
            self.file = None
        fcntl.flock(self.folder, fcntl.LOCK_UN)


def lock(instance):
    """Held for as long as the returned object stays open."""
    held = Held(instance)
    try:
        held.take()
    except BaseException:
        held.close()
        raise
    return held


def refuse_unusable(instance, needs_instance=False):
    """Before the lock, which makes vm.lock: an instance that is refused stays as it is."""
    kind, _, _ = read(instance)
    unusable(kind)
    if needs_instance and kind == "none":
        raise Refusal(81, "instance", "none")


def unusable(kind):
    if kind in ("old-layout", "new-layout", "damaged"):
        raise Refusal(81, "instance", kind)


def copy_system(images, folder):
    for name in SYSTEM:
        if not (images / name).is_file() or (images / name).stat().st_size == 0:
            raise Refusal(78, "verified boot: " + name.removesuffix(".img"), "missing")
    if facts(images)["behaviour"] == "unsigned":
        raise Refusal(78, "verified boot: vbmeta", "signature")
    folder.mkdir()
    for name in SYSTEM:
        shutil.copyfile(images / name, folder / name)


def data_disk(path, size):
    """Make an empty sparse disk."""
    with open(path, "wb") as disk:
        disk.truncate(size)


def copy_data(source, destination):
    """Clone on APFS and preserve holes on Linux, including in large userdata disks."""
    option = "-c" if sys.platform == "darwin" else "--sparse=always"
    # As they are: inside a held folder they are relative to it, and cp starts there too.
    paths = [os.path.join(".", source / name) for name in DATA]
    try:
        result = subprocess.run(["/bin/cp", option, *paths, os.path.join(".", destination)],
                                stderr=subprocess.PIPE, text=True)
    except OSError as error:
        raise Refusal(80, "update", "io", str(error)) from error
    if result.returncode:
        raise Refusal(80, "update", "io", result.stderr.strip())


def key_matches(instance, manifest, key, shown=None):
    """`shown` is the instance's path as somebody gave it, for the message alone."""
    made = manifest["key"] if manifest["boot"] == "green" else None
    now = digest(key) if key else None
    if made != now:
        raise Refusal(79, str(shown or instance), None, "another key or boot state than the instance's")


def start(instance, images, key, label, size_gib, minimum=0):
    """What `cuttlefish` does before Android runs. Returns the lock, the facts of
    the release that starts and whether an update waits."""
    label = disk_label(label)
    images, key = Path(images).absolute(), key and Path(key).absolute()
    held = Held(instance)
    try:
        with held.inside() as place:
            # Before the lock, which makes vm.lock: an instance that is refused stays as it is.
            refuse_unusable(place)
            held.take()
            return (held, *prepare(place, images, key, label, size_gib, minimum, shown=instance))
    except BaseException:
        held.close()
        raise


def prepare(instance, images, key, label, size_gib, minimum, shown=None):
    kind, manifest, _ = read(instance)
    unusable(kind)
    if kind == "none":
        if manifest is None:
            manifest = dict(layout=1, current=None, previous=None, next=1, data_size=0)
        number = reserve(instance, manifest)
        partial = instance / ("disks-%d.partial" % number)
        shutil.rmtree(partial, ignore_errors=True)
        copy_system(images, partial)
        try:
            release = verified_release(partial, minimum)
        except Refusal:
            shutil.rmtree(partial)
            raise
        size = size_gib << 30
        for name in DATA:
            data_disk(partial / name, size if name == "userdata.img" else 1 << 20)
        manifest.update(current=number, attempts=0, labels={str(number): label},
                        vbmeta={str(number): vbmeta_digest(partial)},
                        boot="green" if key else "orange", key=digest(key) if key else None,
                        rollback=release["rollback"], data_size=size)
        # The manifest names the folder before the folder has its name.
        save(instance, manifest)
        os.replace(partial, disks(instance, number))
    key_matches(instance, manifest, key, shown)
    folder = disks(instance, manifest["current"])
    release = installed_release(instance, manifest, manifest["current"], minimum)
    clear_retired(instance, manifest)
    pending = bool(manifest["previous"])
    (folder / "started").touch()
    sync(folder)
    if pending:
        # After every check, right before Android runs. The engine takes a confirm only
        # once this is on the disk.
        manifest["attempts"] += 1
        save(instance, manifest)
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


@contextmanager
def reached(instance, held):
    """The instance as its engine reaches it: through `held`, the folder it has open.
    Without one, by the path that a test gives."""
    if held is None:
        yield instance
    else:
        with held.inside() as place:
            yield place


def asked_to_stop(instance, held=None):
    """A stop that somebody asked for is not a failed start. `held` is the engine's lock,
    and its folder is where this is written, wherever `instance` leads by now."""
    with reached(instance, held) as instance:
        kind, manifest, _ = read(instance)
        if kind == "pending" and manifest["attempts"] > 0:
            manifest["attempts"] -= 1
            save(instance, manifest)


def retirement_files(folder, *, guarded=False):
    """Check every entry before removing any of them."""
    try:
        if stat.S_ISDIR(folder.lstat().st_mode):
            entries = list(folder.iterdir())
            if all(path.name in SYSTEM + DATA + ("started",) and stat.S_ISREG(path.lstat().st_mode)
                   for path in entries):
                return entries
    except OSError:
        pass
    if guarded:
        raise Refusal(80, "update", "not-unused", "cannot check the disks")
    raise Refusal(81, "instance", "damaged")


def clear_retired(instance, manifest):
    """Finish an interrupted removal before another change can replace its marker."""
    if (number := manifest.get("dropping")) is None:
        return
    folder = disks(instance, number)
    # Nothing goes before the manifest that gives it up is on the disk for good: it may
    # have come by a rename whose sync failed, and the one from before needs this folder.
    sync(instance)
    try:
        if folder.exists():
            for path in retirement_files(folder):
                path.unlink()
            # A file added after inspection must survive, along with the marker.
            folder.rmdir()
        del manifest["dropping"]
        save(instance, manifest)
    except OSError as error:
        raise Refusal(81, "instance", "damaged", str(error)) from error


def publish_retirement(instance, manifest, number, *, guarded=False):
    """Check before publishing which folder may be removed."""
    retirement_files(disks(instance, number), guarded=guarded)
    del manifest["labels"][str(number)]
    del manifest["vbmeta"][str(number)]
    manifest["dropping"] = number
    save(instance, manifest)


def try_clear_retired(instance, manifest):
    """Confirmation or revert is final. The next start or update can retry cleanup."""
    try:
        clear_retired(instance, manifest)
    except (Refusal, OSError):
        pass


def confirm(instance, number, held=None, begun=True, *, unsaved=False):
    """The answer to `update-confirm <number>`, without "ok" or "error". `held` is the
    engine's lock, whose folder is the one that changes. `begun` says whether the start is
    counted on the disk and Android runs from these disks."""
    with reached(instance, held) as instance:
        kind, manifest, _ = read(instance, confirming=number)
        unusable(kind)
        if manifest is None or manifest["current"] != number:
            raise ValueError("the current disks are %s" % (manifest["current"] if manifest else "gone"))
        if kind == "confirmed":
            return
        if not begun:
            raise ValueError("Android has not started from these disks yet")
        if unsaved:
            raise OSError("No space left on device")
        release = installed_release(instance, manifest, number)
        old = manifest["previous"]
        manifest.update(previous=None, attempts=0, rollback=release["rollback"])
        publish_retirement(instance, manifest, old)
        try_clear_retired(instance, manifest)


def state_of(held):
    """`state` about the folder that an engine holds, wherever its path leads by now."""
    with held.inside() as place:
        return state_line(place)


def changed(held):
    """What `state` says about the folder that an update or a going back has just
    changed, wherever its path leads by now. Its locks go first."""
    held.release()
    with held.inside() as place:
        return state_line(place)


def update(instance, images, key, label, minimum=0):
    """`update IMAGES`. Prints what it does and leaves the update waiting. Returns the
    new state line."""
    label = disk_label(label)
    images, key = Path(images).absolute(), key and Path(key).absolute()
    with Held(instance) as held:
        with held.inside() as place:
            refuse_unusable(place, needs_instance=True)
            held.take()
            make_update(place, images, key, label, minimum, shown=instance)
        return changed(held)


def make_update(instance, images, key, label, minimum, shown=None):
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
    key_matches(instance, manifest, key, shown)
    current = manifest["current"]
    old = installed_release(instance, manifest, current)
    clear_retired(instance, manifest)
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
        copy_data(disks(instance, current), partial)
    except Refusal:
        shutil.rmtree(partial, ignore_errors=True)
        raise
    manifest.update(current=number, previous=current, attempts=0)
    manifest["labels"][str(number)] = label
    manifest["vbmeta"][str(number)] = vbmeta_digest(partial)
    save(instance, manifest)
    os.replace(partial, disks(instance, number))


def revert(instance, key, minimum=0, if_unstarted=None):
    """`update --revert`. The old folder is current again and the new one goes. Returns
    the new state line."""
    key = key and Path(key).absolute()
    with Held(instance) as held:
        with held.inside() as place:
            try:
                refuse_unusable(place, needs_instance=True)
            except (Refusal, OSError) as error:
                # Disks that nobody can judge are not certainly unused.
                damaged = isinstance(error, OSError) or error.word == "damaged"
                if if_unstarted is None or not damaged:
                    raise
                raise Refusal(80, "update", "not-unused", "cannot verify the pending disks") from error
            held.take()
            go_back(place, key, minimum, if_unstarted, shown=instance)
        return changed(held)


def go_back(instance, key, minimum, if_unstarted, shown=None):
    try:
        kind, manifest, _ = read(instance)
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
    key_matches(instance, manifest, key, shown)
    new, old = manifest["current"], manifest["previous"]
    if if_unstarted is not None and (new != if_unstarted
                                     or started(disks(instance, new), manifest["attempts"])):
        raise Refusal(80, "update", "not-unused", "the current disks changed or may have been used")
    print("checking the previous images")
    installed_release(instance, manifest, old, minimum)
    manifest.update(current=old, previous=None, attempts=0)
    publish_retirement(instance, manifest, new, guarded=if_unstarted is not None)
    try_clear_retired(instance, manifest)
