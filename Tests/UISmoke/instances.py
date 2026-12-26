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
import errno
import fcntl
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import time

VBMETA = ("vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")
SYSTEM = ("boot.img", "init_boot.img", "vendor_boot.img", "super.img") + VBMETA
DATA = ("userdata.img", "metadata.img", "misc.img", "frp.img")
MANIFEST = "instance.manifest"
# The layout that says which folder each number is. Layout 1 is read, and written as 2 by
# the first operation that goes ahead.
LAYOUT = 2
# What Tests/Fixtures/image_fixture.py puts in every facts file.
PATCH = dict(system="2026-12-05", vendor="2026-12-05", boot="2026-11-05")


class Refusal(Exception):
    """An exit code with the last line that the engine prints for it."""

    def __init__(self, code, subject, word=None, reason="simulated"):
        self.code, self.word = code, word
        self.line = "error: " + ": ".join(part for part in (subject, word, reason) if part)
        super().__init__(self.line)


OPEN = os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC


class Folder:
    """A folder that is open, as the engine has an instance and its disks. A path is
    looked up again at every use and can lead somewhere else by then. A name here is
    looked up in the folder itself, one at a time and through no link, wherever the
    folder has moved to. It answers to what the code below asks of a `Path`."""

    def __init__(self, file, name=".", owned=True):
        self.fd, self.name, self.owned = file, name, owned

    @classmethod
    def open(cls, path, name=None):
        """The one use of a path. Its last name has to be the folder and no link to one,
        whatever is written after it."""
        text = os.fspath(path)
        while len(text) > 1 and text.endswith(("/", "/.")):
            text = text[:-1] if text.endswith("/") else text[:-2]
        return cls(os.open(text, os.O_RDONLY | os.O_DIRECTORY | OPEN), name or os.path.basename(text))

    def close(self):
        if self.owned and self.fd is not None:
            os.close(self.fd)
        self.fd = None

    __del__ = close

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def __truediv__(self, name):
        return Name(self, name)

    def lstat(self):
        return os.fstat(self.fd)

    stat = lstat

    def exists(self):
        return True

    def iterdir(self):
        return [Name(self, name) for name in sorted(os.listdir(self.fd))]

    def glob(self, pattern):
        return [path for path in self.iterdir() if fnmatch.fnmatchcase(path.name, pattern)]

    def sync(self):
        os.fsync(self.fd)


class Name:
    """One name in an open folder. Nothing here follows a link or waits at a FIFO."""

    def __init__(self, folder, name):
        name = os.fspath(name)
        if name in ("", ".", "..") or "/" in name:
            raise ValueError("not a name in a folder: %r" % name)
        self.folder, self.name = folder, name

    def __repr__(self):
        return "Name(%r in %r)" % (self.name, self.folder.name)

    @property
    def parent(self):
        return self.folder

    @property
    def parts(self):
        return (self.folder.name, self.name)

    def opened(self):
        """The folder under this name, open. A link there is an error."""
        return Folder(os.open(self.name, os.O_RDONLY | os.O_DIRECTORY | OPEN, dir_fd=self.folder.fd), self.name)

    def __truediv__(self, name):
        return Name(self.opened(), name)

    def iterdir(self):
        return self.opened().iterdir()

    def lstat(self):
        return os.lstat(self.name, dir_fd=self.folder.fd)

    def exists(self):
        try:
            self.lstat()
        except FileNotFoundError:
            return False
        return True

    def is_dir(self):
        try:
            return stat.S_ISDIR(self.lstat().st_mode)
        except OSError:
            return False

    def open(self, mode="rb"):
        """A regular file under this name, and nothing else."""
        flags = {"r": os.O_RDONLY, "w": os.O_WRONLY | os.O_CREAT | os.O_TRUNC, "x": os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                 "a": os.O_WRONLY | os.O_CREAT | os.O_APPEND}[mode[0]]
        if "+" in mode:
            flags = flags & ~(os.O_RDONLY | os.O_WRONLY) | os.O_RDWR
        file = os.open(self.name, flags | OPEN, 0o600, dir_fd=self.folder.fd)
        if not stat.S_ISREG(os.fstat(file).st_mode):
            os.close(file)
            raise OSError(errno.EINVAL, "not a regular file", self.name)
        return os.fdopen(file, mode)

    def read_bytes(self):
        with self.open("rb") as file:
            return file.read()

    def read_text(self):
        return self.read_bytes().decode()

    def write_bytes(self, data):
        with self.open("wb") as file:
            file.write(data)

    def touch(self):
        self.open("ab").close()

    def unlink(self):
        os.unlink(self.name, dir_fd=self.folder.fd)

    def mkdir(self):
        os.mkdir(self.name, 0o700, dir_fd=self.folder.fd)

    def rmdir(self):
        os.rmdir(self.name, dir_fd=self.folder.fd)

    def rename(self, target):
        """To another name in the same folder, or to a path as a test gives one."""
        if isinstance(target, Name):
            os.rename(self.name, target.name, src_dir_fd=self.folder.fd, dst_dir_fd=target.folder.fd)
        else:
            os.rename(self.name, target, src_dir_fd=self.folder.fd)

    def symlink_to(self, target):
        os.symlink(target, self.name, dir_fd=self.folder.fd)


