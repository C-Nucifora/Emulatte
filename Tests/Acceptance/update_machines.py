"""What update_model.py runs its steps on: the engine's own instance code, built for Linux
with update_model.rs in it, or the simulator of the UI smoke test."""

import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
from unittest.mock import patch

from update_model import KEY, LONG, MANIFEST, OTHER_KEY, release_tags

HERE = Path(__file__).resolve().parent


def build(engine, root):
    """Gives the program. `engine` is engine/hvf of a patched checkout. The stand-ins for the
    Mac's services are those of linux_instances.rs, and the engine's code is changed in the
    same few places as in test_linux_instances.py."""
    source = Path(engine) / "vmm/src"
    version = re.search(r'name = "libc"\nversion = "([^"]+)"', (Path(engine) / "Cargo.lock").read_text())[1]
    root.mkdir(parents=True, exist_ok=True)
    (root / "Cargo.toml").write_text(f"""
[package]
name = "update-model"
version = "0.1.0"
edition = "2024"
[lib]
path = "lib.rs"
[dependencies]
libc = "={version}"
[profile.test]
opt-level = 1
debug = false
""")
    shutil.copy(HERE / "linux_instances.rs", root / "lib.rs")
    shutil.copytree(source / "instance", root / "instance", dirs_exist_ok=True)
    for name in ("pause.rs", "sparse.rs", "machine.rs"):
        shutil.copy(source / name, root)
    code = (source / "instance.rs").read_text()
    code = code.replace("const O_CLOFORK: i32 = 0x0800_0000;", "const O_CLOFORK: i32 = 0;")
    code = code.replace("libc::__error()", "libc::__errno_location()")
    code = code.replace("libc::fclonefileat", "crate::copy_file")
    code = re.sub(r"(?ms)^fn clones\(.*?^}", "fn clones(_: &Folder) -> bool { true }", code)
    code = re.sub(r"(?ms)^fn copy_data\(.*?^}", "use crate::copy_data;", code)
    # What the engine says for people is of no use here, and there is a lot of it.
    code = re.sub(r"\beprintln!", "crate::quiet!", code)
    (root / "instance.rs").write_text(code)
    with open(root / "lib.rs", "a") as file:
        file.write("\n#[macro_export]\nmacro_rules! quiet { ($($t:tt)*) => { drop(format_args!($($t)*)) } }\n")
    shutil.copy(HERE / "update_model.rs", root / "instance/tests/model.rs")
    with open(root / "instance/tests.rs", "a") as file:
        file.write("\nmod model;\n")
    done = subprocess.run(["cargo", "test", "--lib", "--no-run", "--message-format=json"], cwd=root, env=os.environ,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if done.returncode:
        errors = [json.loads(line).get("message") or {} for line in done.stdout.splitlines() if line.startswith("{")]
        raise RuntimeError("".join(error.get("rendered") or "" for error in errors)[-6000:] + done.stderr[-3000:])
    return next(message["executable"] for message in map(json.loads, done.stdout.splitlines())
                if message.get("executable"))


class Files:
    """What a person does, on the files of a world."""

    def swap(self, one, other):
        one, other, aside = self.world / one, self.world / other, self.world.parent / "aside"
        here, there = one.exists(), other.exists()
        if here:
            one.rename(aside)
        if there:
            other.rename(one)
        if here:
            aside.rename(other)

    def copy(self, one, other):
        """A copy of an instance without vm.lock, as a backup that leaves locks out."""
        if (self.world / other).exists():
            shutil.rmtree(self.world / other)
        (self.world / other).mkdir(mode=0o700)
        for source in sorted((self.world / one).rglob("*")):
            target = self.world / other / source.relative_to(self.world / one)
            if source.is_dir():
                target.mkdir(mode=0o700)
            elif source.name != "vm.lock":
                self.copy_file(source, target)

    def copy_file(self, one, other):
        # The large disks have nothing after their first bytes.
        source, target = self.world / one, self.world / other
        with open(source, "rb") as old, open(target, "wb") as new:
            new.write(old.read(1 << 16))
            new.truncate(os.fstat(old.fileno()).st_size)
        target.chmod(0o600)

    def older(self, x):
        path = self.world / x / MANIFEST
        path.write_text(self.as_older(path.read_text().replace("\n", "\x1f")).replace("\x1f", "\n"))


class Engine(Files):
    moves = True  # `restore` makes new folders

    def __init__(self, program, root):
        self.root, self.world = root, root / "world"
        self.world.mkdir(mode=0o700)
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(root / "socket"))
            server.listen()
            server.settimeout(20)
            self.process = subprocess.Popen(
                [program, "instance::tests::model::serve", "--exact", "--nocapture"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                env={**os.environ, "UPDATE_MODEL_SOCKET": str(root / "socket"), "UPDATE_MODEL_ROOT": str(root), "TMPDIR": str(root)})
            self.connection, _ = server.accept()
        self.reader = self.connection.makefile("rb")

    def close(self):
        self.reader.close()
        self.connection.close()
        self.process.stdout.close()
        self.process.wait(20)

    def ask(self, command, more=b""):
        self.connection.sendall(command.encode() + b"\n" + more)
        size = self.reader.readline()
        if not size:
            raise RuntimeError(self.process.stdout.read().decode(errors="replace")[-3000:])
        return self.reader.read(int(size)).decode()

    def tree(self):
        return self.ask("tree")

    def restore(self, tree):
        tree = tree.encode()
        return self.ask(f"restore {len(tree)}", tree)

    @staticmethod
    def fixed():
        """Long words that are the same everywhere."""
        return ()

    def space(self, enough):
        self.ask(f"space {'yes' if enough else 'no'}")

    def do(self, command, cut=None, during=None):
        """The answers, first the command's and then those of `during`, and the number of changes."""
        if during:
            command = f"during {during[0]} {','.join(other.replace(' ', '+') for other in during[1])} {command}"
        elif cut is not None:
            command = f"cut {cut} {command}"
        first, *others = self.ask(command).split("\n")
        answer, changes = first.rsplit("\t", 1)
        return [answer, *(tuple(other.rsplit("\t", 1)) for other in others)], int(changes)

    @staticmethod
    def layout(manifest):
        return int(manifest.split("\x1f", 1)[0].rpartition(" ")[2])

    @staticmethod
    def normal(manifest, folder, rank):
        """The manifest without what differs between worlds that are alike."""
        lines, releases = [], {hashlib.sha256(tag.encode()).hexdigest(): place for tag, place in rank.items()}
        indexes = {tag.split(" ")[1]: place for tag, place in rank.items()}
        for line in manifest.split("\x1f"):
            words = line.split(" ")
            if words[0] in ("folder", "inode"):
                words[-1] = folder(words[-1])
            elif words[0] == "disks":
                words = [*words[:3], releases.get(words[3], "gone")]
            elif words[0] == "rollback":
                words[-1] = indexes.get(words[-1], "gone")
            elif words[:2] == ["state", "pending"]:
                words[2] = str(min(int(words[2]), 1))
            elif words[0] in ("end", "boot", "size"):
                continue
            lines.append(" ".join(words))
        return "\n".join(lines)

    @staticmethod
    def rename(manifest, inodes):
        """The manifest with other names for folders, and without a sum: `restore` writes it."""
        manifest = re.sub(r"((?:^|\x1f)(?:folder|inode \d+) )(\d+)", lambda found: found[1] + inodes.get(found[2], found[2]), manifest)
        return re.sub(r"\x1fend [0-9a-f]{64}", "\x1fend " + "0" * 64, manifest)

    @staticmethod
    def as_older(manifest):
        """The manifest as an engine before layout 2 wrote it: without `folder` and `inode`."""
        lines = [line for line in manifest.split("\x1f")[1:-1] if line.split(" ")[0] not in ("folder", "inode", "end")]
        text = "".join(line + "\x1f" for line in ["emulatte-instance 1", *lines])
        return text + f"end {hashlib.sha256(text.replace(chr(0x1f), chr(10)).encode()).hexdigest()}\x1f"


class Cut(BaseException):
    """Where the simulator is cut off."""


class Simulator(Files):
    """Tests/UISmoke/instances.py, cut off before any of the calls that change a file."""

    moves = True
    working = None

    def __init__(self, root):
        sys.path[:0] = [str(HERE.parent / "UISmoke")]
        import instances
        self.instances, self.root, self.world = instances, root, root / "world"
        self.world.mkdir(mode=0o700)
        self.left, self.made, self.other, self.held = None, 0, None, None
        for name in (KEY, OTHER_KEY):
            (root / name).write_bytes(name.encode())
        for name, tag in release_tags().items():
            _, index, android, system, vendor, boot = tag.split(" ")
            facts = f"{tag} android={android} system={system} vendor={vendor} boot={boot}"
            (root / "images" / name / "init_boot.img").write_text(facts)
            (root / "images" / name / "vbmeta.img").write_bytes(self.header(tag) + tag.encode())
        for name in ("open", "unlink", "mkdir", "rmdir", "rename"):
            real = getattr(instances.Name, name)
            real = getattr(real, "real", real)
            setattr(instances.Name, name, Simulator.counted(name, real))

    @staticmethod
    def fixed():
        """What its manifests call the releases, and the size of a data disk."""
        return (str(1 << 30), *(Simulator.digest(tag) for tag in release_tags().values()))

    @staticmethod
    def digest(tag):
        chain = ("vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img")
        return hashlib.sha256(b"".join(Simulator.header(tag) * (name == chain[0]) + tag.encode() for name in chain)).hexdigest()

    @staticmethod
    def header(tag):
        return b"AVB0" + bytes(108) + int(tag.split(" ")[1]).to_bytes(8, "big")

    @staticmethod
    def counted(name, real):
        def call(at, *more):
            self = Simulator.working
            if self and (name != "open" or (more or ("rb",))[0] != "rb"):
                if self.other and self.other[0] == self.made:
                    (_, does), self.other = self.other, None
                    does()
                if self.left is not None and self.made >= self.left:
                    raise Cut  # and each one after it, so that nothing is cleaned up
                self.made += 1
            return real(at, *more)
        call.real = real
        return call

    def close(self):
        self.do("stop")

    def tree(self):
        def entries(folder, parts):
            with os.scandir(folder) as paths:
                for entry in paths:
                    name = (*parts, entry.name)
                    yield not entry.is_dir(), name, entry
                    if entry.is_dir(follow_symlinks=False):
                        yield from entries(entry.path, name)

        rows = []
        for is_file, parts, entry in sorted(entries(self.world, ())):
            name, found = "/".join(parts), entry.stat(follow_symlinks=False)
            if not is_file:
                rows.append(f"{name}\td\t{found.st_ino}\t0\t")
                continue
            with open(entry.path, "rb") as file:
                head = file.read(4096).rstrip(b"\0")
            size = 0 if MANIFEST in entry.name else found.st_size
            head = (head[120:] if entry.name == "vbmeta.img" else head).decode().replace("\n", "\x1f")
            rows.append(f"{name}\tf\t0\t{size}\t{head}")
        return "".join(row + "\n" for row in rows)

    def restore(self, tree):
        self.do("stop")
        shutil.rmtree(self.world)
        self.world.mkdir(mode=0o700)
        inodes, rows = {}, []
        for line in tree.splitlines():
            name, kind, inode, size, head = line.split("\t")
            path = self.world / name
            if kind == "d":
                path.mkdir(mode=0o700)
                inodes[inode] = inode = str(path.stat().st_ino)
            elif MANIFEST in path.name:
                head = self.rename(head, inodes)
                path.write_text(head)
            else:
                with open(path, "wb") as file:
                    file.write((self.header(head) if head and path.name == "vbmeta.img" else b"")
                               + head.replace("\x1f", "\n").encode())
                    file.truncate(int(size))
            if kind == "f":
                path.chmod(0o600)
            rows.append("\t".join((name, kind, inode, size, head)) + "\n")
        return "".join(rows)

    def space(self, enough):
        os.environ["SMOKE_SPACE"] = "yes" if enough else "no"

    def do(self, command, cut=None, during=None):
        previous = Simulator.working
        heard, self.made, self.left, Simulator.working = [], 0, cut, self
        if during:
            # The holder cannot release its lock until other() returns.
            # Only skip the delay between lock attempts in these commands.
            @patch.object(self.instances, "sleep", lambda seconds: None)
            def other():
                made, held = self.made, self.held
                for one in during[1]:
                    before = self.tree()
                    self.held = None
                    answer = self.one(one.split(" "))
                    self.one(["stop"])
                    heard.append((answer, "same" if self.tree() == before else "changed"))
                self.made, self.held = made, held
            self.other = during[0], other
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                answer = self.one(command.split(" "))
        except Cut:
            if self.held:
                self.held.close()
            answer, self.held = "cut", None
        finally:
            self.left = self.other = None
            Simulator.working = previous
        return [answer, *heard], self.made

    def one(self, words):
        there, kind = self.instances, words[0]
        path = self.world / words[1] if len(words) > 1 else None
        try:
            if kind == "start":
                path.mkdir(mode=0o700, exist_ok=True)
                held, _, _ = there.start(path, self.root / "images" / words[2], self.root / words[3], "first", 1)
                self.held, left, self.left = held, self.left, None
                (number, folder), = [(number, held.disks[number]) for number in [max(held.disks)]]
                head = {name: (folder / name).read_bytes()[:64].rstrip(b"\0").decode() for name in ("metadata.img", "misc.img")}
                release = (folder / "boot.img").read_text().split(" ")[0]
                for name in ("userdata.img", "metadata.img", "misc.img"):
                    with (folder / name).open("r+b") as disk:
                        disk.write(words[4].encode().ljust(64, b"\0"))
                self.left = left
                # It wrote a note of its own into userdata.img already.
                return f"ok {number} {release}|{head['metadata.img']}|{head['metadata.img']}|{head['misc.img']}"
            if kind == "confirm":
                there.confirm(self.held.path, int(words[1]), self.held)
            elif kind == "asked":
                there.asked_to_stop(self.held.path, self.held)
            elif kind == "stop":
                if self.held:
                    self.held.close()
                self.held = None
            elif kind == "update":
                there.update(path, self.root / "images" / words[2], self.root / words[3], "next")
            elif kind == "revert":
                there.revert(path, self.root / words[2])
            elif kind == "guarded":
                there.revert(path, self.root / words[2], if_unstarted=int(words[3]))
            elif kind == "adopt":
                there.adopt(path, self.root / words[2], copy=words[3:] == ["copy"])
            elif kind == "save":
                self.copy_file(f"{words[1]}/{MANIFEST}", f"{words[1]}.{MANIFEST}")
            elif kind == "state":
                return there.state_line(path)
            elif kind == "move":
                files = len(list((self.world / words[1]).iterdir()))
                (self.world / words[1]).rename(self.world / words[2])
                return f"ok {files}"
            return "ok"
        except there.Refusal as refusal:
            return f"refused {refusal.word or refusal.code}"
        except FileNotFoundError as error:
            return "refused none" if not path or not path.exists() else f"refused io {error}"
        except (ValueError, OSError) as error:
            return f"refused {str(error).split(':')[0]}"
        except (TypeError, KeyError) as error:
            # Its folder went away in the middle of it. It has no answer for that.
            return f"refused crashed {type(error).__name__}"

    @staticmethod
    def layout(manifest):
        return json.loads(manifest)["layout"]

    @staticmethod
    def normal(manifest, folder, rank):
        try:
            made = json.loads(manifest)
        except ValueError:
            return "unfinished"
        releases = {Simulator.digest(tag): place for tag, place in rank.items()}
        indexes = {int(tag.split(" ")[1]): place for tag, place in rank.items()}
        for name in ("key", "boot", "data_size"):
            made.pop(name, None)
        if "folder" in made:
            made["folder"] = folder(str(made["folder"]))
        made["inodes"] = {number: folder(str(inode)) for number, inode in made.get("inodes", {}).items()}
        made["vbmeta"] = {number: releases.get(value, "gone") for number, value in made.get("vbmeta", {}).items()}
        made["attempts"], made["rollback"] = min(made.get("attempts", 0), 1), indexes.get(made.get("rollback"), "gone")
        return json.dumps(made, sort_keys=True)

    @staticmethod
    def rename(manifest, inodes):
        try:
            made = json.loads(manifest)
        except ValueError:
            return manifest
        if "folder" in made:
            made["folder"] = int(inodes.get(str(made["folder"]), made["folder"]))
        if "inodes" in made:
            made["inodes"] = {number: int(inodes.get(str(inode), inode)) for number, inode in made["inodes"].items()}
        return json.dumps(made)

    @staticmethod
    def as_older(manifest):
        made = json.loads(manifest)
        for name in ("folder", "inodes"):
            made.pop(name, None)
        return json.dumps({**made, "layout": 1})


class Remembered:
    """An engine that does each thing once. An operation on an instance has nothing to do with
    the other one, so what it did to an instance like this holds for every one like it. The
    worlds here are only text, and `engine` does what nobody has seen yet on real files.

    Alike means the same up to names: the inodes, whatever else is long and random, and what
    the starts wrote. The random sequences run without this, on whole worlds.

    A confirm is learnt as its start and the confirm, from the world before that start. What
    the start made at random, such as the instance's seed, is then made anew on the real
    files. It is the same thing as the one that the world has since the start, so the words
    of the world take its place: by where they are in the tree, after the start."""

    moves = False

    def __init__(self, engine):
        self.engine, self.known, self.next, self.runs = engine, {}, 10 ** 15, 0
        self.layout, self.normal, self.enough = engine.layout, engine.normal, True
        self.fixed = {hashlib.sha256(text.encode()).hexdigest() for text in (KEY, OTHER_KEY)} | {
            hashlib.sha256(tag.encode()).hexdigest() for tag in release_tags().values()} | set(engine.fixed())
        self.lines, self.running, self.like = {}, None, {}
        self.parts, self.rows = {}, {}
        self.last_tree, self.starting_lines, self.starting_states = None, {}, {}

    def shared_rows(self, rows):
        """Many operations leave most files alone. Keep one immutable copy of
        each distinct file row. replace() gets fresh lists for the live world."""
        for path, row in rows:
            item = path, tuple(row)
            yield self.rows.setdefault(item, item)

    def close(self):
        self.engine.close()

    # ---- the world as text: {path: [kind, inode, size, head]}

    def restore(self, tree):
        # Each step from a world starts with the same rows. Changes replace rows, so
        # the dictionary needs a fresh copy each time but its values can be shared.
        if tree is not self.last_tree:
            self.last_tree, self.starting_states = tree, {}
            self.starting_lines = {path: row for path, *row in (line.split("\t") for line in tree.splitlines())}
        self.lines = self.starting_lines.copy()
        self.running = None
        return tree

    def tree(self):
        rows = sorted(self.lines.items(), key=lambda row: (row[1][0] != "d", row[0].split("/")))
        return "".join("\t".join((path, *row)) + "\n" for path, row in rows)

    def fresh(self):
        self.next += 1
        return str(self.next)

    def part(self, x):
        """The rows of one instance, with its own name left out."""
        return [(path[1:], row) for path, row in sorted(self.lines.items()) if path[0] == x]

    def replace(self, x, rows):
        # A copy takes the place of an instance, and what somebody saved of it stays beside it.
        kept = any(path[:1] == "." for path, _ in rows)
        for path in [path for path in self.lines if path[0] == x and (kept or path[1:2] != ".")]:
            del self.lines[path]
        self.lines.update((x + path, row) for path, row in rows)

    def space(self, enough):
        self.enough = enough

    # ---- alike

    def alike(self, text, places):
        """The text with its long words as places, in the order in which they come."""
        places = dict(places)
        for word in LONG.findall(text):
            if word not in places and word not in self.fixed:
                places[word] = f"<{len(places)}>"
        return LONG.sub(lambda found: places.get(found[0], found[0]), text), places

    def do(self, command, cut=None, during=None):
        kind, *rest = command.split(" ")
        # A step often asks for the same state several times before it changes anything.
        checking = kind == "state" and cut is None and during is None and self.lines == self.starting_lines
        if checking and (command, self.enough) in self.starting_states:
            answer, changes = self.starting_states[command, self.enough]
            return [answer], changes
        if kind == "stop":
            self.running = None
            return ["ok"], 0
        if kind == "start":
            self.running = None
        x = self.running[0] if kind in ("confirm", "asked") else rest[0]
        rows = self.running[1] if kind in ("confirm", "asked") else self.part(x)
        before = [*self.running[2], command] if kind in ("confirm", "asked") else [command]
        commands = [" ".join("a" if word == x and at == 1 else word for at, word in enumerate(one.split(" "))) for one in before]
        text = "\n".join("\t".join((path, *row)) for path, row in rows)
        if text not in self.like:
            if len(self.like) > 5000:
                self.like.clear()
            # A sum is about the rest of the manifest and says nothing by itself.
            self.like[text] = self.alike(re.sub(r"\x1fend [0-9a-f]{64}", "\x1fend", text), {})
        part, places = self.like[text]
        part = self.parts.setdefault(part, part)
        asked, places = self.alike("\n".join(commands), places)
        during = during and (during[0], tuple(other.replace(f" {x}", " a") for other in during[1]))
        alike = part, asked, cut, self.enough, during
        if alike not in self.known:
            self.known[alike] = self.learn(rows, commands, cut, places, during)
        answer, heard, changes, result, made, carried = self.known[alike]
        if kind == "state":
            if checking:
                self.starting_states[command, self.enough] = answer, changes
            return [answer], changes
        actual = {place: word for word, place in places.items()}
        # What the commands before this one made is in the world already.
        now = dict(self.part(x)) if carried else {}
        for place, (path, column, at) in carried.items():
            words = LONG.findall(now[path][column]) if path in now else []
            if at < len(words):
                actual[place] = words[at]
        for place, sample in made.items():
            if place not in actual:
                # A 32-digit ticket or 64-digit seed can look like a decimal
                # inode. Keep the full width or the restored manifest fails.
                if sample.isdigit() and len(sample) not in (32, 64):
                    actual[place] = self.fresh()
                else:
                    actual[place] = hashlib.sha256(self.fresh().encode()).hexdigest()[:len(sample)]
        back = lambda text: re.sub(r"<n?\d+>", lambda found: actual[found[0]], text) if "<" in text else text
        self.replace(x, [(path, [back(word) for word in row]) for path, row in result])
        if kind == "start" and answer.startswith("ok"):
            self.running = x, rows, [command]
        elif kind == "asked":
            self.running = x, rows, before
        return [back(answer), *heard], changes

    def learn(self, rows, commands, cut, places, during):
        """Does it on real files, as the only instance there."""
        self.runs += 1
        tree = "".join("\t".join(("a" + path, *row)) + "\n" for path, row in sorted(rows, key=lambda row: (row[1][0] != "d", row[0].split("/"))))
        real = self.engine.restore(tree)
        folders = lambda text: [line.split("\t")[2] for line in text.splitlines() if "\td\t" in line]
        inodes = dict(zip(folders(real), folders(tree)))
        self.engine.space(self.enough)
        for command in commands[:-1]:
            self.engine.do(command)
        before = self.engine.tree() if commands[:-1] else ""
        replies, changes = self.engine.do(commands[-1], cut, during)
        after = self.engine.tree()
        self.engine.do("stop")
        for inode in [*folders(before), *folders(after)]:
            inodes.setdefault(inode, self.fresh())
        made = {}

        def place(word):
            if word in self.fixed:
                return word
            if word not in places and word not in made:
                made[word] = f"<n{len(made)}>"
            return places.get(word) or made[word]

        def rows(tree):
            for line in tree.splitlines():
                path, kind, inode, size, head = line.split("\t")
                if MANIFEST in path:  # also one that is not finished
                    head, size = self.engine.rename(head, inodes), "0"
                yield path[1:], [kind, inodes.get(inode, inode), size, head]
        # Where each long word was before the last command: the first place of each.
        was = {}
        for path, row in rows(before):
            for column, text in enumerate(row):
                for at, word in enumerate(LONG.findall(text)):
                    was.setdefault(word, (path, column, at))
        result = [(path, [LONG.sub(lambda found: place(found[0]) if found[0] != "0" * 64 else found[0], word) for word in row])
                  for path, row in rows(after)]
        result = tuple(self.shared_rows(result))
        answer = LONG.sub(lambda found: place(found[0]), replies[0])
        carried = {name: was[word] for word, name in made.items() if word in was}
        return answer, replies[1:], changes, result, {place: word for word, place in made.items()}, carried

    # ---- what a person does

    def swap(self, one, other):
        here, there = [{path[len(name):]: self.lines.pop(path) for path in list(self.lines) if path == name or path.startswith(name + "/")}
                       for name in (one, other)]
        self.lines.update((other + path, row) for path, row in here.items())
        self.lines.update((one + path, row) for path, row in there.items())
        if self.running:
            raise NotImplementedError("a change while an engine runs needs real files")

    def copy(self, one, other):
        self.replace(other, [(path, [row[0], self.fresh() if row[0] == "d" else "0", *row[2:]])
                             for path, row in self.part(one) if path != "/vm.lock" and path[:1] != "."])

    def copy_file(self, one, other):
        self.lines[other] = list(self.lines[one])

    def older(self, x):
        row = self.lines[f"{x}/{MANIFEST}"] = list(self.lines[f"{x}/{MANIFEST}"])
        row[3] = self.engine.rename(self.engine.as_older(row[3]), {})
