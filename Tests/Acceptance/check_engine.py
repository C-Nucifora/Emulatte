"""Check both variants in a fresh Tools/Engine/engine-source.sh checkout.

Run separately from unittest discovery so the offline tests never need Git or
an upstream download. The Linux CI job prepares the same checkout as Engine CI.
"""

import argparse
from pathlib import Path
import re
import subprocess
import sys
import unittest

from engine_contract import CONTRACT, ENGINES, UPDATE_ONLY, quoted, without_comments


def git(*args):
    return subprocess.check_output(["git", "-C", TREE, *args], text=True)


def sources(revision):
    root = "engine/hvf/vmm/src/"
    files = git("ls-tree", "--name-only", "-r", revision, root).splitlines()
    result = {}
    for path in files:
        name = path[len(root):]
        if name in ("main.rs", "control.rs", "features.rs", "cuttlefish.rs", "instance.rs",
                    "avb.rs", "stats.rs", "milestones.rs", "frames.rs", "camera.rs", "modem.rs", "sensors.rs",
                    "gnss.rs", "link.rs", "virtio/gpu/render.rs",
                    "virtio/gpu/surfaces.rs", "virtio/sound/tap.rs", "virtio/vsock.rs", "passed.rs"):
            source = git("show", f"{revision}:{path}")
            result[name] = without_comments(source.split("mod tests {")[0])
    return result


def shipped(revision):
    """Every file's code without what only the tests are built with."""
    root = "engine/hvf/"
    for path in git("ls-tree", "--name-only", "-r", revision, root).splitlines():
        if not path.endswith(".rs") or path.endswith("tests.rs") or "/tests/" in path or path.endswith("surfaces/real.rs"):
            continue
        source = without_comments(git("show", f"{revision}:{path}"))
        source = re.sub(r'^#\[cfg\(test\)\]\s*(?:pub )?(?:mod|fn) \w+.*?^\}', "", source, flags=re.M | re.S)
        yield path[len(root):], re.sub(r'#\[cfg\(test\)\]\s*use [^;]*;', "", source)


def parser_flags(body):
    """Read one match at a time. Boot uses value(i), update uses value()."""
    arms = re.split(r'^\s*("--[\w-]+"(?: \| "--[\w-]+")*) => ', body, flags=re.M)
    return {flag: bool(re.search(r'\bvalue\(i?\)\?', code))
            for names, code in zip(arms[1::2], arms[2::2]) for flag in quoted(names)}


class EngineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        commits = git("log", "--reverse", "--format=%H %s", "upstream..series").splitlines()
        first = next(line.split()[0] for line in commits if line.split()[1] == "harden")
        cls.revisions = {"avo-vmm": "series", "avo-vmm-dev": first + "^"}
        cls.builds = {binary: sources(revision) for binary, revision in cls.revisions.items()}
        cls.stages = ENGINES[:ENGINES.index(ENGINE) + 1]

    def entries(self, group):
        return ((name, item) for name, item in CONTRACT[group].items() if item["status"] in self.stages)

    def test_series(self):
        for binary, files in self.builds.items():
            with self.subTest(binary=binary, engine=ENGINE):
                for module in ("instance.rs", "milestones.rs"):
                    self.assertEqual(module in files, "instances" in self.stages, module)
                avb = CONTRACT["features"][CONTRACT["exits"]["78"]["feature"]]
                self.assertEqual("avb.rs" in files, avb["status"] in self.stages and binary in avb["variants"])

    def test_features_and_variant(self):
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                main = files["main.rs"]
                self.assertIn(f'const VARIANT: &str = "{CONTRACT["variants"][binary]}"', main)
                features = files["features.rs"]
                body = re.search(r'const FEATURES:.*?=\s*\[(.*?)\];', features, re.S)
                self.assertIsNotNone(body)
                expected = [word for word, item in self.entries("features")
                            if binary in item["variants"]]
                self.assertCountEqual(quoted(body[1]), expected)
                self.assertIn('FEATURES.join(" ")', features)
                self.assertIn("features::line()", main)
                self.assertIn("features::line()", files["control.rs"])

    def test_disk_counters(self):
        expected = [name for _, feature in self.entries("features") for name in feature.get("diskCounters", [])]
        if "measured" in self.stages:
            expected += CONTRACT["features"]["stats"]["measuredDiskCounters"]
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                counters = re.findall(r'\("(disk\.\w+)", &self\.', files["stats.rs"])
                self.assertCountEqual(counters, expected)

    def test_control_dispatch(self):
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                control = files["control.rs"]
                dispatch = control.split("match words.first().copied() {")[1].split("static SUBSCRIBERS")[0]
                names = set()
                # Only top-level arms. The microphone command has its own on/off match.
                indent = re.search(r'^([ ]+)Some\(', dispatch, re.M)[1]
                for arm in re.findall('^' + indent + r'Some\(("[^)]*")\)\s*(?:if .*?)?=>', dispatch, re.M):
                    names.update(quoted(arm))
                names.update(re.findall(r'line.trim\(\) == "(\w+) feed"', control))
                names.update(re.findall(r'words.first\(\) == Some\(&"(\w+)"\)', control))
                surfaces = files["virtio/gpu/surfaces.rs"]
                names.update(re.findall(r'(?:words\[0\] == |\()"(surface-[a-z-]+)"', surfaces))
                self.assertEqual(names, {name for name, _ in self.entries("commands")})
                self.assertIn('word.starts_with("surface-")', control)

    def test_command_arguments(self):
        commands = CONTRACT["commands"]
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                control = files["control.rs"]
                for name, source in (("gamepad", control.split("fn parse_gamepad(")[1]),
                                     ("motion", files["sensors.rs"])):
                    count = len(commands[name]["args"][0].split())
                    self.assertIn(f"words.len() != {count}", source)
                for name, source in (("network", files["link.rs"]), ("location", files["gnss.rs"])):
                    fields = commands[name]["args"][0].split()
                    indices = re.findall(r'\bnumber\((\d+)', source)
                    self.assertEqual(list(map(int, indices)), list(range(len(fields))))
                rats = re.findall(r'\("(\w+)", Rat::', files["modem.rs"])
                self.assertCountEqual(rats, commands["cellular"]["args"][0].split()[0].split("|"))
                for word in commands["microphone"]["args"][0].split("|"):
                    self.assertIn(f'Some("{word}") =>', control)
                self.assertIn(f'["{commands["subscribe"]["args"][1]}"] => Ok(0)', control)
                surfaces = files["virtio/gpu/surfaces.rs"]
                for name, entry in commands.items():
                    if name.startswith("surface-"):
                        version = entry["args"][0].split()[0]
                        self.assertIn(f'words.get(1) != Some(&"{version}")', surfaces)

    def test_output_gain(self):
        if "audio" not in self.stages:
            self.skipTest("before output-gain")
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                control = files["control.rs"]
                self.assertIn('[value] => self.output.set_gain(value)?', control)
                for word in CONTRACT["commands"]["output-mute"]["args"][0].split("|"):
                    self.assertIn(f'["{word}"] => {str(word == "on").lower()}', control)
                self.assertIn('words == ["output-level"] => format!("ok {}\\n", controls.output.line())', control)
                self.assertIn('sound.set_output(options.output.clone())', files["cuttlefish.rs"])

    def test_event_formats(self):
        for binary, files in self.builds.items():
            source = "\n".join(files.values())
            # Count formatted arguments, including the named ones in Rust.
            formats = re.findall(r'(?:format!|emit(?:_sticky)?)\(\s*"([^"]+)"', source)
            for name, entry in self.entries("events"):
                for args in entry["args"]:
                    with self.subTest(binary=binary, event=name, args=args):
                        fields = [name, *args.split()]
                        matches = [s for s in formats if s.split()[:1] == [name]]
                        self.assertTrue(any(len(s.split()) == len(fields) and all(
                            value.startswith("{") or value in field.split("|")
                            for value, field in zip(s.split(), fields)) for s in matches), matches)
            if "instances" in self.stages:
                self.assertIn("milestones.rs", files.keys(), binary)
                words = re.search(r'const MILESTONES:.*?=\s*\[(.*?)\];', files["milestones.rs"], re.S)
                self.assertEqual(quoted(words[1]), CONTRACT["events"]["milestone"]["args"][0].split("|"))
                self.assertIn('emit_sticky(format!("milestone {}"', files["milestones.rs"])

    def test_cli(self):
        launch = CONTRACT["verbs"]["cuttlefish"]
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                main = files["main.rs"]
                verbs = set(re.findall(r'Some\("([\w-]+)"\)', main.split("fn main()")[1]))
                self.assertEqual(verbs & CONTRACT["verbs"].keys(), dict(self.entries("verbs")).keys())
                self.assertIn(f'Some("{CONTRACT["flags"]["--gpu"]["arg"]}")', main)
                for camera in CONTRACT["flags"]["--cameras"]["arg"].split("|"):
                    self.assertIn(f'"{camera}" =>', files["camera.rs"])
                boot = main.split("fn parse(")[1].split("\n}")[0]
                self.assertIn("images.ok_or(USAGE)?", boot)
                flags = parser_flags(boot)
                expected = {}
                for flag, entry in self.entries("flags"):
                    if flag in UPDATE_ONLY:
                        continue
                    if "feature" in entry and binary not in CONTRACT["features"][entry["feature"]]["variants"]:
                        continue
                    expected[flag] = "arg" in entry
                self.assertEqual(flags.keys(), expected.keys() | set(launch["engineOnly"]))
                self.assertEqual({k: flags[k] for k in expected}, expected)
                if "instances" in self.stages:
                    self.assertIn('[flag, instance] if flag == "--instance"', main)
                    self.assertIn("instance::state(Path::new(instance))", main)
                if "updates" in self.stages:
                    self.check_update(binary, files, boot)
                if "extended" in self.stages:
                    self.check_opt_ins(boot, files["cuttlefish.rs"])

    def check_opt_ins(self, boot, engine):
        for flag, field in (("--allow-local-network", "local_network"),
                            ("--allow-host-loopback", "host_loopback"),
                            ("--return-free-space", "return_free_space")):
            self.assertIn(f"let mut {field} = false;", boot)
            arm = boot.split(f'"{flag}" => {{')[1].split("}")[0]
            self.assertEqual(" ".join(arm.split()), f"{field} = true; i += 1; continue;")
        self.assertIn("Network::start(nic.downlink(), options.host_loopback, options.local_network)", engine)
        self.assertIn("if options.return_free_space { block.on_discard(crate::disk::discard::punch) } else { block }",
                      engine)

    def check_update(self, binary, files, boot):
        main = files["main.rs"]
        update = main.split("fn parse_update(")[1].split("\n}")[0]
        verb = CONTRACT["verbs"]["update"]
        names = {field for form in verb["args"] for field in form.split()
                 if field.startswith("--") and CONTRACT["flags"][field]["status"] in self.stages}
        self.assertEqual(parser_flags(update), {name: "arg" in CONTRACT["flags"][name] for name in names})
        self.assertIn('Some("update") => parse_update(&args[1..]).and_then(cuttlefish::update)', main)
        self.assertIn("images.is_some() == revert", update)
        self.assertIn("instance.ok_or(", update)
        self.assertIn('"--instance" => instance = Some(PathBuf::from(value()?))', update)
        self.assertIn('label = Some(parse_label(value(i)?)?)', boot)
        self.assertIn('"--revert" => revert = true', update)
        self.assertIn('"--label" => label = parse_label(value()?)?', update)
        engine = files["cuttlefish.rs"]
        if "guarded" in self.stages:
            self.check_guarded_revert(update, engine, files["instance.rs"])
        else:
            self.assertIn("None => instance::revert(instance, &boot, check)", engine)
        self.assertIn("Some(images) => instance::update(", engine)
        if binary in CONTRACT["features"][verb["feature"]]["variants"]:
            for body, value in ((boot, "value(i)?"), (update, "value()?")):
                self.assertIn(f'"--avb-key" => avb_key = Some(PathBuf::from({value}))', body)
                self.assertIn(f'"--avb-min-rollback" => avb_min_rollback = parse_index(&{value})?', body)
            self.assertIn("Trust::new(options.avb_key.as_deref(), options.avb_min_rollback)", engine)
            self.assertIn("Trust::new(avb_key.as_deref(), *avb_min_rollback)", engine)
            self.assertIn("(update.check)(&folder(update.instance, new), &ready.rollback)?", files["instance.rs"])
            self.assertIn("check(&folder(instance, previous.number), &ready.rollback)?", files["instance.rs"])
        else:
            # Both binaries parse update. Only the signed engine can carry it out.
            self.assertIn('"--avb-key" | "--avb-min-rollback" => _ = value()?', update)
            self.assertIn("instance::Boot::Orange", engine)
            self.assertIn("open(instance, &update.boot)?", files["instance.rs"])
            if "guarded" not in self.stages:
                self.assertIn("open(instance, boot)?", files["instance.rs"])
            self.assertRegex(files["instance.rs"], r'if \*boot == Boot::Orange \{\s*return Err\(Problem::Update\("developer"')

    def check_guarded_revert(self, update, engine, instance):
        self.assertRegex(update, r'if_unstarted\.is_some\(\) && !revert|!revert && if_unstarted\.is_some\(\)')
        self.assertRegex(engine, r'None => instance::revert\(instance, &boot, [^)]*if_unstarted[^)]*\)')
        # open takes vm.lock. Check the identity and marker before replacing either release.
        opened = instance.split("fn open(")[1].split("\n}")[0]
        self.assertIn("let lock = lock(instance)?", opened)
        self.assertLess(opened.index("let lock = lock(instance)?"), opened.index("checked(instance)?"))
        revert = instance.split("pub fn revert(")[1].split("\n}")[0]
        self.assertIn('let not_unused = |why: String| Problem::Update("not-unused", why)', revert)
        self.assertIn("let (_lock, manifest, ready) = open(instance, boot).map_err", revert)
        self.assertIn('Problem::Refused("damaged", why) if if_unstarted.is_some() => not_unused(why)', revert)
        self.assertIn("Problem::Io(e) if if_unstarted.is_some() => not_unused(e.to_string())", revert)
        check = revert.index("let found = check(")
        self.assertLess(check, revert.index("manifest.write(instance)?"))
        guard = revert[revert.index("open(instance, boot).map_err"):check]
        self.assertIn("if let Some(number) = if_unstarted", guard)
        self.assertIn("if ready.current.number != number", guard)
        self.assertIn("if !unstarted(instance, &ready)", guard)
        self.assertEqual(guard.count("return Err(not_unused("), 2)
        unused = instance.split("fn unstarted(")[1].split("\n}")[0]
        self.assertIn("folder(instance, ready.current.number)", unused)
        self.assertIn("waiting.attempts == 0", unused)
        self.assertIn("&& matches!(metadata(&folder.join(STARTED)), Ok(None))", unused)
        self.assertIn("&& matches!(whole_folder(&folder, ready), Ok(true))", unused)
        self.assertIn("mark_started(&self.disks())?", instance)

    def test_confirmation(self):
        if "updates" not in self.stages:
            return
        self.assertEqual(CONTRACT["commands"]["update-confirm"]["args"], ["<current>"])
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                self.assertIn('Some("update-confirm") => crate::cuttlefish::confirm_update(u32::try_from(int(1)?)',
                              files["control.rs"])
                confirm = files["instance.rs"].split("pub fn confirm(")[1].split("\n    }")[0]
                before, _, _ = confirm.partition("if ready.waiting.is_none()")
                self.assertIn("if ready.current.number != number", before)
                self.assertRegex(confirm, r'if ready.waiting.is_none\(\) \{\s*return Ok\(\(\)\)')
                for prefix in CONTRACT["commands"]["update-confirm"]["errors"]:
                    self.assertIn(f'format!("{prefix}', confirm)
                self.assertIn("ready.waiting.take()", confirm)
                self.assertIn("ready.rollback.entry(location)", confirm)

    def test_connections(self):
        if "admission" not in self.stages:
            self.skipTest("before --connections-stdin")
        passed = CONTRACT["connections"]
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                source, vsock, control = files["passed.rs"], files["virtio/vsock.rs"], files["control.rs"]
                numbers = {name: int(value) for text in (source, vsock)
                           for name, value in re.findall(r'const (\w+): \w+ = (\d+);', text)}
                self.assertEqual((numbers["RECORD"], numbers["VERSION"], numbers["NO_DISPLAY"]),
                                 (passed["bytes"], passed["version"], passed["noDisplay"]))
                self.assertEqual([numbers[name] for name in ("ACCEPTED", "BAD_VERSION", "BAD_FIELDS", "BAD_DESCRIPTOR",
                                                             "NO_RESOURCES", "LEASE_OVER")], list(passed["results"].values()))
                self.assertEqual((numbers["SERVICE"], numbers["WINDOW_SERVICE"]),
                                 (passed["guestPorts"]["manager"], passed["guestPorts"]["window"]))
                self.assertIn("To::Window(display) => (WINDOW_SERVICE, Some(display))", vsock)
                self.assertIn("To::Port(port) => (port, None)", vsock)
                purpose = source.split("fn request(")[1].split("\n}")[0]
                arms = re.findall(r'\((\d), (\d), ([^)]*)\) => Purpose::(\w+)\((\w+)::(\w+)', purpose)
                kinds, roles = passed["kinds"], passed["roles"]
                shown = {"NO_DISPLAY": (None, None, True), "1..DISPLAYS": (1, 15, False)}
                self.assertEqual({(int(kind), int(role)): shown[display] for kind, role, display, *_ in arms},
                                 {(kinds[kind], roles[role]): (entry.get("first"), entry.get("last"), entry["none"])
                                  for name, entry in passed["displays"].items() for kind, role in [name.split()]})
                end = passed["leaseEnd"]
                self.assertIn(f'({end["kind"]}, {roles[end["role"]]}, 1..DISPLAYS) => return Some(Request::End(display))', purpose)
                self.assertIn("Request::End(_) if !parcel.descriptors.is_empty() => return Err(BAD_DESCRIPTOR)", source)
                self.assertRegex(source.split("fn finish(")[1].split("\n}")[0], r"(?s)gate\.shut\(\);.*shutdown\(.*vsock::cut\(\);")
                self.assertIn("window.is_some() != (lease != 0) || id == [0; 8]", source)
                self.assertIn("if leases.is_over(display, lease) { return Err(LEASE_OVER); }", " ".join(source.split()))
                self.assertIn("finish(picked)", source.split("fn end(&self, which")[1].split("\n    }")[0])
                may = source.split("pub fn may(")[1].split("\n    }")[0]
                self.assertIn("_ => false", may)
                reach = {}
                for pattern, allowed in re.findall(r'^\s+(\[.*\]) => (true|own\(display\)),', may, re.M):
                    for word in quoted(pattern):
                        if word != "none":
                            reach.setdefault(word, set()).add("any" if allowed == "true" else "own")
                self.assertIn('["subscribe", "none"] => true', may)
                self.assertEqual(reach.pop("subscribe"), {"any", "own"})
                self.assertEqual(reach, {name: {value} for name, value in passed["windowCommands"].items() if name != "subscribe"})
                hears = source.split("pub fn hears(")[1].split("\n    }")[0]
                self.assertEqual(quoted(hears), passed["windowEvents"])
                self.assertIn("self.role.hears(line) && ", control.split("fn takes(")[1].split("\n    }")[0])
                self.assertIn("subscriber.role = role;", control)
                # The role is asked before anything runs, also before the camera feed.
                converse = control.split("fn converse(")[1].split("\n}")[0]
                self.assertLess(converse.index("if !role.may(&words)"), converse.index('"camera feed"'))
                for example in passed["errorExamples"]:
                    self.assertIn(f'b"{example}\\n"', converse)
                limits = passed["limits"]
                self.assertEqual(numbers["WINDOW_GUESTS"], limits["windowGuestConnections"])
                self.assertEqual(limits["windowLineBytes"], 64 * 1024)
                self.assertIn("const WINDOW_LINE: u64 = 64 * 1024;", control)
                self.assertIn(f'clone.take({limits["connectLineBytes"]})', vsock)
                self.assertIn(f'set_read_timeout(Some(Duration::from_secs({limits["connectSeconds"]})))', vsock)
                self.assertIn(f'(files / {limits["filesPerConnection"]}).min(threads / {limits["threadsPerConnection"]})', source)

    def test_only_the_developer_engine_listens(self):
        if "admission" not in self.stages:
            self.skipTest("before --connections-stdin")
        listening = {}
        for binary, revision in self.revisions.items():
            listening[binary] = {path for path, source in shipped(revision)
                                 if re.search(r'Listener::bind|libc::listen\b|libc::bind\b', source)}
        src = "vmm/src/"
        # Bluetooth's controller is the one TCP user, and the release engine refuses its flag.
        self.assertEqual(listening["avo-vmm"], {src + "bluetooth.rs"})
        self.assertEqual(listening["avo-vmm-dev"], {src + name for name in ("bluetooth.rs", "control.rs", "cuttlefish.rs",
                                                                            "virtio/vsock.rs")})
        release, developer = (self.builds[binary] for binary in ("avo-vmm", "avo-vmm-dev"))
        self.assertIn('"--bluetooth" => return Err(', release["main.rs"])
        self.assertIn("bluetooth: None,", release["main.rs"])
        for name in ("control.sock", "vsock.sock", "console.sock"):
            self.assertIn(f'"{name}"', developer["cuttlefish.rs"])
            for path, source in shipped(self.revisions["avo-vmm"]):
                self.assertNotIn(name, source, path)
        self.assertRegex(release["cuttlefish.rs"], r'if !options\.connections_stdin \{\s*return Err\(')
        self.assertIn("Vsock::new(3, None)", release["cuttlefish.rs"])

    def test_exits(self):
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                engine = files["cuttlefish.rs"]
                codes = dict(re.findall(r'const (EXIT_\w+): i32 = (\d+);', engine))
                expected = {entry["constant"]: code for code, entry in self.entries("exits")
                            if "constant" in entry}
                self.assertEqual(codes, expected)
                for code, entry in self.entries("exits"):
                    if "constant" not in entry:
                        self.assertIn(f"cuttlefish::exit({code})", files["main.rs"])
                    if "subject" in entry:
                        subject = entry["subject"].replace("<instance>", "{}")
                        self.assertRegex(engine, rf'error: {re.escape(subject)}:[^\n]*\n\s*exit\({entry["constant"]}\)')
                if "updates" in self.stages:
                    update = CONTRACT["exits"]["80"]
                    words = re.findall(r'Problem::Update\(\s*"([\w-]+)"', files["instance.rs"] + engine)
                    extra = update["guardedWords"] if "guarded" in self.stages else []
                    self.assertEqual(set(words), set(update["words"] + extra))
                    wipe = CONTRACT["exits"]["82"]
                    self.assertIn(f'error: {wipe["subject"]}: {wipe["words"][0]}:', engine)
                    self.assertRegex(engine, r'if instance\.is_pending\(\) \{\s*eprintln!.*\s*exit\(EXIT_WIPE_WHILE_PENDING\)')
                    self.assertRegex(engine, r'options.exit_on_reboot \|\| instance\.is_pending\(\) => \{'
                                             r'\s*eprintln!.*\s*exit\(EXIT_GUEST_REBOOT\)')
                if "avb.rs" in files:
                    avb = files["avb.rs"]
                    words = re.findall(r'(?:refuse\([^,]+, |word: )"([\w-]+)"', avb)
                    self.assertEqual(set(words), set(CONTRACT["exits"]["78"]["words"]))
                    self.assertIn('self.partition, self.word, self.why', avb)
                if "instance.rs" in files:
                    words = re.findall(r'(?:refused|Problem::Refused)\("([\w-]+)"', files["instance.rs"])
                    instance = CONTRACT["exits"]["81"]
                    extra = instance["updateWords"] if "updates" in self.stages else []
                    self.assertEqual(set(words), set(instance["words"] + extra))

    def test_state(self):
        for binary, files in self.builds.items():
            if "instance.rs" not in files:
                continue
            with self.subTest(binary=binary):
                source = files["instance.rs"]
                state = source.split("pub fn state(")[1].split("\n}")[0]
                keys = set(re.findall(r'\b([a-z][a-z-]*)=', state))
                self.assertEqual(keys, dict(self.entries("state")).keys())
                values = re.findall(r'state=([a-z-]+)', state)
                expected = CONTRACT["state"]["state"]["values"]
                if "updates" in self.stages:
                    self.assertIn("state={state} current={number} label={label} vbmeta={vbmeta}", state)
                    self.assertIn('None => "confirmed".into()', state)
                    self.assertIn("previous={number} previous-label={label} previous-vbmeta={vbmeta}", state)
                    waiting = state.split("let state = match &ready.waiting {")[1].split("let mut line")[0]
                    if "guarded" in self.stages:
                        pending = waiting.split("Some(waiting) =>")[1]
                        self.assertIn("if unstarted(instance, ready)", state)
                        self.assertIn('format!("pending attempts={} started={}", waiting.attempts, '
                                      'if unstarted { "no" } else { "yes" })', pending)
                    else:
                        self.assertIn('Some(waiting) => format!("pending attempts={}", waiting.attempts)', state)
                    values += re.findall(r'"([a-z-]+)(?="\.into\(\)| attempts=)', waiting)
                    expected = expected + CONTRACT["state"]["state"]["updateValues"]
                self.assertCountEqual(values, expected)
                self.assertCountEqual(re.findall(r'boot=([a-z-]+)', state), CONTRACT["state"]["boot"]["values"])
                reasons = re.findall(r'Look::Damaged\("([a-z-]+)"\)', source)
                self.assertEqual(set(reasons), set(CONTRACT["state"]["reason"]["values"]))
                for value in CONTRACT["state"]["clone"]["values"]:
                    self.assertIn(f'"{value}"', state)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tree", type=Path)
    parser.add_argument("--engine", choices=ENGINES, default=CONTRACT["activeEngine"])
    options, remaining = parser.parse_known_args()
    TREE, ENGINE = options.tree.resolve(), options.engine
    unittest.main(argv=[sys.argv[0], *remaining])