def opened(instance):
    """An instance as an open folder. A test may still give a path, which is used once."""
    return instance if isinstance(instance, Folder) else Folder.open(instance)


def same(folder, found):
    """Whether what a name has (`found`, from lstat) is this open folder."""
    own = os.fstat(folder.fd)
    return stat.S_ISDIR(found.st_mode) and (found.st_dev, found.st_ino) == (own.st_dev, own.st_ino)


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
    dropping, making = manifest.get("dropping"), manifest.get("making")
    limit, size = manifest["next"], manifest["data_size"]
    if type(limit) is not int or limit < 1 or type(size) is not int:
        return False
    if making is not None and (type(making) is not int or not 0 < making < limit or making in (current, previous, dropping)):
        return False
    # Layout 1 knows a folder by its name alone.
    if manifest["layout"] == 1 and ("folder" in manifest or "inodes" in manifest or making is not None):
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
    # Which folder each number is, from when the engine made it or first took it as it was.
    inodes = manifest.get("inodes", {})
    named = {str(number) for number in (current, previous, dropping, making) if number}
    if not isinstance(inodes, dict) or not set(inodes) <= named or not all(type(value) is int for value in inodes.values()):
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


def read(instance, *, confirming=None, taking=False):
    """The state word, the manifest if it is readable, and the reason for damage.
    `taking` is for `adopt` alone: it looks at everything but which folder each one is."""
    instance = opened(instance)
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
        if manifest["layout"] not in (1, LAYOUT):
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
    for number in named:
        if not whole(disks(instance, number), manifest["data_size"]):
            return "damaged", None, "disks"
    # The instance's own folder and each release's have to be the ones on record. A copy
    # or a restore has other folders, whole or in part, and only `adopt` takes those. The
    # older layout has no record: its one release is taken by the first operation that
    # goes ahead, and with two nobody can say which is whose.
    if manifest["layout"] == 1:
        on_record = previous is None
    else:
        on_record = (manifest.get("folder") == instance.lstat().st_ino
                     and all(recorded(instance, manifest, number) for number in named))
    if named and not taking and not on_record:
        return "damaged", None, "replaced-disks"
    # During cleanup a folder that the manifest gives up can still exist. The manifest
    # names exactly which ones may go away while a reader is inspecting the others.
    given_up = [number for number in (manifest.get("making"), manifest.get("dropping")) if number is not None]
    for number in given_up:
        retired = disks(instance, number)
        try:
            if not stat.S_ISDIR(retired.lstat().st_mode):
                return "damaged", None, "unknown-disks"
        except FileNotFoundError:
            pass
        folders.discard(retired.name)
    if folders != {"disks-%d" % number for number in named}:
        return "damaged", None, "unknown-disks"
    # Such a folder that is another one now stays, and nothing starts until somebody has
    # looked at it. One that is on nobody's record counts only while it is empty.
    for number in given_up:
        folder = disks(instance, number)
        if taking or not folder.exists() or recorded(instance, manifest, number):
            continue
        if str(number) in manifest.get("inodes", {}) or number == manifest.get("dropping") or folder.iterdir():
            return "damaged", None, "leftover-disks"
    if current is None:
        return "none", manifest, None
    return ("pending" if previous else "confirmed"), manifest, None


