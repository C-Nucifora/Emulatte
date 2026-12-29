//! The engine's instance code behind a socket, for update_model.py. That file
//! has the rules and the search. This one only does what it is told: one
//! operation of the engine at a time, on real files, cut off before any of its
//! changes. It becomes a module of the engine's own tests, whose crash and
//! free space hooks it uses. Nothing in here judges a result.

use super::*;
use std::io::{BufRead, BufReader};
use std::os::unix::net::UnixStream;

const HEAD: usize = 4096;

/// The releases of the fixtures say what they are in every image.
fn tag(folder: &Folder, name: &str) -> Result<String, Problem> {
    let text = String::from_utf8(folder.read(name)?).map_err(io::Error::other)?;
    Ok(text.trim_end_matches('\0').into())
}

fn check(folder: &Folder, stored: &Indexes) -> Result<Identity, Problem> {
    let release = tag(folder, IMAGES[0])?;
    for name in IMAGES {
        if tag(folder, name)? != release {
            return Err(Problem::NotVerified(name.into(), "hash", "a mix of two releases".into()));
        }
    }
    let words: Vec<&str> = release.split(' ').collect();
    let [_, index, android, system, vendor, boot] = words[..] else { return Err(Problem::NotVerified("boot".into(), "malformed", release)) };
    let index = index.parse().map_err(io::Error::other)?;
    if stored.get("0").is_some_and(|highest| index < *highest) {
        return Err(Problem::NotVerified("vbmeta".into(), "rollback", "it is older".into()));
    }
    let facts = Facts { android: android.into(), patches: [system, vendor, boot].map(String::from) };
    Ok(Identity { vbmeta: digest(release.as_bytes()), facts: Some(facts), rollback: [("0".to_string(), index)].into() })
}

fn answer<T>(done: Result<T, Problem>, ok: impl FnOnce(T) -> String) -> String {
    match done {
        Ok(value) => ok(value),
        Err(Problem::Update(word, _) | Problem::Refused(word, _) | Problem::NotVerified(_, word, _)) => format!("refused {word}"),
        Err(Problem::BootState(_)) => "refused boot-state".into(),
        Err(Problem::Io(e)) => format!("refused io {}", e.to_string().replace('\n', " ")),
    }
}

/// One thing in the world. Files are told by their first bytes, because the
/// large disks are holes after that.
struct Thing {
    path: PathBuf,
    folder: bool,
    inode: u64,
    size: u64,
    head: Vec<u8>,
}

struct Server {
    root: PathBuf,
    /// The engine that runs now.
    running: Option<Instance>,
}

impl Server {
    fn path(&self, name: &str) -> PathBuf {
        self.root.join("world").join(name)
    }

    fn list(&self) -> Vec<Thing> {
        fn into(folder: &Path, all: &mut Vec<Thing>) {
            let mut names: Vec<_> = fs::read_dir(folder).unwrap().map(|entry| entry.unwrap().path()).collect();
            names.sort();
            for path in names {
                let found = fs::symlink_metadata(&path).unwrap();
                let mut head = Vec::new();
                if found.is_file() {
                    head.resize(HEAD, 0);
                    let read = File::open(&path).unwrap().read(&mut head).unwrap();
                    head.truncate(read);
                    head.truncate(head.iter().rposition(|byte| *byte != 0).map_or(0, |last| last + 1));
                }
                all.push(Thing { path: path.clone(), folder: found.is_dir(), inode: found.ino(), size: found.len(), head });
                if found.is_dir() {
                    into(&path, all);
                }
            }
        }
        let mut all = Vec::new();
        into(&self.root.join("world"), &mut all);
        // Folders first: a manifest names them by number.
        all.sort_by_key(|thing| !thing.folder);
        all
    }

    /// Every name with its size and content, and which folder a folder is.
    fn tree(&self) -> String {
        let world = self.root.join("world");
        self.list().iter().fold(String::new(), |mut text, thing| {
            let head = String::from_utf8_lossy(&thing.head).replace('\n', "\u{1f}").replace('\t', " ");
            let path = thing.path.strip_prefix(&world).unwrap().display();
            if thing.folder {
                writeln!(text, "{path}\td\t{}\t0\t", thing.inode).unwrap();
            } else {
                writeln!(text, "{path}\tf\t0\t{}\t{head}", thing.size).unwrap();
            }
            text
        })
    }

