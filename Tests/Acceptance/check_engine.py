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

from engine_contract import CONTRACT, ENGINES, ROOT, UPDATE_ONLY, quoted, without_comments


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
                    "gnss.rs", "link.rs", "identity.rs", "virtio/gpu.rs", "virtio/gpu/render.rs", "virtio/gpu/gfxstream.rs",
                    "virtio/gpu/surfaces.rs", "virtio/sound.rs", "virtio/sound/tap.rs", "virtio/vsock.rs", "passed.rs"):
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
        cls.revisions = {"avo-vmm": "release", "avo-vmm-dev": "developer"}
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

    def test_avo_notice_lists_the_changes_to_each_variant(self):
        if ENGINE != CONTRACT["activeEngine"]:
            self.skipTest("The notice describes the current patches")
        notice = (ROOT / "ThirdParty/AvoEngine/README.md").read_text(encoding="utf-8")
        blocks = dict(re.findall(r"^### ([^\n]+)\n\n```text\n(.*?)^```$", notice, re.M | re.S))

        def files(group):
            self.assertIn(group, blocks)
            return [tuple(line.split()) for line in blocks[group].splitlines()]

        for variant, extra in (("release", "Release only"), ("developer", "Developer only")):
            with self.subTest(variant=variant):
                lines = git("diff", "--no-renames", "--name-status", "upstream", variant).splitlines()
                expected = [tuple(line.split("\t")) for line in lines]
                listed = files("Both engines") + files(extra)
                self.assertCountEqual([(status, "engine/hvf/" + path) for status, path in listed], expected)

        patch = ROOT / "Tools/Engine/avo-vmm-offline.patch"
        paths = git("apply", "--numstat", str(patch)).splitlines()
        listed = files("Offline builds")
        self.assertCountEqual([(status, "engine/hvf/" + path) for status, path in listed],
                              [("M", line.split("\t")[2]) for line in paths])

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
        if "outside" in self.stages:
            expected += CONTRACT["features"]["stats"]["outsideDiskCounters"]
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
                # A command that waits for a surface matches its arguments before taking the gate.
                names.update(re.findall(r'if let \["(surface-[a-z-]+)", [^]]+\] = words\b', surfaces))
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

    def test_sound_stays_out_of_shared_memory(self):
        if "locked" not in self.stages:
            self.skipTest("before private-sound")
        self.assertNotIn("audio", CONTRACT["events"])
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                self.assertNotIn("virtio/sound/tap.rs", files)
                source = "\n".join(files.values())
                self.assertNotIn("audio playback", source)
                self.assertNotIn("originals", files["virtio/sound.rs"])
                # Frame layouts are the only names the engine makes there, and the only
                # memory. cuttlefish.rs makes some in a test of how the process ends.
                for call, where in (("shm::name(", ["frames.rs"]), ("shm::create(", ["cuttlefish.rs", "frames.rs"])):
                    found = git("grep", "-n", "-F", call, self.revisions[binary], "--", "engine/hvf/vmm/src")
                    self.assertEqual([line.split(":")[1] for line in found.splitlines()],
                                     ["engine/hvf/vmm/src/" + name for name in where], call)
                before = git("show", f"{self.revisions[binary]}:engine/hvf/vmm/src/cuttlefish.rs").split("crate::shm::create(")
                self.assertEqual(len(before), 2)
                self.assertRegex(before[0], r"(?s)\n#\[cfg\(test\)\]\nmod \w+ \{(?:(?!\nmod ).)*\Z")
                self.assertNotIn("tap::", git("show", f"{self.revisions[binary]}:engine/hvf/vmm/src/cuttlefish.rs"))

    def test_unread_frames_go_on_every_path(self):
        if "locked" not in self.stages:
            self.skipTest("before private-sound")
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                device, render, frames = files["virtio/gpu.rs"], files["virtio/gpu/render.rs"], files["frames.rs"]
                # One length of a round for both modes.
                self.assertIn("const SWEEP_EVERY: Duration = Duration::from_secs(1);", device)
                self.assertNotIn("const SWEEP_EVERY", render)
                self.assertIn("if now.duration_since(self.swept) >= super::SWEEP_EVERY {", render)
                # Software mode gets its rounds from a thread of the device, and the engine
                # makes that device and no other without a renderer.
                software = device.split("pub fn software(")[1].split("\n    }\n")[0]
                self.assertIn('.spawn(move || sweep(&state, || next_round(&gone, SWEEP_EVERY)))', software)
                self.assertIn("None => Gpu::software(&[options.display], Box::new(frames)),", files["cuttlefish.rs"])
                self.assertNotIn("Gpu::new(", files["cuttlefish.rs"])
                # The render thread's reader is told what went, and asks before it makes memory.
                housekeeping = render.split("fn housekeeping(&mut self) {")[1].split("\n    }\n")[0]
                self.assertIn("let gone = attach.state.lock().unwrap().sink.release_unwatched();", housekeeping)
                self.assertIn("reader.cancel(scanout)", housekeeping)
                self.assertIn("reserve_frame(scanout, read.width, read.height, read.format, read.unread)", render)
                self.assertIn("unread: !wanted,", render)
                reserve = frames.split("fn reserve_frame(")[1].split("\n    }\n")[0]
                self.assertLess(reserve.index("if !unread && !self.is_read(scanout) {"), reserve.index("self.ensure_surface("))

    def test_pipelines_are_made_at_once_only_on_request(self):
        if "locked" not in self.stages:
            self.skipTest("before parallel-pipelines")
        self.assertIn("--parallel-pipelines", CONTRACT["verbs"]["cuttlefish"]["engineOnly"])
        self.assertNotIn("--parallel-pipelines", CONTRACT["flags"])
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                main, engine, renderer = files["main.rs"], files["cuttlefish.rs"], files["virtio/gpu/gfxstream.rs"]
                boot = main.split("fn parse(")[1].split("\n}")[0]
                self.assertIn("let mut parallel_pipelines = false;", boot)
                arm = boot.split('"--parallel-pipelines" => {')[1].split("}")[0]
                self.assertEqual(" ".join(arm.split()), "parallel_pipelines = true; i += 1; continue;")
                self.assertIn("unsafe { render::set_environment(dir, options.parallel_pipelines) };", engine)
                # The two names the renderer and MoltenVK read, and nothing from the
                # environment alone: without the flag the renderer's switch is taken out.
                self.assertIn('pub const PARALLEL_PIPELINES: &str = "AVO_PARALLEL_PIPELINES";', renderer)
                self.assertIn('pub const MAXIMIZE_COMPILATION: &str = "MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION";', renderer)
                settings = renderer.split("pub fn pipeline_settings(")[1].split("\n}")[0]
                self.assertIn("} else if is_set(PARALLEL_PIPELINES) {\n        changes.push((PARALLEL_PIPELINES, None));", settings)
                self.assertIn("if !is_set(MAXIMIZE_COMPILATION) {", settings)
                self.assertEqual(renderer.count("pipeline_settings(parallel, "), 1)
                # The layer times every graphics pipeline for its line about long runs.
                layer = git("show", f"{self.revisions[binary]}:engine/hvf/vmm/layer/native_astc.c")
                hook = layer.split("static VkResult CreateGraphicsPipelines(")[1].split("\n}\n")[0]
                order = ["uint64_t started = now_ms();", "device->create_graphics_pipelines(", "pipelines_made(started, count);"]
                self.assertEqual(sorted(order, key=hook.index), order)
                self.assertIn("EXPORT uint64_t avo_layer_pipelines_made(uint64_t state[4], uint64_t started, uint64_t done, uint32_t count) {", layer)
                for limit in ("#define RUN_GAP_MS 1000", "#define RUN_FIRST_NOTE_MS 3000", "#define RUN_NEXT_NOTE_MS 5000"):
                    self.assertIn(limit, layer)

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
            # From `locked` on the images are verified in the folder that is open.
            checks = (("(update.check)(&folder, &ready.rollback)?", "check(&before, &ready.rollback)?")
                      if "locked" in self.stages else
                      ("(update.check)(&folder(update.instance, new), &ready.rollback)?",
                       "check(&folder(instance, previous.number), &ready.rollback)?"))
            for check in checks:
                self.assertIn(check, files["instance.rs"])
        else:
            # Both binaries parse update. Only the signed engine can carry it out.
            self.assertIn('"--avb-key" | "--avb-min-rollback" => _ = value()?', update)
            self.assertIn("instance::Boot::Orange", engine)
            self.assertIn("open(update.instance, &update.boot)?" if "locked" in self.stages
                          else "open(instance, &update.boot)?", files["instance.rs"])
            if "guarded" not in self.stages:
                self.assertIn("open(instance, boot)?", files["instance.rs"])
            self.assertRegex(files["instance.rs"], r'if \*boot == Boot::Orange \{\s*return Err\(Problem::Update\("developer"')

    def check_guarded_revert(self, update, engine, instance):
        self.assertRegex(update, r'if_unstarted\.is_some\(\) && !revert|!revert && if_unstarted\.is_some\(\)')
        self.assertRegex(engine, r'None => instance::revert\(instance, &boot, [^)]*if_unstarted[^)]*\)')
        # open takes vm.lock. Check the identity and marker before replacing either release.
        opened = instance.split("\nfn open(")[1].split("\n}")[0]
        # From `locked` on the path is used once, and everything after that is the open folder.
        held = "&instance" if "locked" in self.stages else "instance"
        self.assertIn(f"let lock = lock({held})?", opened)
        # The manifest that counts is read under the lock. From `locked` on, a look before it
        # keeps a refused instance free of a new vm.lock.
        manifest = "let mut manifest = checked(&instance)?" if "locked" in self.stages else "let manifest = checked(instance)?"
        self.assertLess(opened.index(f"let lock = lock({held})?"), opened.index(manifest))
        # No instance in the folder is said before the lock, and so is another key.
        early = ["let before = checked(&instance)?;", "if before.ready.is_none() {", "same_boot_state(&before, boot)?;",
                 f"let lock = lock({held})?"] if "locked" in self.stages else [f"let lock = lock({held})?"]
        self.assertEqual(sorted(early, key=opened.index), early)
        revert = instance.split("pub fn revert(")[1].split("\n}")[0]
        if "locked" in self.stages:
            # What a going back does under the lock, and what is refused there changes nothing.
            self.assertIn("match go_back(&instance, check, if_unstarted, manifest, ready) {", revert)
            self.assertIn("lock.refused(&instance);", revert)
            revert += instance.split("\nfn go_back(")[1].split("\n}")[0]
        self.assertIn('let not_unused = |why: String| Problem::Update("not-unused", why)', revert)
        self.assertIn("let (instance, lock, manifest, ready) = open(instance, boot).map_err" if "locked" in self.stages
                      else "let (_lock, manifest, ready) = open(instance, boot).map_err", revert)
        damaged = '"damaged" | "replaced" | "leftover"' if "locked" in self.stages else '"damaged"'
        self.assertIn(f'Problem::Refused({damaged}, why) if if_unstarted.is_some() => not_unused(why)', revert)
        self.assertIn("Problem::Io(e) if if_unstarted.is_some() => not_unused(e.to_string())", revert)
        check = revert.index("let found = check(")
        self.assertLess(check, revert.index("manifest.save(instance)?" if "locked" in self.stages
                                            else "manifest.write(instance)?"))
        guard = revert[revert.index("open(instance, boot).map_err"):check]
        self.assertIn("if let Some(number) = if_unstarted", guard)
        self.assertIn("if ready.current.number != number", guard)
        self.assertIn("if !unused(&now, &ready)" if "locked" in self.stages else "if !unstarted(instance, &ready)", guard)
        self.assertEqual(guard.count("return Err(not_unused("), 2)
        unused = instance.split("fn unstarted(")[1].split("\n}")[0]
        if "locked" in self.stages:
            # `state` asks by the name, a going back by the folder it has open and on record.
            self.assertIn("matches!(release(instance, ready.current.number), Ok(Some(folder)) if unused(&folder, ready))", unused)
            unused = instance.split("fn unused(")[1].split("\n}")[0]
            self.assertLess(guard.index("let now = proven(instance, &manifest, ready.current.number)"),
                            guard.index("if !unused(&now, &ready)"))
        self.assertIn("waiting.attempts == 0", unused)
        self.assertIn("&& matches!(whole_folder(&folder, ready), Ok(true))", unused)
        if "locked" in self.stages:
            self.assertIn("&& matches!(folder.found(STARTED), Ok(None))", unused)
            self.assertIn("mark_started(&self.disks)?", instance)
            # Both names lead to the folders that are open, right before the manifest gives one up.
            both = revert.index("for (number, folder) in [(ready.current.number, &now), (previous.number, &before)]")
            self.assertLess(revert.index("let found = check("), both)
            self.assertLess(both, revert.index("manifest.save(instance)?"))
            self.assertIn("if !instance.found(disks(number))?.is_some_and(|found| folder.is(&found).unwrap_or(false))",
                          revert[both:])
        else:
            self.assertIn("folder(instance, ready.current.number)", unused)
            self.assertIn("&& matches!(metadata(&folder.join(STARTED)), Ok(None))", unused)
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
                for answer in CONTRACT["commands"]["update-confirm"]["lockedErrors"]:
                    self.assertEqual("locked" in self.stages, f'"{answer}' in confirm)
                if "locked" in self.stages:
                    self.check_held_instance(confirm, files)
                self.assertIn("ready.waiting.take()", confirm)
                self.assertIn("ready.rollback.entry(location)", confirm)

    def check_held_instance(self, confirm, files):
        """From `locked` on an instance is its engine's by the folder that is open."""
        source, engine = files["instance.rs"], files["cuttlefish.rs"]
        # Not before the start is counted on the disk and Android has said that it reached its
        # data. A processor that has run says nothing: it counts before its first instruction.
        begun = confirm.index("if !held.begun {")
        self.assertLess(confirm.index("if ready.waiting.is_none()"), begun)
        self.assertLess(begun, confirm.index("if !runs {"))
        self.assertIn("pub fn confirm(&self, number: u32, runs: bool)", source)
        self.assertIn('INSTANCE.get().ok_or("there is no instance")?.confirm(number, milestones::reached_data())', engine)
        self.assertIn('if MILESTONES[at] == "data" {\n                DATA.store(true, Ordering::SeqCst);', files["milestones.rs"])
        self.assertLess(engine.index("milestones::begin();"), engine.index("Arc::new(Milestones::default())"))
        # Both folders are the ones this engine opened, right before the manifest gives one up.
        current = confirm.index("if !self.named(number, &self.disks).unwrap_or(false)")
        previous = confirm.index("Some((old, folder)) if *old == gone && self.named(gone, folder).unwrap_or(false) => {}")
        self.assertLess(confirm.index("if !runs {"), current)
        self.assertLess(current, previous)
        self.assertLess(previous, confirm.index("held.change(&self.folder,"))
        begin = source.split("pub fn begin(")[1].split("\n    }")[0]
        # A start changes an instance that is there only from here on, and first of all
        # it makes the ticket of its disks worth nothing.
        self.assertLess(begin.index("self.ahead()?"), begin.index("mark_started(&self.disks)?"))
        self.assertLess(begin.index("mark_started(&self.disks)?"), begin.index("held.count(&self.folder, counts)?"))
        self.assertLess(begin.index("held.count(&self.folder, counts)?"),
                        begin.index("(held.running, held.begun) = (running, true)"))
        # Report a changed identity even on failure. Only clear the recovery
        # request after a successful begin, before the first guest instruction.
        self.assertRegex(engine, r'let begun = instance\.begin\([^\n]*\);\s*tell_of_seed\(instance, &identity_events\);\s*'
                                 r'begun\.map_err\([^\n]*\)\?;\s*clear_recovery_request\(misc\)\?;\s*'
                                 r'let stop = machine\.run\(')
        self.assertEqual(engine.split("\n#[cfg(test)]")[0].count("clear_recovery_request("), 2,
                         "its definition, and the one call after `begin`")
        # The engine keeps its instance in a static, which nothing drops, and both ways out
        # of `exit` skip destructors. So `exit` gives back what a start made that went no
        # further, before either, and a drop does the same.
        leaving = engine.split("pub fn exit(code: i32) -> ! {")[1].split("\n}")[0]
        self.assertIn("if let Some(instance) = INSTANCE.get() {\n        instance.give_back();", leaving)
        for way in ("libc::_exit(code)", "std::process::exit(code)"):
            self.assertLess(leaving.index("instance.give_back();"), leaving.index(way))
        self.assertIn("impl Drop for Instance {\n    fn drop(&mut self) {\n        self.give_back();", source)
        given = source.split("pub fn give_back(&self) {")[1].split("\n    }")[0]
        self.assertIn("let ahead = self.held.try_lock().map_or(true, |held| held.ahead);", given)
        self.assertIn('if !ahead && self.lock.made {\n            let _ = self.folder.remove("vm.lock");', given)
        # The path is used once. After that every name is looked up in the open folder,
        # through no link, and nothing in the module takes a path to a file of the instance.
        self.assertIn("Folder::open_at(above.fd(), &one_name(name)?, libc::O_NOFOLLOW, false)", source)
        self.assertIn("let flags = flags | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC;", source)
        self.assertNotRegex(source, r'\.join\(|PathBuf|fs::(?!DirBuilder|Metadata|Permissions|TryLockError|File\b)\w+\(|'
                                    r'File::(?:open|create|options)\(|libc::(?:open|stat|unlink|rename|mkdir|rmdir|'
                                    r'clonefile|copyfile|getattrlist|statvfs)\(')
        for call in ("openat", "fstatat", "unlinkat", "renameat", "renameatx_np", "mkdirat", "fdopendir", "fclonefileat",
                     "fcopyfile", "fgetattrlist", "fstatvfs"):
            self.assertIn(f"libc::{call}(", source)
        self.assertEqual(sorted(re.findall(r'fn (\w+)(?:<[^>]*>)?\([^)]*: &Path\b', source)),
                         ["adopt", "adopt_as", "named", "open", "open", "open", "open_given", "private_directory",
                          "private_directory_or_new", "revert", "stale_socket", "state", "would_clone"],
                         "a folder is opened, a missing one is asked about, a socket is named, and a message names one")
        self.check_record(source, files)
        # Nor does the engine: the logs, the boot config, the lock state and the recovery request.
        self.assertNotRegex(engine, r'options\.(?:instance|disks|images)\.join\(|instance::check\(')
        self.assertEqual(len(re.findall(r'options\.disks\b', engine)), 1, "only the refusal of a separate --disks")
        self.assertIn("CappedLog::create(instance.folder().clone(), name, LOG_LIMIT)", engine)
        self.assertIn("self.folder.rename(&self.name, older_half(&self.name)).and_then(|_| self.folder.create(&self.name))",
                      engine)
        self.assertIn('let misc = instance.disks().disk("misc.img", true)', engine)
        self.assertIn("fn clear_recovery_request(misc: &fs::File)", engine)
        self.assertIn("keep_bootconfig(instance.folder(), &bootconfig)", engine)
        self.assertIn("instance.check().map_err(", engine)
        self.assertIn("|spec| disks.disk(&spec.path, !spec.read_only)", engine)
        # Both locks say who holds it, also a lock file with a second name, and a start waits
        # for `state` at both.
        self.assertIn('let lock = instance.open_any("vm.lock", libc::O_RDONLY | O_CLOFORK);', source)
        self.assertIn("taken(&instance.0) || lock.is_ok_and(|file| file.metadata().is_ok_and(|found| found.is_file()) "
                      "&& taken(&file))", source)
        self.assertIn('if held(instance) { " held=yes" } else { "" }', source)
        locked = source.split("fn lock(")[1].split("\n}")[0]
        self.assertLess(locked.index("take(&instance.0)?"), locked.index("take(&lock.file)"))
        # A vm.lock that this command makes is known as such, and goes if the command is refused.
        self.assertIn("libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | O_CLOFORK", locked)
        self.assertIn("lock.refused(instance);", locked)
        self.check_gate(source)
        # A folder is made under a name of its own and named by a rename that replaces nothing.
        made = source.split("fn make_as(")[1].split("\n    }")[0]
        self.assertLess(made.index("libc::mkdirat("), made.index("self.sub(new)?"))
        # What a folder needs before anybody finds it under its name: its record and its ticket.
        self.assertLess(made.index("self.sub(new)?"), made.index("first(&folder)?"))
        self.assertLess(made.index("first(&folder)?"), made.index("libc::renameatx_np("))
        self.assertIn("libc::RENAME_EXCL", made)
        # Sockets are never in an instance, and only a socket makes room for one.
        self.assertIn("if runtime == options.instance {", engine)
        self.assertEqual(engine.count("instance.holds(sockets).unwrap_or(true)") + engine.count("instance.folder().holds(sockets).unwrap_or(true)"), 2)
        self.assertIn("Some(found) if found.kind == libc::S_IFSOCK => self.remove(name),", source)
        # With `admission` the modem is inside the engine and listens nowhere.
        listeners = ("control.rs", "virtio/vsock.rs") if "admission" in self.stages else ("control.rs", "modem.rs")
        for module in listeners:
            self.assertIn("crate::instance::stale_socket(path)", files[module])
            self.assertNotIn("remove_file(path)", files[module])
        if "admission" in self.stages:
            self.assertNotRegex(files["modem.rs"], r"UnixListener|stale_socket|\.bind\(")
        self.assertEqual(CONTRACT["flags"]["--runtime"]["required"], "locked")
        # A snapshot has a name that the engine uses for nothing.
        self.assertIn('if !crate::instance::is_label(name) || name.starts_with(\'.\') || !name.ends_with(".bmp") '
                      "|| name.len() == 4 {", files["control.rs"])

    def check_gate(self, source):
        """From `locked` on one function takes anything out of a release's folder, on evidence
        from both sides: what the manifest on the disk lists, and the ticket in the folder."""
        # The call under every removal is there once, and these are all that reach it.
        self.assertEqual(source.count("libc::unlinkat("), 1)
        unlink = source.split("    fn unlink(")[1].split("\n    }")[0]
        self.assertIn("libc::unlinkat(self.fd(), name.as_ptr(), flags)", unlink)
        callers = {name: source.split(f"fn {name}(")[1].split("\n}" if name == "gate" else "\n    }")[0]
                   for name in ("gate", "remove", "remove_folder", "remove_empty", "make")}
        self.assertEqual(sorted(name for name, body in callers.items() for _ in re.findall(r"\.unlink\(", body)),
                         ["gate", "make", "remove", "remove_empty", "remove_folder"])
        self.assertEqual(len(re.findall(r"\.unlink\(", source)), 5)
        self.assertEqual(sorted(re.findall(r"(\w+)\.remove_folder\(", source)), ["above", "instance"])
        self.assertEqual(re.findall(r"(\w+)\.remove_empty\(", source), ["instance"])
        gate = callers["gate"]
        self.assertIn("instance.remove_folder(&name, &folder)?", gate)
        self.assertIn("instance.remove_empty(&name)", gate)
        # Whatever else has a release's folder open takes nothing out of it, and the one
        # rename that reaches into one brings its ticket.
        self.assertEqual(len(re.findall(r"if self\.1 \{\s*return Err\(not_the_gate\(\)\);", source)), 5)
        for name in ("pub fn remove", "pub fn rename", "pub fn fresh", "pub fn put", "fn hand"):
            self.assertIn("return Err(not_the_gate());", source.split(f"    {name}(")[1].split("\n    }")[0], name)
        hand = source.split("    fn hand(")[1].split("\n    }")[0]
        self.assertIn("one_name(TICKET.as_ref())?", hand)
        self.assertEqual(len(re.findall(r"\.hand\(", source)), 1)
        self.assertIn("let release = last.starts_with(b\"disks-\") || last.starts_with(b\".disks-\");", source)
        # The gate reads the manifest from the disk, and only these two call it.
        self.assertIn("let listed = manifest_text(instance)?", gate)
        self.assertEqual(len(re.findall(r"\bgate\(instance, number\)", source)), 2)
        self.assertIn("gate(instance, number)", source.split("\nfn clear(")[1].split("\n}")[0])
        self.assertIn("gate(instance, number)", source.split("\nfn undo(")[1].split("\n}")[0])
        # Nothing is removed before the manifest that gives it up has been synced.
        clear = source.split("\nfn clear(")[1].split("\n}")[0]
        self.assertLess(clear.index("instance.sync()?"), clear.index("gate(instance, number)"))
        # The evidence, on both sides.
        permit = source.split("\nfn permit(")[1].split("\n}")[0]
        for proof in ("(making || manifest.dropping == Some(number))", "&& manifest.folder == Some(own.ino())",
                      "&& found.dev() == own.dev()", "&& on_record",
                      "&& manifest.tickets.get(&number).is_some_and(|ticket| ticketed(&folder, ticket))",
                      "&& (manifest.unused != Some(number) || matches!(folder.found(STARTED), Ok(None)))"):
            self.assertIn(proof, permit)
        self.assertIn("let on_record = manifest.inodes.get(&number).is_some_and(|inode| found.ino() == *inode);", permit)
        # Looked at again right before each file that goes, with the name that still leads
        # to the folder that is open. The ticket goes last, and the folder after it.
        granted = gate.split("let granted = |folder: &Folder|")[1].split("};")[0]
        self.assertIn("instance.found(&name)?.is_some_and(|found| folder.is(&found).unwrap_or(false))", granted)
        self.assertIn("named && stays() && matches!(permit(instance, &manifest, number, &name)?, Permit::Granted(now)", granted)
        emptied = gate.split("Permit::Granted(folder) => folder,")[1]
        order = ["folder.sync()?;", "entries.sort();", "entries.retain(|entry| entry != TICKET && entry != STARTED);",
                 "entries.extend(marked.then(|| STARTED.into()));", "entries.push(TICKET.into());", "step();",
                 "if !granted(&folder)? {", "folder.unlink(&entry, 0)?;", "if !stays() {", "instance.remove_folder(&name, &folder)?;"]
        self.assertEqual(sorted(order, key=emptied.index), order)
        # Without the evidence only an empty folder goes, and nothing lists it to make it so.
        denied = gate.split("Permit::Denied(_) => {")[1].split("Permit::Granted(folder) => folder,")[0]
        self.assertIn("instance.remove_empty(&name)", denied)
        self.assertNotIn("names()", denied)
        self.assertNotIn(".unlink(", denied)
        removed = source.split("fn remove_folder(")[1].split("\n    }")[0]
        self.assertLess(removed.index("folder.is(&found)"), removed.index("libc::AT_REMOVEDIR"))
        # A ticket comes into a folder whole, before the manifest that lists it, and whoever
        # uses a folder makes it worth nothing first, after every check.
        issue = source.split("\nfn issue(")[1].split("\n}")[0]
        # The folder with its new ticket is synced before `issue` returns, and that sync
        # counts: its callers write the manifest that names the ticket afterwards.
        self.assertTrue(issue.rstrip().endswith("instance.hand(&partial, folder)?;\n    folder.sync()"), issue)
        order = ["instance.create(&partial)?", "file.sync_all()?", "instance.hand(&partial, folder)?"]
        self.assertEqual(sorted(order, key=issue.index), order)
        confirm = source.split("pub fn confirm(")[1].split("\n    }")[0]
        self.assertLess(confirm.index("issue(&self.previous"), confirm.index("held.change(&self.folder,"))
        back = source.split("\nfn go_back(")[1].split("\n}")[0]
        self.assertLess(back.index("issue(&now, instance, &ticket)?"), back.index("manifest.save(instance)?"))
        self.assertLess(back.rindex("return Err("), back.index("issue(&now, instance, &ticket)?"))
        self.assertIn("if_unstarted.map(|_| ready.current.number)", back)
        build = source.split("\nfn build<T>(")[1].split("\n}")[0]
        order = ["manifest.tickets.insert(number, ticket.clone());", "manifest.write(instance)?;", "instance.make_as(",
                 "manifest.inodes.insert(number, folder.inode()?);", "issue(folder, instance, &ticket)"]
        self.assertEqual(sorted(order, key=build.index), order)
        ahead = source.split("    fn ahead(")[1].split("\n    }")[0]
        order = ["held.manifest.write(&self.folder)?", "clear(&self.folder, held.manifest.clone())?", "spend(&self.disks)?",
                 "held.ahead = true;"]
        self.assertEqual(sorted(order, key=ahead.index), order)
        taken = source.split("\nfn take_as_found(")[1].split("\n}")[0]
        order = ["whole_folder(&folder, &ready)?", "check(&folder, &ready.rollback)?.vbmeta != found.vbmeta", "spend(folder)?;",
                 "manifest.write(instance)?;"]
        self.assertEqual(sorted(order, key=taken.index), order)
        # A command that is refused leaves nothing: its folder goes through the gate, the
        # manifest gets its bytes back, and a vm.lock that it made goes too.
        undo = source.split("\nfn undo(")[1].split("\n}")[0]
        order = ["gate(instance, number)", "None => instance.remove(MANIFEST),", "Some(text) => write_manifest(instance, text),"]
        self.assertEqual(sorted(order, key=undo.index), order)
        self.assertEqual(len(re.findall(r"undo\(instance, number, &before\);", source)), 2)
        self.assertEqual(len(re.findall(r"lock\.refused\(&?instance\);", source)), 6)
        self.assertIn("if !ahead && self.lock.made {", source)
        # Nor does a start change an instance that is there before `begin`.
        start = source.split("\nfn start(")[1].split("\n}")[0]
        after = start.split("let ready = manifest.ready.clone()")[1]
        for change in ("clear(", ".write(", "spend(", ".save("):
            self.assertNotIn(change, after)

    def check_record(self, source, files):
        """From `locked` on no instance is taken as it is found, unless somebody asks."""
        judged = source.split("\nfn judge_as(")[1].split("\n}")[0]
        self.assertIn("let mut on_record = if manifest.old { ready.waiting.is_none() } else { manifest.folder == Some(own.ino()) };",
                      judged)
        self.assertIn("on_record &= manifest.inodes.get(&release.number).is_some_and(|inode| now == Some((own.dev(), *inode)));",
                      judged)
        self.assertRegex(judged, r'if !taking && !on_record \{\s*return Ok\(replaced\(\)\);')
        # In every state of the manifest, also before a first start is through.
        early = judged.index("if !taking && !manifest.old && manifest.folder.is_some_and(|folder| instance.inode().ok() != Some(folder)) {")
        self.assertLess(early, judged.index("if let Some(ready) = &manifest.ready {"))
        # Only `adopt` looks past the record, and it writes after everything it can check.
        self.assertIn("pub fn adopt(instance: &Path, boot: &Boot, check: Check) -> Result<String, Problem> {\n"
                      "    adopt_as(instance, boot, check, false)\n}", source)
        adopt = source.split("\npub fn adopt_as(")[1].split("\n}")[0]
        taken = source.split("\nfn take_as_found(")[1].split("\n}")[0]
        self.assertEqual((adopt.count("checked_as(&instance, true)"), taken.count("checked_as(instance, true)")), (1, 1))
        self.assertEqual(len(re.findall(r"_as\(&?instance, true\)", source)), 2)
        adopt += source.split("\nfn take_as_found(")[1].split("\n}")[0]
        order = ["else if !held(&instance) {", "let lock = lock(&instance)?", "same_boot_state(&manifest, boot)?",
                 "whole_folder(&folder, &ready)?", "check(&folder, &ready.rollback)?.vbmeta != found.vbmeta",
                 "if copy && ", "instance.remove(IDENTITY)?;", "spend(folder)?;", "manifest.write(instance)?",
                 "Ok(tidy(instance)?)"]
        self.assertEqual(sorted(order, key=adopt.index), order)
        # An older manifest is written anew only by an operation that goes ahead.
        migrate = source.split("\nfn migrate(")[1].split("\n}")[0]
        self.assertNotIn(".write(", migrate)
        ahead = source.split("    fn ahead(")[1].split("\n    }")[0]
        self.assertIn("if held.migrated {\n            held.manifest.write(&self.folder)?;", ahead)
        self.assertEqual(source.count("manifest.old = false"), 0)
        # A going back that nobody asked for looks again right before the manifest gives the disks up.
        revert = source.split("\nfn go_back(")[1].split("\n}")[0]
        again = revert.index("if if_unstarted.is_some() && !unused(&now, &ready) {")
        self.assertLess(revert.index("let found = check("), again)
        self.assertLess(again, revert.index("manifest.save(instance)?"))
        self.assertIn('Some("adopt") => parse_adopt(&args[1..]).and_then(cuttlefish::update)', files["main.rs"])
        self.assertIn("_ if *adopt => instance::adopt_as(instance, &boot, check, *copy),", files["cuttlefish.rs"])
        self.check_identity(source, files)

    def test_identity_log_survives_diagnostics(self):
        if "locked" not in self.stages:
            return
        diagnostics = (ROOT / "Shared/PlayerCore/DiagnosticsBundle.swift").read_text()
        private = diagnostics.split("private static let privateLine = ")[1].split("private static let androidPrivateLine")[0]
        pattern = "".join(re.findall(r'#"(.+?)"#', private))
        self.assertRegex("serial number", pattern)
        for binary, files in self.builds.items():
            lines = re.findall(r'eprintln!\("(\[vmm\] instance: identity: [^"]+)"\);', files["cuttlefish.rs"])
            self.assertEqual(len(lines), 2)
            for line in lines:
                with self.subTest(binary=binary, line=line):
                    self.assertNotRegex(line, pattern)
                    # The only variable text is the reason: length, digits or zero.
                    self.assertNotRegex(line.replace("{why}", ""), r"[{}/]|[a-z]\.[a-z]")

    def check_identity(self, source, files):
        """The instance's seed: who writes it, who takes it, and what is made from it."""
        main, engine, identity = files["main.rs"], files["cuttlefish.rs"], files["identity.rs"]
        # `adopt --copy`, and no other command with that word.
        adopt = main.split("fn parse_adopt(")[1].split("\n}")[0]
        self.assertIn('"--copy" if !copy => copy = true,', adopt)
        self.assertIn('"--instance" | "--avb-key" | "--avb-min-rollback" => {', adopt)
        self.assertIn("rest.push(args.next().ok_or_else(", adopt)
        self.assertNotIn("args.iter().any(", adopt)
        self.assertIn("_ => return Err(USAGE.into()),", adopt)
        self.assertIn("let options = parse_update(&rest)?;", adopt)
        self.assertIn("Ok(UpdateOptions { adopt: true, copy, ..options })", adopt)
        self.assertNotIn('"--copy"', main.replace(adopt, ""))
        self.assertIn("adopt: false, copy: false })", main)
        # One name, in the instance's folder. Only `write_seed` writes it, only `begin` asks
        # for that, last, and only an adopt of a copy removes it.
        self.assertIn('const IDENTITY: &str = "identity";', source)
        named = len(re.findall(r"\bIDENTITY\b", source))
        reads = source.split("\nfn seed_of(")[1].split("\n}")[0]
        writes = source.split("\nfn write_seed(")[1].split("\n}")[0]
        taken = source.split("\nfn take_as_found(")[1].split("\n}")[0]
        errors = source.split("\nfn of_seed(")[1].split("\n}")[0]
        # The name comes where it is said, read, written, tidied and removed, in the errors
        # about it, and nowhere else.
        self.assertEqual(named, 1 + sum(len(re.findall(r"\bIDENTITY\b", part)) for part in (reads, writes, taken, errors))
                         + source.count("[MANIFEST, TICKET, IDENTITY]"))
        self.assertEqual(source.count("[MANIFEST, TICKET, IDENTITY]"), 1)
        self.assertEqual(source.count("write_seed("), 2)
        self.assertEqual(source.count("instance.remove(IDENTITY)"), 1)
        # After what a start gives up has gone, which can make room, and before anything
        # says that Android ran: a start that cannot write it is no failed start of an update.
        begin = source.split("pub fn begin(")[1].split("\n    }")[0]
        order = ["self.ahead()?", "write_seed(&self.folder, &self.seed).map_err(of_seed)?",
                 "(held.renew, held.renewed) = (None, Some(why))", "self.folder.sync().map_err(of_seed)?",
                 "mark_started(&self.disks)?",
                 "held.count(&self.folder, counts)?", "(held.running, held.begun) = (running, true)"]
        self.assertEqual(sorted(order, key=begin.index), order)
        # A file that holds no seed is replaced, and the start says why: in the log, and
        # to whoever listens. What is no file of its own is an error with the file's name.
        reads = source.split("\nfn seed_of(")[1].split("\n}")[0]
        self.assertEqual(quoted(reads.split("instance.found(IDENTITY)")[1])[-3:], ["length", "digits", "zero"])
        self.assertEqual(reads.count(".map_err(of_seed)?"), 2)
        self.assertIn('format!("{IDENTITY} in the instance: {e}")', source.split("\nfn of_seed(")[1].split("\n}")[0])
        told = engine.split("\nfn tell_of_seed(")[1].split("\n}")[0]
        self.assertIn('eprintln!("[vmm] instance: identity: replaced: ', told)
        self.assertIn('events.emit_sticky("identity replaced".into());', told)
        self.assertIn('eprintln!("[vmm] instance: identity: new: ', told)
        # On reboot, existing connections can reach the new stream as soon as
        # attach publishes its controls. Prime it before that or any new listener.
        boot = engine.split("\nfn boot(")[1].split("\n}")[0]
        order = ["let frame_handle = frames.handle()", "if instance.seed_replaced()",
                 'frame_handle.emit_sticky("identity replaced".into())']
        if "admission" in self.stages:
            order.extend(["let controls = Controls::new(", "control::attach(controls);"])
            self.assertEqual(boot.count("control::attach("), 1)
            if files is self.builds["avo-vmm-dev"]:
                order.append('control::listen(&runtime.join("control.sock"))?')
            else:
                self.assertNotIn("control::listen(", boot)
            order.append("channel.serve(|| app_gone())?")
        else:
            order.append("control::serve(")
        order.append("let begun = instance.begin(")
        self.assertEqual(sorted(order, key=boot.index), order)
        self.assertIn("libc::getentropy(bytes.as_mut_ptr().cast(), bytes.len())", source.split("\nfn new_seed(")[1].split("\n}")[0])
        # `state` and the manifest say nothing of it.
        for part in ("\nfn told(", "\nimpl Manifest {"):
            self.assertNotRegex(source.split(part)[1].split("\n}\n")[0], r"(?i)seed|identity")
        # Everything of an instance's own comes from the seed, each by a label of its own.
        self.assertEqual(sorted(re.findall(r'self\.derived\((?:&format!\()?"([^"]+)"', identity)), ["card {index}", "serial", "wifi"])
        self.assertIn('input.extend_from_slice(b"avo-vmm instance identity 1\\0");', identity)
        self.assertNotRegex(identity, r"IOPlatform|gethostname|sysctl|getifaddrs|uname\(")
        self.assertIn("set(identity::SERIAL_KEY, &seed.serial());", engine)
        self.assertIn("set(identity::WIFI_KEY, &seed.wifi_prefix().to_string());", engine)
        self.assertIn("let mut nic = Net::new(Seed::new(*instance.seed()).card(index));", engine)
        self.assertNotIn("AVO00001", engine)
        self.assertNotIn('"5554"', engine)
        self.assertEqual(engine.count("Net::new("), 1)
        # What is kept of the bootconfig beside the logs does not say them.
        self.assertIn('instance.put("bootconfig.txt", identity::unsaid(bootconfig).as_bytes())', engine)
        self.assertEqual(len(re.findall(r'\.(?:put|create|kept|fresh)\("bootconfig\.txt"', engine)), 1)
        # The modem's IMEI is Cuttlefish's and the same everywhere. The README says why.
        self.assertIn('const IMEI: &str = "867400022047199";', files["modem.rs"])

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
                    extra += instance["lockedWords"] if "locked" in self.stages else []
                    self.assertEqual(set(words), set(instance["words"] + extra))

    def test_state(self):
        for binary, files in self.builds.items():
            if "instance.rs" not in files:
                continue
            with self.subTest(binary=binary):
                source = files["instance.rs"]
                state = source.split("pub fn state(")[1].split("\n}")[0]
                if "locked" in self.stages:
                    # `state` opens the folder, and `told` reads what is in it.
                    self.assertIn("Ok(folder) => told(&folder),", state)
                    self.assertIn('Ok(format!("state=none clone={}"', state)
                    state = source.split("fn told(")[1].split("\n}")[0]
                keys = set(re.findall(r'\b([a-z][a-z-]*)=', state))
                self.assertEqual(keys, dict(self.entries("state")).keys())
                values = re.findall(r'state=([a-z-]+)', state)
                if "locked" in self.stages:
                    # One line for a word alone, two for a folder that is left over, with its
                    # name and without, and one with the releases.
                    self.assertEqual(values.count("damaged"), 4)
                    values = [value for at, value in enumerate(values) if value != "damaged" or at == values.index("damaged")]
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
                if "locked" in self.stages:
                    # These two say more than a word: which folder, and which releases.
                    reasons += re.findall(r'reason=([a-z-]+)', state)
                    # The folder is named as the engine saw it there, or not at all.
                    self.assertIn('"state=damaged reason=leftover-disks leftover={name}{held}"', state)
                    self.assertIn('Look::Leftover(None) => return Ok(format!("state=damaged reason=leftover-disks{held}"))', state)
                    self.assertIn("let seen = matches!(instance.found(&name), Ok(Some(_))).then_some(name);", source)
                    forms = [form.replace("<n>", "{number}") for form in CONTRACT["state"]["leftover"]["forms"]]
                    for form in forms:
                        self.assertIn(f'format!("{form}")', source)
                    self.assertTrue(CONTRACT["state"]["leftover"]["optional"])
                    self.assertIn('String::from("state=damaged reason=replaced-disks")', state)
                    self.assertRegex(state, r'write!\(line, " current=\{current\}"\)[^}]*\}?\s*if let Some\(previous\) = previous '
                                            r'\{\s*write!\(line, " previous=\{previous\}"\)')
                known = CONTRACT["state"]["reason"]
                self.assertEqual(set(reasons), set(known["values"] + (known["lockedValues"] if "locked" in self.stages else [])))
                for value in CONTRACT["state"]["clone"]["values"]:
                    self.assertIn(f'"{value}"', state)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tree", type=Path)
    parser.add_argument("--engine", choices=ENGINES, default=CONTRACT["activeEngine"])
    options, remaining = parser.parse_known_args()
    TREE, ENGINE = options.tree.resolve(), options.engine
    unittest.main(argv=[sys.argv[0], *remaining])