def recorded(instance, manifest, number):
    """Whether `disks-<number>` is the folder that the manifest has on record."""
    try:
        found = disks(instance, number).lstat()
    except OSError:
        return False
    inode = manifest.get("inodes", {}).get(str(number))
    return stat.S_ISDIR(found.st_mode) and found.st_ino == inode and found.st_dev == instance.lstat().st_dev


def migrate(instance, manifest):
    """Puts the one release of an older manifest on record, in memory. Nothing is written
    here: the operation that goes ahead writes it with its first change, and one that is
    refused leaves the manifest as it was."""
    if manifest["layout"] == LAYOUT:
        return False
    manifest.update(layout=LAYOUT, folder=instance.lstat().st_ino,
                    inodes={str(number): disks(instance, number).lstat().st_ino
                            for number in (manifest["current"], manifest["previous"]) if number})
    return True


def in_place(instance, manifest):
    """Right before anything goes: every release that stays is where the record says."""
    for number in (manifest["current"], manifest["previous"]):
        if number and not recorded(instance, manifest, number):
            raise Refusal(81, "instance", "replaced")


def manifest_bytes(instance):
    """The manifest's bytes, or None without one. Like the engine: through no link, and
    without waiting for whoever writes a FIFO. What is no file reads as empty."""
    try:
        with (instance / MANIFEST).open("rb") as manifest:
            return manifest.read()
    except FileNotFoundError:
        return None
    except OSError:
        return b""