    /// Puts a world back that `tree` told. Its folders are new ones, so the
    /// manifests have to name those: the lines `folder` and `inode` of the
    /// README, and the sum in `end`. A number of a folder that is gone stays.
    fn restore(&self, tree: &str) -> String {
        use std::os::unix::fs::OpenOptionsExt;
        let world = self.root.join("world");
        fs::remove_dir_all(&world).unwrap();
        fs::DirBuilder::new().mode(0o700).create(&world).unwrap();
        let (mut inodes, mut now) = (BTreeMap::new(), String::with_capacity(tree.len() + 64));
        for line in tree.lines() {
            let [name, kind, inode, size, head] = line.split('\t').collect::<Vec<_>>()[..] else { panic!("{line}") };
            let path = world.join(name);
            if kind == "d" {
                fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
                let new = fs::metadata(&path).unwrap().ino();
                inodes.insert(inode.parse().unwrap(), new);
                writeln!(now, "{name}\td\t{new}\t0\t").unwrap();
                continue;
            }
            let mut head = head.replace('\u{1f}', "\n").into_bytes();
            let mut size = size.parse().unwrap();
            if name.ends_with(MANIFEST) {
                // The folders of the whole world come first, so all are known.
                head = renumbered(&head, &inodes);
                size = head.len() as u64;
            }
            let mut file = File::options().write(true).create_new(true).mode(0o600).open(&path).unwrap();
            file.write_all(&head).unwrap();
            if size != head.len() as u64 {
                file.set_len(size).unwrap();
            }
            writeln!(now, "{name}\tf\t0\t{size}\t{}", String::from_utf8(head).unwrap().replace('\n', "\u{1f}")).unwrap();
        }
        now
    }

    fn do_one(&mut self, words: &[&str]) -> String {
        let green = |key: &str| Boot::Green(digest(key.as_bytes()));
        match *words {
            // Everything the engine does until Android runs, and then what Android writes.
            ["start", name, images, key, data] => {
                let (path, images) = (self.path(name), self.root.join("images").join(images));
                let request = Request { instance: &path, images: &images, data_size: Some(4096), label: "first", boot: green(key), check: &check };
                let begun = prepare(&request).and_then(|instance| {
                    let found = check(instance.disks(), &instance.confirmed())?;
                    instance.expects(&found.vbmeta)?;
                    instance.begin(found.rollback)?;
                    Ok(instance)
                });
                answer(begun, |instance| {
                    let read = |name: &str| {
                        let mut head = Vec::new();
                        instance.disks().file(name).unwrap().take(64).read_to_end(&mut head).unwrap();
                        String::from_utf8_lossy(&head).trim_end_matches('\0').to_string()
                    };
                    let before = ["userdata.img", "metadata.img", "misc.img"].map(read);
                    let release = tag(instance.disks(), IMAGES[0]).ok().unwrap();
                    for disk in ["userdata.img", "metadata.img", "misc.img"] {
                        instance.disks().disk(disk, true).unwrap().write_all(format!("{data:\0<64}").as_bytes()).unwrap();
                    }
                    let number = instance.number();
                    self.running = Some(instance);
                    format!("ok {number} {}|{}", release.split(' ').next().unwrap(), before.join("|"))
                })
            }
            ["confirm", number] => match self.running.as_ref().unwrap().confirm(number.parse().unwrap(), true) {
                Ok(()) => "ok".into(),
                Err(why) => format!("refused {}", why.split(':').next().unwrap()),
            },
            ["asked"] => {
                self.running.as_ref().unwrap().asked_to_stop();
                "ok".into()
            }
            ["stop"] => {
                self.running = None;
                "ok".into()
            }
            ["update", name, images, key] => {
                let (path, images) = (self.path(name), self.root.join("images").join(images));
                answer(update(&Update { instance: &path, images: &images, label: "next", boot: green(key), check: &check }), |_| "ok".into())
            }
            ["revert", name, key] => answer(revert(&self.path(name), &green(key), &check, None), |_| "ok".into()),
            ["guarded", name, key, number] => answer(revert(&self.path(name), &green(key), &check, Some(number.parse().unwrap())), |_| "ok".into()),
            ["adopt", name, key] => answer(adopt(&self.path(name), &green(key), &check), |_| "ok".into()),
            ["adopt", name, key, "copy"] => answer(adopt_as(&self.path(name), &green(key), &check, true), |_| "ok".into()),
            ["state", name] => state(&self.path(name)).unwrap_or_else(|e| format!("error {e}")),
            // A person's copy of the manifest, beside the instance.
            ["save", name] => fs::copy(self.path(name).join(MANIFEST), self.path(&format!("{name}.{MANIFEST}"))).map_or_else(|e| format!("refused {e}"), |_| "ok".into()),
            // Another program's rename, with the names from the world's folder, and how many files went along.
            ["move", from, to] => {
                let files = fs::read_dir(self.path(from)).map_or(0, |names| names.count());
                fs::rename(self.path(from), self.path(to)).map_or_else(|e| format!("refused {e}"), |()| format!("ok {files}"))
            }
            _ => panic!("{words:?}"),
        }
    }

