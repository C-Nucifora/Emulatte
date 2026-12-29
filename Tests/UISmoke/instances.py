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
from time import sleep

VBMETA = ("vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")
SYSTEM = ("boot.img", "init_boot.img", "vendor_boot.img", "super.img") + VBMETA
DATA = ("userdata.img", "metadata.img", "misc.img", "frp.img")
MANIFEST = "instance.manifest"
# The file in a release's folder that lets the folder be removed, together with the
# manifest that names the same value.
TICKET = "ticket"
# The instance's seed, beside the manifest: 64 hex digits and a newline. The engine makes a
# serial number and network addresses of the instance's own from it. The first start that
# goes ahead writes it, before anything says that Android ran, and nothing writes it again. `adopt` removes it when it
# is told that the instance is a copy, and the next start then writes another.
IDENTITY = "identity"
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


class Left(Exception):
    """What a name leads to changed right before it would have gone. It stays."""


OPEN = os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC


class Folder:
    """A folder that is open, as the engine has an instance and its disks. A path is
    looked up again at every use and can lead somewhere else by then. A name here is
    looked up in the folder itself, one at a time and through no link, wherever the
    folder has moved to. It answers to what the code below asks of a `Path`."""

    def __init__(self, file, name=".", owned=True, release=False):
        self.fd, self.name, self.owned, self.release = file, name, owned, release

    @classmethod
    def open(cls, path, name=None):
        """The one use of a path. Its last name has to be the folder and no link to one,
        whatever is written after it."""
        text = os.fspath(path)
        while len(text) > 1 and text.endswith(("/", "/.")):
            text = text[:-1] if text.endswith("/") else text[:-2]
        try:
            fd = os.open(text, os.O_RDONLY | os.O_DIRECTORY | OPEN)
        except OSError as error:
            if error.errno in (errno.ELOOP, errno.ENOTDIR):
                raise OSError(error.errno, "must be a real folder that belongs to you with mode 0700", text) from error
            raise
        return cls(fd, name or os.path.basename(text))

    def check_private(self):
        """Checks that only this account can open the folder."""
        info = self.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077 != 0:
            raise OSError("must be a real folder that belongs to you with mode 0700")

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
        return Folder(os.open(self.name, os.O_RDONLY | os.O_DIRECTORY | OPEN, dir_fd=self.folder.fd),
                      self.name, release=True)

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

    def unlink(self, allowed=None):
        """`allowed` is asked right before the name goes, and has the last word."""
        if allowed is not None and not allowed():
            raise Left
        os.unlink(self.name, dir_fd=self.folder.fd)

    def mkdir(self):
        os.mkdir(self.name, 0o700, dir_fd=self.folder.fd)

    def rmdir(self, allowed=None):
        if allowed is not None and not allowed():
            raise Left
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


def installed_release(instance, manifest, number, minimum=0, *, folder=None):
    folder = folder or disks(instance, number)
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


def given_up(manifest):
    """The numbers of the folders that the manifest gives up: what was being made, in the
    order of the numbers, and then the one that is going away."""
    dropping = manifest.get("dropping")
    return [*manifest.get("making", []), *([dropping] if dropping is not None else [])]