def state_line(instance):
    """A reader takes no lock. Discard its answer if the disks changed underneath it.
    It opens the folder once and reads from there, as the engine does."""
    try:
        instance = opened(instance)
    except FileNotFoundError:
        return "state=none clone=" + os.environ.get("SMOKE_CLONE", "yes")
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
    file, follows no link and does not wait for the other end of a FIFO. It asks whatever
    file is there, also one with a second name."""
    for name, kind in ((".", stat.S_ISDIR), ("vm.lock", stat.S_ISREG)):
        try:
            asking = os.open(name, os.O_RDONLY | OPEN, dir_fd=instance.fd)
        except OSError:
            continue
        try:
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
    (folder if isinstance(folder, Folder) else folder.opened()).sync()


def save(instance, manifest):
    """One rename, so a crash leaves the old state or the new one. The rename may be done
    and only the sync after it fail. Then everybody reads the change, so it counts, and
    `clear_retired` removes nothing before a sync has worked."""
    instance = opened(instance)
    text = json.dumps(manifest)
    partial = instance / (MANIFEST + ".partial")
    try:
        # A file that an earlier save left behind goes. Anything else under the name,
        # such as a link, is not this engine's: it stays, and so does what it leads to.
        if stat.S_ISREG(partial.lstat().st_mode):
            partial.unlink()
    except FileNotFoundError:
        pass
    with partial.open("x") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    partial.rename(instance / MANIFEST)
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


class Held:
    """An instance's folder, open: first to look at, then with the instance's two locks,
    on the folder itself and on vm.lock. A restore replaces vm.lock, and the folder's lock
    goes along when the folder moves. Whoever has this reaches the instance through
    `inside`, and never again by its path."""

    def __init__(self, instance):
        # The one use of the path. Its last name has to be the folder and no link to one.
        self.path = instance
        opened = Folder.open(instance)
        self.folder, opened.owned = opened.fd, False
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
        """The instance as the folder that is open, wherever that is by now and whatever
        has its old path. Nothing of the process changes for it: another thread's
        relative path still starts where the process is."""
        yield Folder(self.folder, Path(self.path).name, owned=False)

    def take(self):
        """Both locks, or the engine's `busy`. `state` holds a shared lock for the moment
        of its question. That is no engine, so each lock is tried again for a while."""
        self.wait(self.folder)
        # Through no link, and without waiting for the other end of a FIFO.
        self.file = os.open("vm.lock", os.O_WRONLY | os.O_CREAT | OPEN, 0o600, dir_fd=self.folder)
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
    kind, _, reason = read(instance)
    unusable(kind, reason)
    if needs_instance and kind == "none":
        raise Refusal(81, "instance", "none")


# The engine's own word for a folder that is not the one on record.
WORDS = {"replaced-disks": "replaced", "leftover-disks": "leftover"}


def unusable(kind, reason=None):
    if kind in ("old-layout", "new-layout", "damaged"):
        raise Refusal(81, "instance", WORDS.get(reason, kind))


def make_folder(name):
    """A new folder, open. A name that is taken is an error, and what has it stays. The
    folder counts only while its name still leads to it."""
    name.mkdir()
    folder = name.opened()
    if folder.iterdir() or not same(folder, name.lstat()):
        raise FileExistsError(errno.EEXIST, "another folder took the name", name.name)
    return folder


def begin_folder(instance, manifest):
    """Reserves a number, names its folder in the manifest as one that is being made,
    makes the folder and puts on record which one it is. Whatever ends the run after
    that, the next start finds a folder that it may remove."""
    number = reserve(instance, manifest)
    manifest["making"] = number
    save(instance, manifest)
    # A name that something else has is an error. What has it is not this run's.
    folder = make_folder(disks(instance, number))
    manifest.setdefault("inodes", {})[str(number)] = folder.lstat().st_ino
    save(instance, manifest)
    return number, folder


def copy_system(images, folder):
    for name in SYSTEM:
        if not (images / name).is_file() or (images / name).stat().st_size == 0:
            raise Refusal(78, "verified boot: " + name.removesuffix(".img"), "missing")
    if facts(images)["behaviour"] == "unsigned":
        raise Refusal(78, "verified boot: vbmeta", "signature")
    for name in SYSTEM:
        with open(images / name, "rb") as source, (folder / name).open("xb") as copy:
            shutil.copyfileobj(source, copy)


def data_disk(path, size):
    """Make an empty sparse disk."""
    with path.open("xb") as disk:
        disk.truncate(size)


def copy_data(source, destination):
    """From one open folder into another, without the holes of a large userdata disk."""
    try:
        for name in DATA:
            with (source / name).open("rb") as old, (destination / name).open("xb") as new:
                size = os.fstat(old.fileno()).st_size
                new.truncate(size)
                offset = 0
                while offset < size:
                    try:
                        start = os.lseek(old.fileno(), offset, os.SEEK_DATA)
                    except OSError as error:
                        if error.errno == errno.ENXIO:
                            break
                        raise
                    offset = os.lseek(old.fileno(), start, os.SEEK_HOLE)
                    os.lseek(old.fileno(), start, os.SEEK_SET)
                    os.lseek(new.fileno(), start, os.SEEK_SET)
                    left = offset - start
                    while left:
                        data = os.read(old.fileno(), min(left, 1 << 20))
                        if not data:
                            raise OSError("%s ended early" % name)
                        os.write(new.fileno(), data)
                        left -= len(data)
    except OSError as error:
        raise Refusal(80, "update", "io", str(error)) from error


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
    held = Held(instance)
    try:
        with held.inside() as place:
            # Before the lock, which makes vm.lock: an instance that is refused stays as it is.
            refuse_unusable(place)
            held.take()
            release, pending = prepare(place, images, key, label, size_gib, minimum, shown=instance)
            # Both folders of this start stay open to the engine, the one from before an
            # update too. A confirm gives up that one, and no other under its name.
            _, manifest, _ = read(place)
            held.disks = {number: disks(place, number).opened()
                          for number in (manifest["current"], manifest["previous"]) if number}
            return held, release, pending
    except BaseException:
        held.close()
        raise


def prepare(instance, images, key, label, size_gib, minimum, shown=None):
    instance = opened(instance)
    kind, manifest, reason = read(instance)
    unusable(kind, reason)
    if manifest is not None:
        if manifest["current"]:
            key_matches(instance, manifest, key, shown)
        migrated = migrate(instance, manifest)
        if not manifest["current"]:
            # What a first start left behind that did not get through.
            clear_retired(instance, manifest)
    if kind == "none":
        if manifest is None:
            manifest = dict(layout=LAYOUT, current=None, previous=None, next=1, data_size=0,
                            folder=instance.lstat().st_ino, inodes={})
        migrated = False
        number, folder = begin_folder(instance, manifest)
        try:
            copy_system(images, folder)
            release = verified_release(folder, minimum)
            size = size_gib << 30
            for name in DATA:
                data_disk(folder / name, size if name == "userdata.img" else 1 << 20)
        except BaseException:
            try_clear_retired(instance, manifest)
            raise
        del manifest["making"]
        manifest.update(current=number, attempts=0, labels={str(number): label},
                        vbmeta={str(number): vbmeta_digest(folder)},
                        boot="green" if key else "orange", key=digest(key) if key else None,
                        rollback=release["rollback"], data_size=size)
        save(instance, manifest)
        key_matches(instance, manifest, key, shown)
    # The disks of this start, open from here on. Each name has to lead to the folder
    # that is on record, the one from before an update too.
    in_place(instance, manifest)
    folder = disks(instance, manifest["current"]).opened()
    release = installed_release(instance, manifest, manifest["current"], minimum)
    clear_retired(instance, manifest)
    # The start goes ahead. Only now is an older manifest written anew.
    if migrated:
        save(instance, manifest)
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
    with (folder / "userdata.img").open("r+b") as disk:
        disk.write(("opened by %s\n" % manifest["labels"][str(manifest["current"])]).encode().ljust(64))
    return release, pending


@contextmanager
def reached(instance, held):
    """The instance as its engine reaches it: through `held`, the folder it has open.
    Without one, by the path that a test gives."""
    if held is None:
        yield opened(instance)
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


def clear_retired(instance, manifest, unmarked=None):
    """Finish an interrupted removal before another change can replace its marker. Only
    the folder on record goes: it is opened by its name, through no link, compared with
    the record, and emptied as the folder that is open. Its name goes last, and only
    while it still leads there. What else has the name stays as it is. A folder on
    nobody's record goes only while it is empty, and is never emptied.

    Right before each thing that goes, the releases that stay have to be where the record
    says. `unmarked` is the folder of a going back that nobody asked for: no mark may
    have come there that Android ran."""
    given_up = [(key, manifest[key]) for key in ("making", "dropping") if manifest.get(key) is not None]
    if not given_up:
        return
    # Nothing goes before the manifest that gives it up is on the disk for good: it may
    # have come by a rename whose sync failed, and the one from before needs this folder.
    sync(instance)
    try:
        for key, number in given_up:
            folder = disks(instance, number)
            if folder.exists():
                inode = manifest.get("inodes", {}).get(str(number))
                if inode is None and key == "making":
                    in_place(instance, manifest)
                    folder.rmdir()
                else:
                    if not recorded(instance, manifest, number):
                        raise Refusal(81, "instance", "leftover")
                    retired = folder.opened()
                    if retired.lstat().st_ino != inode:
                        raise Refusal(81, "instance", "leftover")
                    entries = retirement_files(folder) if key == "dropping" else folder.iterdir()
                    for path in entries:
                        in_place(instance, manifest)
                        if unmarked is not None and (unmarked / "started").exists():
                            # Somebody's data after all. The folder goes off the record,
                            # so that no later start takes it for given up.
                            del manifest["inodes"][str(number)]
                            save(instance, manifest)
                            raise Refusal(80, "update", "not-unused", "Android may have run from these disks")
                        (retired / path.name).unlink()
                    # A file added after inspection must survive, along with the marker.
                    # So must whatever took the folder's name meanwhile.
                    in_place(instance, manifest)
                    if not same(retired, folder.lstat()):
                        raise OSError(errno.ENOTDIR, "another folder than it was", folder.name)
                    folder.rmdir()
            del manifest[key]
            manifest.get("inodes", {}).pop(str(number), None)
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


def try_clear_retired(instance, manifest, unmarked=None):
    """Confirmation or revert is final. The next start or update can retry cleanup."""
    try:
        clear_retired(instance, manifest, unmarked)
    except (Refusal, OSError):
        pass


def confirm(instance, number, held=None, begun=True, *, unsaved=False, reached_data=True):
    """The answer to `update-confirm <number>`, without "ok" or "error". `held` is the
    engine's lock, whose folder is the one that changes. `begun` says whether the start is
    counted on the disk, and `reached_data` whether Android has sent that milestone."""
    with reached(instance, held) as instance:
        kind, manifest, reason = read(instance, confirming=number)
        # Both folders have to be the ones on record, the one that Android runs from
        # and the one that goes. What else has their names is nobody's to give up.
        # An engine goes by the folders that it opened at its start, and by nothing that
        # a manifest says which came since.
        moved = held is not None and any(
            not disks(instance, number).exists() or not same(folder, disks(instance, number).lstat())
            or (manifest or {}).get("inodes", {}).get(str(number)) != folder.lstat().st_ino
            for number, folder in getattr(held, "disks", {}).items())
        if reason == "replaced-disks" or reason == "disks" and held is not None or moved and kind != "confirmed":
            raise ValueError("replaced: a disks folder is not the one that it was when Android started. "
                             "Nothing was removed")
        unusable(kind, reason)
        if manifest is None or manifest["current"] != number:
            raise ValueError("the current disks are %s" % (manifest["current"] if manifest else "gone"))
        if kind == "confirmed":
            return
        if not begun:
            raise ValueError("Android has not started from these disks yet")
        if not reached_data:
            raise ValueError("no data milestone: Android has not said that it reached its data. "
                             "An image that sends no milestones never does")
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
    return state_of(held)


def update(instance, images, key, label, minimum=0):
    """`update IMAGES`. Prints what it does and leaves the update waiting. Returns the
    new state line."""
    label = disk_label(label)
    with Held(instance) as held:
        with held.inside() as place:
            refuse_unusable(place, needs_instance=True)
            held.take()
            make_update(place, images, key, label, minimum, shown=instance)
        return changed(held)


def make_update(instance, images, key, label, minimum, shown=None):
    kind, manifest, reason = read(instance)
    unusable(kind, reason)
    if kind == "none":
        raise Refusal(81, "instance", "none")
    if kind == "pending":
        raise Refusal(80, "update", "pending", "confirm the update that waits or go back")
    if manifest["boot"] != "green":
        raise Refusal(80, "update", "developer")
    if os.environ.get("SMOKE_CLONE", "yes") == "no":
        raise Refusal(80, "update", "no-clone", "the volume can't clone files")
    key_matches(instance, manifest, key, shown)
    migrate(instance, manifest)
    current = manifest["current"]
    old = installed_release(instance, manifest, current)
    if os.environ.get("SMOKE_SPACE") == "no":
        raise Refusal(80, "update", "no-space",
                      "needs %d bytes and 0 are free" % (2 << 30))
    clear_retired(instance, manifest)
    print("checking the new images")
    number, folder = begin_folder(instance, manifest)
    try:
        copy_system(images, folder)
        new = facts(folder)
        floor = max(minimum, manifest["rollback"])
        if new["rollback"] < floor:
            raise Refusal(78, "verified boot: vbmeta", "rollback",
                          "index %d is below %d" % (new["rollback"], floor))
        if int(new["android"]) < int(old["android"]) or any(
                new["patch"][name] < old["patch"][name] for name in PATCH):
            raise Refusal(80, "update", "older", "a lower Android version or security patch")
        print("cloning the data disks")
        copy_data(disks(instance, current).opened(), folder)
    except Refusal:
        try_clear_retired(instance, manifest)
        raise
    del manifest["making"]
    manifest.update(current=number, previous=current, attempts=0)
    manifest["labels"][str(number)] = label
    manifest["vbmeta"][str(number)] = vbmeta_digest(folder)
    save(instance, manifest)


def revert(instance, key, minimum=0, if_unstarted=None):
    """`update --revert`. The old folder is current again and the new one goes. Returns
    the new state line."""
    with Held(instance) as held:
        with held.inside() as place:
            try:
                refuse_unusable(place, needs_instance=True)
            except (Refusal, OSError) as error:
                # Disks that nobody can judge are not certainly unused.
                damaged = isinstance(error, OSError) or error.word in ("damaged", "replaced", "leftover")
                if if_unstarted is None or not damaged:
                    raise
                raise Refusal(80, "update", "not-unused", "cannot verify the pending disks") from error
            held.take()
            go_back(place, key, minimum, if_unstarted, shown=instance)
        return changed(held)


def go_back(instance, key, minimum, if_unstarted, shown=None):
    try:
        kind, manifest, reason = read(instance)
    except OSError as error:
        if if_unstarted is None:
            raise
        raise Refusal(80, "update", "not-unused", "cannot check the disks") from error
    if if_unstarted is not None and kind == "damaged":
        raise Refusal(80, "update", "not-unused", "cannot verify the pending disks")
    unusable(kind, reason)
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
    # Verifying takes a while. Both names still have to lead to the folders on record,
    # right before the manifest gives one of them up.
    for number in (new, old):
        if not recorded(instance, manifest, number):
            if if_unstarted is not None:
                raise Refusal(80, "update", "not-unused", "the disks are not the instance's any more")
            raise Refusal(81, "instance", "replaced")
    # And for a going back that nobody asked for, that nothing ran from the disks.
    unmarked = disks(instance, new).opened() if if_unstarted is not None else None
    if unmarked is not None and started(unmarked, manifest["attempts"]):
        raise Refusal(80, "update", "not-unused", "the current disks changed or may have been used")
    manifest.update(current=old, previous=None, attempts=0)
    publish_retirement(instance, manifest, new, guarded=if_unstarted is not None)
    try_clear_retired(instance, manifest, unmarked)


def adopt(instance, key, minimum=0):
    """`adopt`. Takes an instance as it is: puts its own folder and the folder of each
    release on record, whichever folders those are. Nothing else does that, and this only
    because somebody asked. It checks first what it can: the manifest against the folders
    that are there, every disk, the key, and the images of each release. A folder that the
    manifest had given up is on no record afterwards, and stays. Returns the state line."""
    with Held(instance) as held:
        with held.inside() as place:
            kind, _, reason = read(place, taking=True)
            unusable(kind, reason)
            if kind == "none":
                raise Refusal(81, "instance", "none")
            held.take()
            kind, manifest, reason = read(place, taking=True)
            unusable(kind, reason)
            key_matches(place, manifest, key, instance)
            for number in (manifest["current"], manifest["previous"]):
                if number:
                    installed_release(place, manifest, number, minimum)
            manifest.update(layout=LAYOUT, folder=place.lstat().st_ino,
                            inodes={str(number): disks(place, number).lstat().st_ino
                                    for number in (manifest["current"], manifest["previous"]) if number})
            save(place, manifest)
        return changed(held)