    /// `cut` is the change that does not happen any more, `during` what
    /// somebody else does right before a change: its number, and commands.
    fn engine(&mut self, cut: Option<u32>, during: Option<(u32, Vec<String>)>, words: &[&str]) -> String {
        const MANY: u32 = 1 << 20;
        let heard = std::rc::Rc::new(RefCell::new(Vec::new()));
        if let Some((at, commands)) = during {
            let (heard, root) = (heard.clone(), self.root.clone());
            OTHER.set(Some((at, Box::new(move || {
                // The lock holder is on this stack. Keep trying the real lock,
                // but it cannot be released until these commands return.
                fn retry() {
                    BUSY.set(Some(Box::new(retry)));
                }
                let previous = BUSY.replace(Some(Box::new(retry)));
                let mut other = Server { root, running: None };
                for command in commands {
                    let before = other.tree();
                    let said = other.do_one(&command.split(' ').collect::<Vec<_>>());
                    other.running = None;
                    heard.borrow_mut().push(format!("{said}\t{}", if other.tree() == before { "same" } else { "changed" }));
                }
                BUSY.set(previous);
            }))));
        }
        LEFT.set(Some(cut.unwrap_or(MANY)));
        let done = std::panic::catch_unwind(AssertUnwindSafe(|| self.do_one(words)));
        let left = LEFT.replace(None).unwrap_or(0);
        OTHER.set(None);
        let said = match done {
            Ok(said) => format!("{said}\t{}", cut.unwrap_or(MANY).wrapping_sub(left)),
            Err(why) if why.is::<Crash>() => {
                self.running = None;
                "cut\t0".into()
            }
            Err(why) => std::panic::resume_unwind(why),
        };
        std::iter::once(said).chain(heard.take()).collect::<Vec<_>>().join("\n")
    }

    fn serve(&mut self, line: &str) -> String {
        let words: Vec<&str> = line.split(' ').collect();
        match words[..] {
            ["tree"] => self.tree(),
            ["space", "no"] => {
                FREE.set(Some(0));
                String::new()
            }
            ["space", "yes"] => {
                FREE.set(Some(1 << 40));
                String::new()
            }
            ["cut", at, ref rest @ ..] => self.engine(Some(at.parse().unwrap()), None, rest),
            ["during", at, commands, ref rest @ ..] => {
                let commands = commands.split(',').map(|command| command.replace('+', " ")).collect();
                self.engine(None, Some((at.parse().unwrap(), commands)), rest)
            }
            _ => self.engine(None, None, &words),
        }
    }
}

fn renumbered(text: &[u8], inodes: &BTreeMap<u64, u64>) -> Vec<u8> {
    let Ok(text) = std::str::from_utf8(text) else { return text.into() };
    let mut new = String::new();
    for line in text.lines() {
        match line.split_once(' ') {
            Some(("end", sum)) if sum.len() == 64 => {
                let sum = digest(new.as_bytes());
                writeln!(new, "end {sum}").unwrap();
            }
            Some(("folder" | "inode", _)) => {
                let (before, number) = line.rsplit_once(' ').unwrap();
                let number = number.parse().ok().and_then(|number| inodes.get(&number)).map_or(number.into(), u64::to_string);
                writeln!(new, "{before} {number}").unwrap();
            }
            _ => writeln!(new, "{line}").unwrap(),
        }
    }
    new.into()
}

/// Not a test by itself. update_model.py starts it with a socket to answer on.
#[test]
fn serve() {
    let Some(socket) = std::env::var_os("UPDATE_MODEL_SOCKET") else { return };
    let root = PathBuf::from(std::env::var_os("UPDATE_MODEL_ROOT").unwrap());
    let mut stream = UnixStream::connect(socket).unwrap();
    let mut server = Server { root, running: None };
    FREE.set(Some(1 << 40));
    let mut commands = BufReader::new(stream.try_clone().unwrap());
    loop {
        let mut line = String::new();
        if commands.read_line(&mut line).unwrap() == 0 {
            return;
        }
        let reply = match line.trim_end().strip_prefix("restore ") {
            Some(size) => {
                let mut tree = vec![0; size.parse().unwrap()];
                commands.read_exact(&mut tree).unwrap();
                server.restore(std::str::from_utf8(&tree).unwrap())
            }
            None => server.serve(line.trim_end()),
        };
        stream.write_all(format!("{}\n{reply}", reply.len()).as_bytes()).unwrap();
    }
}