def valid_manifest(manifest):
    """Check the whole live release before trusting a number marked for removal."""
    current, previous = manifest["current"], manifest["previous"]
    dropping, making = manifest.get("dropping"), manifest.get("making", [])
    limit, size = manifest["next"], manifest["data_size"]
    if type(limit) is not int or limit < 1 or type(size) is not int:
        return False
    # A command makes one folder. Another one is listed only as what an earlier command
    # left when it was cut off.
    if not isinstance(making, list) or making != sorted(set(making)) or not all(type(n) is int and 0 < n < limit for n in making):
        return False
    if set(making) & {current, previous, dropping}:
        return False
    # Layout 1 knows a folder by its name alone, and no ticket.
    if manifest["layout"] == 1 and any(name in manifest for name in ("folder", "inodes", "tickets", "unused")):
        return False
    # Which folder each number is, from when the engine made it or first took it as it was,
    # and the ticket of each folder that is given up.
    named = {str(number) for number in (current, previous, dropping, *making) if number}
    inodes, tickets = manifest.get("inodes", {}), manifest.get("tickets", {})
    if not isinstance(inodes, dict) or not set(inodes) <= named or not all(type(value) is int for value in inodes.values()):
        return False
    if not isinstance(tickets, dict) or not set(tickets) <= {str(number) for number in given_up(manifest)}:
        return False
    if not all(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{32}", value) for value in tickets.values()):
        return False
    if "unused" in manifest and (dropping is None or manifest["unused"] != dropping):
        return False
    if current is None:
        # A first start names its folder before it has any disks.
        return previous is None and dropping is None and size == 0
    for number in (current, previous, dropping):
        if number is not None and (type(number) is not int or not 0 < number < limit):
            return False
    if previous is not None and previous >= current:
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


def read(instance, *, confirming=None, taking=False):
    """The state word, the manifest if it is readable, and the reason for damage.
    `taking` is for `adopt` alone: it looks at everything but which folder each one is."""
    return look(instance, confirming=confirming, taking=taking)[:3]


def look(instance, *, confirming=None, taking=False):
    """What `read` gives, and what `state` adds to the reason: the name of a folder that is
    left over, if it is there to be seen, or the numbers of the releases whose folders are
    not the ones on record."""
    instance = opened(instance)
    if (instance / "disks.manifest").exists() or (instance / "userdata.img").exists():
        return "old-layout", None, None, None
    folders = {path.name for path in instance.glob("disks-*")}
    text = manifest_bytes(instance)
    if text is None:
        return ("damaged", None, "no-manifest", None) if folders else ("none", None, None, None)
    try:
        manifest = json.loads(text)
        if type(manifest["layout"]) is not int:
            return "damaged", None, "manifest", None
        if manifest["layout"] not in (1, LAYOUT):
            return "new-layout", None, None, None
        if not valid_manifest(manifest):
            return "damaged", None, "manifest", None
    except (ValueError, KeyError, TypeError):
        return "damaged", None, "manifest", None
    current, previous = manifest["current"], manifest["previous"]
    # A repeated confirmation only acknowledges the published manifest.
    if confirming is not None and confirming == current and previous is None:
        return "confirmed", manifest, None, None
    named = [number for number in (current, previous) if number]
    own = instance.lstat()
    replaced = "damaged", None, "replaced-disks", (current, previous)
    # The instance's own folder is the one on record, in every state of the manifest:
    # also when a first start has not got through yet.
    if not taking and manifest["layout"] != 1 and "folder" in manifest and manifest["folder"] != own.st_ino:
        return replaced
    for number in named:
        if not whole(disks(instance, number), manifest["data_size"]):
            return "damaged", None, "disks", None
    # Each release's folder has to be the one on record too. A copy or a restore has
    # other folders, whole or in part, and only `adopt` takes those. The older layout has
    # no record: its one release is taken by the first operation that goes ahead, and
    # with two nobody can say which is whose.
    if manifest["layout"] == 1:
        on_record = previous is None
    else:
        on_record = manifest.get("folder") == own.st_ino and all(recorded(instance, manifest, number) for number in named)
    if named and not taking and not on_record:
        return replaced
    # During cleanup a folder that the manifest gives up can still exist. The manifest
    # names exactly which ones may go away while a reader is inspecting the others.
    for number in given_up(manifest):
        retired = disks(instance, number)
        try:
            if not stat.S_ISDIR(retired.lstat().st_mode):
                return "damaged", None, "unknown-disks", None
        except FileNotFoundError:
            pass
        folders.discard(retired.name)
    if folders != {"disks-%d" % number for number in named}:
        return "damaged", None, "unknown-disks", None
    # An older manifest calls disks unfinished that Android has run from.
    if any(marked(instance, number) for number in manifest.get("making", [])):
        return "damaged", None, "unknown-disks", None
    # A folder that the manifest gives up and that nothing lets go stays, and nothing
    # starts until somebody has looked at it.
    if not taking:
        left = leftover(instance, manifest)
        if left is not None:
            # The name is for a person to look for, so it has to be there now.
            return "damaged", None, "leftover-disks", left if seen(instance, left) else None
    if current is None:
        return "none", manifest, None, None
    return ("pending" if previous else "confirmed"), manifest, None, None


def marked(instance, number):
    """Whether Android may have run from `disks-<number>`. Every doubt says yes,
    except a folder that nobody can open or search (mode 0400), which is left over."""
    try:
        folder = disks(instance, number).opened()
    except (FileNotFoundError, PermissionError):
        return False
    except OSError:
        return True
    with folder:
        try:
            (folder / "started").lstat()
        except (FileNotFoundError, PermissionError):
            return False
        except OSError:
            pass
        return True


def seen(instance, name):
    """Whether something has `name` in the instance at this moment."""
    try:
        (instance / name).lstat()
    except OSError:
        return False
    return True


def unnamed(number):
    """The name that a release's folder has while it is being made: one that nobody finds
    by its number, and that the manifest still leads to."""
    return ".disks-%d.new" % number


def unfinished(instance, name):
    """The name for an unfinished copy of `name` in the instance: that with ".partial", or
    with the first number after it that is free. A command that was cut off can have left
    such a file. It stays where it is, because the command that comes now may be refused,
    and then it has removed nothing. `tidy` takes those files away once a command goes
    through. Something else under the name, such as a link, is in the way."""
    partial, at = instance / (name + ".partial"), 0
    while True:
        try:
            if not stat.S_ISREG(partial.lstat().st_mode):
                return partial
        except FileNotFoundError:
            return partial
        at += 1
        partial = instance / ("%s.partial.%d" % (name, at))


def tidy(instance):
    """Removes the unfinished copies that commands left when they were cut off. Only a
    command that goes through does this."""
    for path in instance.iterdir():
        if re.fullmatch(r"(%s|%s|%s)\.partial(\.\d+)?" % (re.escape(MANIFEST), re.escape(TICKET), IDENTITY), path.name):
            if stat.S_ISREG(path.lstat().st_mode):
                path.unlink()


def new_ticket():
    return os.urandom(16).hex()


def seed_of(instance):
    """The instance's seed, or None if it has none. A file that holds anything else is none:
    another length, other digits, or all zeros. The start that goes ahead writes a new one
    over it, and the engine says so in its log. Something under the name that is no file is
    not the engine's, and is in the way."""
    try:
        found = (instance / IDENTITY).lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(found.st_mode):
        raise OSError("io: %s in the instance is not a file. Move it away" % IDENTITY)
    try:
        with (instance / IDENTITY).open("rb") as file:
            if os.fstat(file.fileno()).st_nlink != 1:
                raise OSError("must be a regular file without links")
            # Read through the expected newline and check for a trailing byte.
            text = file.read(66)
    except OSError as error:
        raise OSError("io: %s in the instance: %s" % (IDENTITY, error)) from error
    whole = re.fullmatch(rb"[0-9a-f]{64}\n", text) and text != b"0" * 64 + b"\n"
    return text[:64].decode() if whole else None


def seed_file(instance):
    """Whether a file is under the seed's name, whatever is in it."""
    try:
        return stat.S_ISREG((instance / IDENTITY).lstat().st_mode)
    except FileNotFoundError:
        return False


def write_seed(instance, seed):
    """A new seed on the disk, whole or not at all: from the system's random numbers, and
    from nothing of this Mac. A failure names the file."""
    try:
        partial = unfinished(instance, IDENTITY)
        with partial.open("x") as file:
            file.write(seed + "\n")
            file.flush()
            os.fsync(file.fileno())
        partial.rename(instance / IDENTITY)
        sync(instance)
    except OSError as error:
        raise OSError("io: %s in the instance: %s" % (IDENTITY, error)) from error


def issue(instance, folder, ticket):
    """Puts a ticket into a release's folder, which is open: the value that the manifest
    names when it gives the folder up. It is written and synced beside the folder, comes
    into it by one rename, and the folder is synced before this returns, so no manifest
    names a ticket that a power cut could still take away."""
    partial = unfinished(instance, TICKET)
    with partial.open("x") as file:
        file.write(ticket + "\n")
        file.flush()
        os.fsync(file.fileno())
    partial.rename(folder / TICKET)
    sync(folder)


def spend(folder):
    """Makes a folder's ticket worth nothing, for good, before anything uses the folder.
    Whatever a manifest says afterwards, from wherever it comes back, nothing that is
    written there from now on can be removed by it."""
    try:
        found = (folder / TICKET).lstat()
    except FileNotFoundError:
        return
    if stat.S_ISREG(found.st_mode) and found.st_size == 0:
        return
    with (folder / TICKET).open("r+b") as file:
        file.truncate(0)
        os.fsync(file.fileno())
    sync(folder)


def ticketed(folder, ticket):
    try:
        with (folder / TICKET).open("rb") as file:
            return file.read(128) == (ticket + "\n").encode()
    except OSError:
        return False


def permit(instance, manifest, number, name):
    """Looks for the evidence that a folder may go, on both sides and fresh: `manifest` is
    this instance's, by the folder that it names as its own, and lists the number with a
    ticket and with the folder's inode. The folder under `name` is that one, on the instance's own volume, and holds the same ticket. A going back that nobody
    asked for also needs that still nothing has run from the disks.

    Gives "gone", "other" for what is no folder, or "granted" or "denied" with the folder."""
    try:
        folder = (instance / name).opened()
    except FileNotFoundError:
        return "gone", None
    except OSError as error:
        # Something else has the name, or a folder that nobody can open: whatever is in
        # it, nothing here shows that it may go.
        if error.errno in (errno.ELOOP, errno.ENOTDIR, errno.EACCES):
            return "other", None
        raise
    making = number in manifest.get("making", [])
    found, own = folder.lstat(), instance.lstat()
    inode = manifest.get("inodes", {}).get(str(number))
    # A folder goes on record while it is still empty, and gets its ticket after that.
    # So one without a record has nothing in it that is ours.
    on_record = inode is not None and found.st_ino == inode
    ticket = manifest.get("tickets", {}).get(str(number))
    try:
        (folder / "started").lstat()
        unmarked = False
    except FileNotFoundError:
        unmarked = True
    except OSError:
        unmarked = False
    granted = ((making or manifest.get("dropping") == number) and manifest.get("folder") == own.st_ino
               and found.st_dev == own.st_dev and on_record and ticket is not None and ticketed(folder, ticket)
               and (manifest.get("unused") != number or unmarked))
    return ("granted" if granted else "denied"), folder


def names_of(manifest, number):
    """The names under which a folder that the manifest gives up can be."""
    names = ["disks-%d" % number]
    if number in manifest.get("making", []):
        names.append(unnamed(number))
    return names


def leftover(instance, manifest):
    """A folder that the manifest gives up and that is still there with something in it,
    without the evidence that lets it go: the name under which it was found. If more than
    one stands in the way, this is the one with the lowest number, whether it was being
    made or was given up, and with `disks-<n>` before the name that a folder has while it
    is made."""
    for number in sorted(given_up(manifest)):
        for name in names_of(manifest, number):
            kind, folder = permit(instance, manifest, number, name)
            try:
                if kind == "other":
                    return name
                if kind == "denied":
                    try:
                        empty = not folder.iterdir()
                    except PermissionError:
                        empty = False
                    if not empty:
                        # An engine that makes the folder at this moment puts its ticket there
                        # between the two looks, so the first is not the last word.
                        again, other = permit(instance, manifest, number, name)
                        if other is not None:
                            other.close()
                        if again in ("denied", "other"):
                            return name
            finally:
                if folder is not None:
                    folder.close()
    return None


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
    """Every release that stays is where the record says."""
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
    own = not isinstance(instance, Folder)
    try:
        instance = instance if isinstance(instance, Folder) else private_directory(instance)[0]
    except FileNotFoundError:
        return "state=none clone=" + os.environ.get("SMOKE_CLONE", "yes")
    try:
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
    finally:
        if own:
            instance.close()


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
    kind, manifest, reason, detail = look(instance)
    clone = os.environ.get("SMOKE_CLONE", "yes")
    if kind == "none":
        return "state=none clone=" + clone
    if manifest is None:
        line = "state=" + kind + (" reason=" + reason if reason else "")
        if reason == "leftover-disks" and detail is not None:
            # Which folder it is, as it is named there, so that an app can show the person.
            line += " leftover=" + detail
        if reason == "replaced-disks":
            # The releases as the manifest names them: whoever asks twice sees a change.
            line += "".join(" %s=%d" % (name, number) for name, number in zip(("current", "previous"), detail) if number)
        return line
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


# Whether the disk gives up at the sync of an instance's folder, as a test or the UI driver says.
SYNC_FAILS = False
# The same for a release's folder: what a ticket's rename and the started mark wait for.
RELEASE_SYNC_FAILS = False


def sync(folder):
    """Puts a folder's names on the disk for good."""
    if isinstance(folder, Folder):
        if RELEASE_SYNC_FAILS if folder.release else SYNC_FAILS:
            raise OSError("the folder cannot be synced")
        folder.sync()
        return
    with folder.opened() as opened_folder:
        sync(opened_folder)


def save(instance, manifest):
    """One rename, so a crash leaves the old state or the new one. The rename may be done
    and only the sync after it fail. Then everybody reads the change, so it counts, and
    `clear_retired` removes nothing before a sync has worked."""
    put_manifest(instance, json.dumps(manifest).encode())


def put_manifest(instance, text):
    instance = opened(instance)
    # A file that an earlier save left behind stays. Anything else under the name, such
    # as a link, is not this engine's: it stays too, and so does what it leads to.
    partial = unfinished(instance, MANIFEST)
    with partial.open("xb") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    partial.rename(instance / MANIFEST)
    try:
        sync(instance)
    except OSError:
        if manifest_bytes(instance) != text:
            raise



def private_directory(path, *, create=False):
    """Opens `path` as a real private folder owned by this user, creating it with mode 0700
    when `create` is true. Returns `(folder, created)`."""
    created = False
    try:
        folder = Folder.open(path)
    except FileNotFoundError:
        if not create:
            raise
        target = Path(path)
        parent = target.parent
        if str(parent) not in ("", "."):
            parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        try:
            os.mkdir(target, 0o700)
            created = True
        except FileExistsError:
            pass
        folder = Folder.open(target)
    try:
        folder.check_private()
    except BaseException:
        folder.close()
        raise
    return folder, created


class Held:
    """An instance's folder, open: first to look at, then with the instance's two locks,
    on the folder itself and on vm.lock. A restore replaces vm.lock, and the folder's lock
    goes along when the folder moves. Whoever has this reaches the instance through
    `inside`, and never again by its path."""

    def __init__(self, instance, *, create=False):
        # The one use of the path. Its last name has to be the folder and no link to one.
        self.path = instance
        self.folder = self.file = None
        self.disks = {}
        self.new_seed = None
        # Whether this command made vm.lock or the folder itself, and whether it went ahead:
        # one that is refused leaves the instance as it found it.
        self.made = self.ahead = self.created = self.begun = False
        try:
            opened_folder, self.created = private_directory(instance, create=create)
        except FileNotFoundError:
            raise Refusal(81, "instance", "none") from None
        self.folder, opened_folder.owned = opened_folder.fd, False

    def close(self):
        """Lets go of both locks and any open release folders. A lock file or folder made by
        a command that did not go ahead goes first."""
        self.refused()
        self.remove_created()
        for disk in self.disks.values():
            disk.close()
        self.disks.clear()
        if self.file is not None:
            os.close(self.file)
            self.file = None
        if self.folder is not None:
            os.close(self.folder)
            self.folder = None

    def remove_created(self):
        """Removes an empty instance folder made by a start that did not go ahead."""
        if not (self.created and not self.ahead and self.folder is not None):
            return
        self.created = False
        path = Path(self.path)
        above, name = path.parent, path.name
        if not name:
            return
        try:
            above_fd = os.open(os.fspath(above) or ".", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        except OSError:
            return
        try:
            found = os.lstat(name, dir_fd=above_fd)
            if same(Folder(self.folder, owned=False), found):
                os.rmdir(name, dir_fd=above_fd)
        except OSError:
            pass
        finally:
            os.close(above_fd)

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
        try:
            self.file = os.open("vm.lock", os.O_WRONLY | os.O_CREAT | os.O_EXCL | OPEN, 0o600, dir_fd=self.folder)
            self.made = True
        except FileExistsError:
            self.file = os.open("vm.lock", os.O_WRONLY | OPEN, dir_fd=self.folder)
        try:
            found = os.fstat(self.file)
            if not stat.S_ISREG(found.st_mode) or found.st_nlink != 1:
                raise OSError("vm.lock: must be a regular file without links")
            self.wait(self.file)
        except BaseException:
            self.refused()
            raise

    def refused(self):
        """The command did not get through. A vm.lock that it made itself goes again,
        while the folder's lock is still held."""
        if self.made and not self.ahead and self.folder is not None:
            self.made = False
            try:
                os.unlink("vm.lock", dir_fd=self.folder)
            except OSError:
                pass

    @staticmethod
    def wait(file):
        for _ in range(20):
            try:
                return fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                sleep(0.005)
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
        held.ahead = True
    except BaseException:
        held.close()
        raise
    return held


def refuse_unusable(instance, needs_instance=False, key=False, shown=None):
    """Before the lock, which makes vm.lock: an instance that is refused stays as it is.
    With `key`, an instance made with another one is refused here too."""
    kind, manifest, reason = read(instance)
    unusable(kind, reason)
    if needs_instance and kind == "none":
        raise Refusal(81, "instance", "none")
    if key is not False and manifest is not None and manifest["current"]:
        key_matches(instance, manifest, key, shown)


# The engine's own word for a folder that is not the one on record.
WORDS = {"replaced-disks": "replaced", "leftover-disks": "leftover"}


def unusable(kind, reason=None):
    if kind in ("old-layout", "new-layout", "damaged"):
        raise Refusal(81, "instance", WORDS.get(reason, kind))



def begin_folder(instance, manifest):
    """Names a new folder in the manifest as one that is being made, with its ticket,
    before it is there. Then makes it under a name of its own, puts on record which folder
    it is while it is empty, puts the ticket in, and gives it its name. Whatever ends the
    run, the gate finds both sides of what was made, and takes nothing for it that is not
    the folder on record."""
    number, ticket = free_number(instance, manifest), new_ticket()
    forget_absent(instance, manifest)
    manifest.update(next=number + 1, making=sorted([*manifest.get("making", []), number]),
                    layout=LAYOUT, folder=instance.lstat().st_ino)
    manifest.setdefault("tickets", {})[str(number)] = ticket
    manifest.setdefault("inodes", {})
    save(instance, manifest)
    # A name that something else has is an error. What has it is not this run's: it
    # has no ticket.
    private, name = instance / unnamed(number), disks(instance, number)
    private.mkdir()
    folder = private.opened()
    if folder.iterdir():
        raise FileExistsError(errno.EEXIST, "another folder than the one just made", private.name)
    manifest["inodes"][str(number)] = folder.lstat().st_ino
    save(instance, manifest)
    issue(instance, folder, ticket)
    if name.exists():
        raise FileExistsError(errno.EEXIST, "another folder has the name", name.name)
    private.rename(name)
    return number, folder


def forget_absent(instance, manifest):
    """Takes off the manifest every folder that it gives up and that is not there, under
    neither of its names. Whoever writes a manifest does this first. A folder that comes
    under such a name afterwards need not be the one that went: it can be somebody else's,
    with their data in it. So it is on no record then, the instance is damaged, and
    nothing removes it."""
    for number in given_up(manifest):
        if not any(seen(instance, name) for name in names_of(manifest, number)):
            left = unlisted(manifest, number)
            manifest.clear()
            manifest.update(left)


def free_number(instance, manifest):
    """The number of the next folder: the first whose name for a folder that is being made
    is free. A folder can be under such a name that no manifest names any more, when
    somebody put an older manifest back. It is not this run's, so it stays, and its number
    is not used."""
    number = manifest["next"]
    while (instance / unnamed(number)).exists():
        number += 1
    return number


def undo(instance, number, before):
    """Takes back what a command did that did not get through: the gate removes the
    folder `number`, which it made, and the manifest is again, byte for byte, what it was
    before. So a command that is refused leaves nothing behind, also not a number that is
    used up or a newer layout, and takes nothing with it: what an earlier command left is
    still there, and still listed. If the folder does not go, the manifest keeps listing it."""
    try:
        sync(instance)
        if gate(instance, number) is not None:
            return
        if before is None:
            (instance / MANIFEST).unlink()
        else:
            put_manifest(instance, before)
        sync(instance)
    except (OSError, Refusal):
        pass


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


BCB_SIZE = 2048


def clear_recovery_request(folder):
    """Drops a recovery request left on misc.img before Android runs, as the first write to
    a disk of the release, after `begin`."""
    try:
        with (folder / "misc.img").open("rb") as disk:
            bcb = disk.read(BCB_SIZE)
    except OSError:
        return
    if len(bcb) != BCB_SIZE or not bcb[:32].split(b"\0", 1)[0].startswith(b"boot-recovery"):
        return
    with (folder / "misc.img").open("r+b") as disk:
        disk.write(bytes(BCB_SIZE))
        disk.flush()
        os.fsync(disk.fileno())


def prepare(instance, images, key, label, size_gib, minimum=0):
    """Prepares and locks an instance for a start, without changing an existing instance.
    A first start makes its disks before it can verify them, and takes them back if it is
    refused. Returns `(held, manifest, migrated)` with `held.disks` open for the live releases."""
    label = disk_label(label)
    held = Held(instance, create=True)
    try:
        with held.inside() as place:
            # Before the lock, which makes vm.lock: an instance that is refused stays as it is.
            refuse_unusable(place, key=key, shown=instance)
            held.take()
            # Read or generate the seed before a first start can create disks.
            # Only begin() may install it.
            if seed_of(place) is None:
                held.new_seed = os.urandom(32).hex()
            kind, manifest, reason = read(place)
            unusable(kind, reason)
            if manifest is not None and manifest["current"]:
                key_matches(place, manifest, key, instance)
            migrated = manifest is not None and migrate(place, manifest)
            if kind == "none":
                for name in SYSTEM:
                    if not (images / name).is_file() or (images / name).stat().st_size == 0:
                        raise Refusal(78, "verified boot: " + name.removesuffix(".img"), "missing")
                before = manifest_bytes(place)
                if manifest is None:
                    manifest = dict(layout=LAYOUT, current=None, previous=None, next=1, data_size=0,
                                    folder=place.lstat().st_ino, inodes={})
                migrated = False
                number = free_number(place, manifest)
                try:
                    number, folder = begin_folder(place, manifest)
                    try:
                        copy_system(images, folder)
                        release = verified_release(folder, minimum)
                        size = size_gib << 30
                        for name in DATA:
                            data_disk(folder / name, size if name == "userdata.img" else 1 << 20)
                        made = unlisted(manifest, number)
                        made.update(current=number, attempts=0, labels={str(number): label},
                                    vbmeta={str(number): vbmeta_digest(folder)},
                                    boot="green" if key else "orange", key=digest(key) if key else None,
                                    rollback=release["rollback"], data_size=size)
                        made["inodes"][str(number)] = manifest["inodes"][str(number)]
                        save(place, made)
                    finally:
                        folder.close()
                except Exception:
                    undo(place, number, before)
                    raise
                manifest = made
            # Both folders of this start stay open to the engine, the one from before an
            # update too. Each name has to lead to the folder that is on record.
            in_place(place, manifest)
            held.disks = {number: disks(place, number).opened()
                          for number in (manifest["current"], manifest["previous"]) if number}
            return held, manifest, migrated
    except BaseException:
        held.close()
        raise


def verify(held, manifest, minimum=0):
    """Verifies the release that will start, from the open folder, before `begin` alters
    anything in the instance."""
    current = manifest["current"]
    with held.inside() as place:
        return installed_release(place, manifest, current, minimum, folder=held.disks[current])


def begin(held, manifest, migrated, release):
    """Everything a start writes to an existing instance, once nothing refuses it any more:
    an older manifest is written anew, retired folders go, the ticket is emptied, the
    started mark and attempt count are saved, and any recovery request on misc.img is
    dropped before Android runs."""
    current = manifest["current"]
    folder = held.disks[current]
    with held.inside() as place:
        # The record first: the gate goes by the manifest that is on the disk.
        if migrated:
            save(place, manifest)
        clear_retired(place, manifest)
        spend(folder)
        held.ahead = True
        pending = bool(manifest["previous"])
        # A failed write has not started Android or used an update attempt.
        if held.new_seed is not None:
            write_seed(place, held.new_seed)
            held.new_seed = None
        (folder / "started").touch()
        sync(folder)
        if pending:
            # Right before Android runs. The engine takes a confirm only once this is on
            # the disk.
            manifest["attempts"] += 1
            save(place, manifest)
        held.begun = True
    clear_recovery_request(folder)
    if release["behaviour"] == "crash":
        raise Refusal(70, "vcpu", None, "a virtual CPU stopped")
    if release["behaviour"] == "wipe":
        if pending:
            raise Refusal(82, "android", "wipe", "Android asked to erase its data")
        raise Refusal(76, "android", None, "Android asked for a factory reset")
    # Android notes on its data disk which release last opened it.
    with (folder / "userdata.img").open("r+b") as disk:
        disk.write(("opened by %s\n" % manifest["labels"][str(current)]).encode().ljust(64))
    return pending


def start(instance, images, key, label, size_gib, minimum=0):
    """What `cuttlefish` does before Android runs. Returns the lock, the facts of
    the release that starts and whether an update waits."""
    held, manifest, migrated = prepare(instance, images, key, label, size_gib, minimum)
    try:
        release = verify(held, manifest, minimum)
        pending = begin(held, manifest, migrated, release)
        return held, release, pending
    except BaseException:
        held.close()
        raise


def unlisted(manifest, number):
    """A copy of the manifest that gives `number` up no longer, as a folder that is made or
    as one that is gone."""
    left = json.loads(json.dumps(manifest))
    if number in left.get("making", []):
        left["making"].remove(number)
        if not left["making"]:
            del left["making"]
    elif left.get("dropping") == number:
        del left["dropping"]
        left.pop("unused", None)
    for name in ("inodes", "tickets"):
        left.get(name, {}).pop(str(number), None)
    if not left.get("tickets", True):
        del left["tickets"]
    return left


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
    """What is in a folder that is given up, looked at before any of it goes."""
    try:
        if stat.S_ISDIR(folder.lstat().st_mode):
            return list(folder.iterdir())
    except OSError:
        pass
    if guarded:
        raise Refusal(80, "update", "not-unused", "cannot check the disks")
    raise Refusal(81, "instance", "damaged")


def on_disk(instance):
    """The manifest as it is on the disk now, if it is one of this layout's."""
    try:
        manifest = json.loads(manifest_bytes(instance) or b"")
        return manifest if manifest["layout"] in (1, LAYOUT) and valid_manifest(manifest) else None
    except (ValueError, KeyError, TypeError):
        return None


def gate(instance, number):
    """The gate: the one function that unlinks or removes anything in a release's folder.
    Whatever gives a folder up comes through here: a confirm, a going back, asked for or
    not, the clearing up after a start or an update that did not get through, and all of
    those again when a later start picks them up after it was cut off.

    It takes nobody's word. It reads the manifest from the disk, and removes the folder
    only on the evidence of `permit`, looked at again right before each file that goes:
    the folder is the one that is open and still has its name, its ticket is there, and
    the releases that stay are where the record says. The ticket goes last, so that what
    is left half emptied can still be finished. Without the evidence only an empty folder
    goes, by a call that takes nothing else.

    Gives None when the folder is gone, and otherwise why it stays."""
    manifest = on_disk(instance)
    if manifest is None or number not in given_up(manifest):
        return "the manifest on the disk does not give it up"

    def stays():
        return all(recorded(instance, manifest, release) for release in (manifest["current"], manifest["previous"]) if release)

    for name in names_of(manifest, number):
        kind, folder = permit(instance, manifest, number, name)
        try:
            if kind == "gone":
                continue
            if kind == "other":
                return "%s is no folder that can be opened" % name
            if kind == "denied":
                try:
                    (instance / name).rmdir(stays)
                except (OSError, Left):
                    return "%s is not the folder that this instance gave up, or has lost its ticket" % name
                continue

            def granted():
                try:
                    found = (instance / name).lstat()
                except OSError:
                    return False
                if not same(folder, found) or not stays():
                    return False
                now, other = permit(instance, manifest, number, name)
                try:
                    return now == "granted" and other.lstat().st_ino == folder.lstat().st_ino
                finally:
                    if other is not None:
                        other.close()

            # The ticket is on the disk for good before the first file goes.
            sync(folder)
            # In an order that no volume decides: the disks and images by their names, then
            # the mark that Android ran, then the ticket. So a folder that still has all its
            # disks still says whether they were used.
            names = sorted(path.name for path in retirement_files(instance / name))
            entries = [entry for entry in names if entry not in ("started", TICKET)] + [entry for entry in ("started",) if entry in names] + [TICKET]
            try:
                for entry in entries:
                    (folder / entry).unlink(granted)
            except Left:
                return "%s changed while it was removed" % name
            try:
                (instance / name).rmdir(lambda: stays() and same(folder, (instance / name).lstat()))
            except Left:
                return "%s or a release that stays is not where the record says, so it stays" % name
        finally:
            if folder is not None:
                folder.close()
    return None


def clear_retired(instance, manifest):
    """Has the gate remove the folders that `manifest` gives up, and then says so. Not
    before that manifest is on the disk for good: it may have come by a rename whose sync
    failed, and the one from before needs these folders. What the gate leaves stays in the
    manifest, so that `state` can say so."""
    # Whoever calls this goes through: what unfinished copies are left go too.
    tidy(instance)
    if not given_up(manifest):
        return
    sync(instance)
    left = manifest
    try:
        for number in given_up(manifest):
            why = gate(instance, number)
            if why is not None:
                raise Refusal(81, "instance", "leftover", why + ". It was not removed")
            left = unlisted(left, number)
        sync(instance)
        save(instance, left)
    except OSError as error:
        raise Refusal(81, "instance", "damaged", str(error)) from error
    manifest.clear()
    manifest.update(left)


def publish_retirement(instance, manifest, number, *, guarded=False, folder=None):
    """Gives a folder up: it gets its ticket before the manifest says so. The gate needs
    both, and nothing else makes them. `folder` is the one that an engine has had open
    since its start. `guarded` is a going back that nobody asked for, and the manifest says
    so: the gate looks again for a mark that Android ran, now and whenever it goes on."""
    retirement_files(disks(instance, number), guarded=guarded)
    ticket = new_ticket()
    if folder is not None:
        issue(instance, folder, ticket)
    else:
        with disks(instance, number).opened() as opened_folder:
            issue(instance, opened_folder, ticket)
    del manifest["labels"][str(number)]
    del manifest["vbmeta"][str(number)]
    manifest["dropping"] = number
    manifest.setdefault("tickets", {})[str(number)] = ticket
    if guarded:
        manifest["unused"] = number
    save(instance, manifest)


def try_clear_retired(instance, manifest):
    """Confirmation or revert is final. The next start can retry cleanup."""
    try:
        clear_retired(instance, manifest)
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
        if not begun or (held is not None and not held.begun):
            raise ValueError("Android has not started from these disks yet")
        if not reached_data:
            raise ValueError("no data milestone: Android has not said that it reached its data. "
                             "An image that sends no milestones never does")
        if unsaved:
            raise OSError("No space left on device")
        release = installed_release(instance, manifest, number)
        old = manifest["previous"]
        manifest.update(previous=None, attempts=0, rollback=release["rollback"])
        publish_retirement(instance, manifest, old, folder=getattr(held, "disks", {}).get(old))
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
            refuse_unusable(place, needs_instance=True, key=key, shown=instance)
            held.take()
            try:
                make_update(place, images, key, label, minimum, shown=instance)
            except BaseException:
                held.refused()
                raise
        held.ahead = True
        return changed(held)


def make_update(instance, images, key, label, minimum, shown=None):
    """What can refuse an update without a look at the images comes before the first
    change. The images are verified as the copy that the instance keeps, and an update
    that is refused then takes back what it made, to the last byte."""
    kind, manifest, reason = read(instance)
    unusable(kind, reason)
    if kind == "none":
        raise Refusal(81, "instance", "none")
    if manifest["boot"] != "green":
        raise Refusal(80, "update", "developer")
    key_matches(instance, manifest, key, shown)
    if kind == "pending":
        raise Refusal(80, "update", "pending", "confirm the update that waits or go back")
    if os.environ.get("SMOKE_CLONE", "yes") == "no":
        raise Refusal(80, "update", "no-clone", "the volume can't clone files")
    migrate(instance, manifest)
    current = manifest["current"]
    for name in SYSTEM:
        if not (images / name).is_file() or (images / name).stat().st_size == 0:
            raise Refusal(78, "verified boot: " + name.removesuffix(".img"), "missing")
    if os.environ.get("SMOKE_SPACE") == "no":
        raise Refusal(80, "update", "no-space",
                      "needs %d bytes and 0 are free" % (2 << 30))
    in_place(instance, manifest)
    old = facts(disks(instance, current))
    # What earlier commands gave up stays until this one is through: an update that is
    # refused removes nothing either.
    before, number = manifest_bytes(instance), free_number(instance, manifest)
    print("checking the new images")
    try:
        number, folder = begin_folder(instance, manifest)
        try:
            copy_system(images, folder)
            print("cloning the data disks")
            with disks(instance, current).opened() as source:
                copy_data(source, folder)
            new = facts(folder)
            floor = max(minimum, manifest["rollback"])
            if new["rollback"] < floor:
                raise Refusal(78, "verified boot: vbmeta", "rollback",
                              "index %d is below %d" % (new["rollback"], floor))
            if int(new["android"]) < int(old["android"]) or any(
                    new["patch"][name] < old["patch"][name] for name in PATCH):
                raise Refusal(80, "update", "older", "a lower Android version or security patch")
            made = unlisted(manifest, number)
            made["inodes"][str(number)] = manifest["inodes"][str(number)]
            made.update(current=number, previous=current, attempts=0)
            made["labels"][str(number)] = label
            made["vbmeta"][str(number)] = vbmeta_digest(folder)
            save(instance, made)
        finally:
            folder.close()
    except Exception:
        undo(instance, number, before)
        raise
    # It is done. The next start clears up otherwise.
    try_clear_retired(instance, made)


def revert(instance, key, minimum=0, if_unstarted=None):
    """`update --revert`. The old folder is current again and the new one goes. Returns
    the new state line."""
    try:
        held = Held(instance)
    except OSError as error:
        if if_unstarted is None:
            raise
        raise Refusal(80, "update", "not-unused", str(error)) from error
    with held:
        with held.inside() as place:
            try:
                refuse_unusable(place, needs_instance=True, key=key, shown=instance)
                held.take()
            except (Refusal, OSError) as error:
                # Disks that nobody can judge are not certainly unused.
                damaged = isinstance(error, OSError) or error.word in ("damaged", "replaced", "leftover")
                if if_unstarted is None or not damaged:
                    raise
                why = str(error) if isinstance(error, OSError) else "cannot verify the pending disks"
                raise Refusal(80, "update", "not-unused", why) from error
            try:
                go_back(place, key, minimum, if_unstarted, shown=instance)
            except BaseException:
                held.refused()
                raise
        held.ahead = True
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
    with disks(instance, new).opened() as going:
        if if_unstarted is not None and started(going, manifest["attempts"]):
            raise Refusal(80, "update", "not-unused", "the current disks changed or may have been used")
        # From here on it goes ahead. The folder that goes gets its ticket, and the manifest
        # says with it whether the going back was asked for.
        migrate(instance, manifest)
        clear_retired(instance, manifest)
        manifest.update(current=old, previous=None, attempts=0)
        publish_retirement(instance, manifest, new, guarded=if_unstarted is not None, folder=going)
        try_clear_retired(instance, manifest)


def adopt(instance, key, minimum=0, copy=False):
    """`adopt`. Takes an instance as it is: puts its own folder and the folder of each
    release on record, whichever folders those are. Nothing else does that, and this only
    because somebody asked. It checks first what it can: the manifest against the folders
    that are there, every disk, the key, and the images of each release. Then each folder
    that the manifest names loses its ticket, before the record says so. A folder that the
    manifest had given up is on no record afterwards, and stays.

    With --copy the original instance can still run. Remove the seed of
    the copy after verification so its next start generates a new one.
    Moving or restoring an instance preserves its seed.
    Returns the state line."""
    with Held(instance) as held:
        with held.inside() as place:
            kind, manifest, reason = read(place, taking=True)
            unusable(kind, reason)
            if kind != "none":
                key_matches(place, manifest, key, instance)
            elif not is_held(place):
                # Whoever holds the instance comes first: a first start that is still at
                # work has no release yet, and is not "no instance".
                raise Refusal(81, "instance", "none")
            held.take()
            try:
                kind, manifest, reason = read(place, taking=True)
                unusable(kind, reason)
                if kind == "none":
                    raise Refusal(81, "instance", "none")
                key_matches(place, manifest, key, instance)
                folders = {}
                try:
                    for number in (manifest["current"], manifest["previous"]):
                        if number:
                            folder = disks(place, number).opened()
                            folders[str(number)] = folder
                            installed_release(place, manifest, number, minimum, folder=folder)
                    # All releases passed verification. A copy must lose the old
                    # seed before the manifest can identify it as this instance.
                    if copy and seed_file(place):
                        (place / IDENTITY).unlink()
                        sync(place)
                    for folder in folders.values():
                        spend(folder)
                    # Nor does a folder keep a ticket that the manifest had given up. One
                    # that is not there is not listed any more. A folder that cannot be opened
                    # or searched (mode 0400) is left as a leftover, on no record.
                    forget_absent(place, manifest)
                    for number in given_up(manifest):
                        for name in names_of(manifest, number):
                            try:
                                folder = (place / name).opened()
                            except OSError:
                                continue
                            with folder:
                                try:
                                    (folder / TICKET).lstat()
                                except (FileNotFoundError, PermissionError):
                                    continue
                                spend(folder)
                    manifest.update(layout=LAYOUT, folder=place.lstat().st_ino,
                                    inodes={number: folder.lstat().st_ino for number, folder in folders.items()})
                    manifest.pop("tickets", None)
                    manifest.pop("unused", None)
                    save(place, manifest)
                    tidy(place)
                finally:
                    for folder in folders.values():
                        folder.close()
            except BaseException:
                held.refused()
                raise
        held.ahead = True
        return changed(held)
