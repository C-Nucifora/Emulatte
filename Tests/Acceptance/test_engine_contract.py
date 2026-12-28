"""Offline checks for Tools/Engine/contract.json. See also check_engine.py."""

from contextlib import ExitStack
import inspect
import itertools
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

from engine_contract import CONTRACT, ENGINES, ROOT, UPDATE_ONLY, quoted, without_comments
from protocol import command, connect, Unsupported
from sim import Control, Simulator


def examples(name, entry):
    """An example of every alternative and optional suffix, including a bare touch."""
    for form in entry["args"]:
        fields = []
        for token in form.split():
            if token.endswith(("?", "*")):
                for values in itertools.product(*fields):
                    yield " ".join((name, *values))
            field = token.rstrip("?*+")
            fields.append([CONTRACT["samples"][field]] if "<" in field else field.split("|"))
        for values in itertools.product(*fields):
            yield " ".join((name, *values))


class SchemaTests(unittest.TestCase):
    def test_schema(self):
        fields = {
            "features": {"variants", "sim", "smoke", "releaseRequired", "diskCounters",
                         "measuredDiskCounters", "outsideDiskCounters"},
            "commands": {"args", "sim", "reply", "errors", "errorPrefix", "errorExamples", "lockedErrors"},
            "events": {"args", "sim"},
            "verbs": {"args", "options", "engineOnly", "feature"},
            "flags": {"arg", "feature", "required"},
            "exits": {"constant", "subject", "words", "partition", "feature", "updateWords", "guardedWords", "lockedWords"},
            "state": {"type", "values", "updateValues", "lockedValues", "forms", "optional"},
        }
        metadata = {"version", "variants", "samples", "engineStages", "activeEngine", "connections"}
        self.assertEqual(set(CONTRACT), fields.keys() | metadata)
        self.assertEqual(ENGINES, ["main", "instances", "updates", "extended", "guarded", "measured", "audio", "outside", "locked", "admission"])
        self.assertEqual(CONTRACT["version"], 2)
        self.assertIn(CONTRACT["activeEngine"], ENGINES)
        self.assertEqual(set(CONTRACT["variants"]), {"avo-vmm", "avo-vmm-dev"})
        for group, allowed in fields.items():
            for name, item in CONTRACT[group].items():
                with self.subTest(group=group, name=name):
                    self.assertLessEqual(item.keys(), allowed | {"status", "app"})
                    self.assertIn(item["status"], ENGINES)
                    self.assertIn(item.get("app"), (None, "main", "held", "network", "space", "guarded"))
                    self.assertIn(item.get("smoke"), (None, "main", "held", "network", "space", "guarded", "locked", "optional"))
                    if "sim" in item:
                        self.assertIs(item["sim"], True)
                    if group == "features":
                        self.assertLessEqual(set(item["variants"]), CONTRACT["variants"].keys())
                        self.assertTrue(item["variants"])
                        if "releaseRequired" in item:
                            self.assertIs(item["releaseRequired"], True)
                    if "feature" in item:
                        feature = CONTRACT["features"][item["feature"]]
                        self.assertEqual(item["status"], feature["status"])
                    if group in ("commands", "events", "verbs"):
                        self.assertTrue(list(examples(name, item)))
                    if group == "state":
                        self.assertNotEqual("values" in item, "type" in item)
                        if "type" in item:
                            self.assertIn(item["type"], ("positive", "unsigned", "date", "sha256",
                                                         "label-or-dash", "version", "folder"))
                    if group == "exits":
                        self.assertTrue(name.isdigit())
                        if "words" in item:
                            self.assertTrue(item["subject"])
                    for key, value in item.items():
                        if isinstance(value, list):
                            self.assertEqual(len(value), len(set(value)), key)

    def test_launch_forms(self):
        boot = CONTRACT["verbs"]["cuttlefish"]
        flags = CONTRACT["flags"]
        fields = " ".join(boot["args"] + boot["options"]).split()
        self.assertCountEqual([field for field in fields if field.startswith("--")], flags.keys() - UPDATE_ONLY)
        for i, field in enumerate(fields):
            if field.startswith("--"):
                arg = flags[field].get("arg")
                if arg:
                    self.assertIn(fields[i + 1], (arg, f"<{arg}>"))
                elif i + 1 < len(fields):
                    self.assertTrue(fields[i + 1].startswith("--"))
        forms = []
        for verb in ("update", "revert"):
            prefix = "<images>" if verb == "update" else "--revert"
            for floor in ("", " --avb-min-rollback <index>"):
                line = prefix + " --instance <dir> --avb-key <file>" + floor
                forms.append(line)
                if verb == "update":
                    forms.append(line + " --label <label>")
                else:
                    forms.append(line + " --if-unstarted <current>")
        self.assertCountEqual(forms, CONTRACT["verbs"]["update"]["args"])

    def test_output_gain(self):
        self.assertCountEqual(CONTRACT["features"]["output-gain"]["variants"], CONTRACT["variants"])
        for flag in ("--output-gain", "--output-muted"):
            self.assertEqual(CONTRACT["flags"][flag]["feature"], "output-gain")
        commands = CONTRACT["commands"]
        self.assertEqual(commands["output-gain"]["args"], ["<gain>"])
        self.assertEqual(commands["output-mute"]["args"], ["on|off"])
        self.assertEqual(commands["output-level"]["args"], [""])
        self.assertEqual(commands["output-level"]["reply"], "gain=<gain> mute=on|off")
        for name in ("output-gain", "output-level", "output-mute"):
            self.assertEqual(commands[name]["errorPrefix"], "error ")
            self.assertTrue(commands[name]["errorExamples"])
            for example in commands[name]["errorExamples"]:
                self.assertTrue(example.startswith(commands[name]["errorPrefix"]))

    def test_adopt_forms(self):
        """`adopt`, and with `--copy` for an instance that is a copy of another one."""
        forms = [copy + "--instance <dir> --avb-key <file>" + floor
                 for copy in ("", "--copy ") for floor in ("", " --avb-min-rollback <index>")]
        self.assertCountEqual(forms, CONTRACT["verbs"]["adopt"]["args"])
        copy = CONTRACT["flags"]["--copy"]
        self.assertEqual(copy, {"status": "locked", "app": "held", "feature": "instance-identity"})
        self.assertIn("--copy", UPDATE_ONLY)
        identity = CONTRACT["features"][copy["feature"]]
        self.assertCountEqual(identity["variants"], CONTRACT["variants"])
        self.assertEqual((identity["status"], identity["smoke"]), ("locked", "locked"))
        # Exercise the option parser, including a path named like the flag.
        smoke = [sys.executable, "-B", str(ROOT / "Tests/UISmoke/avo-vmm")]
        with tempfile.TemporaryDirectory() as folder:
            for flags, code in (([], 81), (["--copy"], 81), (["--copy", "--copy"], 2)):
                result = subprocess.run([*smoke, "adopt", *flags, "--instance", "--copy", "--avb-key", "key"],
                                        cwd=folder, capture_output=True, text=True)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(list(Path(folder).iterdir()), [])

    def test_connections(self):
        passed = CONTRACT["connections"]
        self.assertEqual(CONTRACT["flags"][passed["flag"]]["feature"], passed["feature"])
        self.assertCountEqual(CONTRACT["features"][passed["feature"]]["variants"], CONTRACT["variants"])
        for name in ("record", "answer"):
            end = 0
            for offset, size in passed[name].values():
                self.assertEqual(offset, end)
                end += size
            self.assertEqual(end, passed["bytes"])
        self.assertCountEqual(passed["displays"], [f"{kind} {role}" for kind in passed["kinds"] for role in passed["roles"]])
        self.assertNotIn(passed["leaseEnd"]["kind"], passed["kinds"].values())
        # The app answers its launchers in the same byte, with reasons of its own from 16 on.
        self.assertEqual(passed["resultsBelow"], 16)
        self.assertTrue(all(0 <= result < passed["resultsBelow"] for result in passed["results"].values()))
        self.assertEqual(passed["guestPorts"].keys(), passed["roles"].keys())
        self.assertLessEqual(passed["windowCommands"].keys(), CONTRACT["commands"].keys())
        self.assertLessEqual(set(passed["windowEvents"]), CONTRACT["events"].keys())
        for name, reach in passed["windowCommands"].items():
            forms = CONTRACT["commands"][name]["args"]
            # A command that names a display is never open to every window.
            self.assertEqual("own" in reach, any("<display>" in form for form in forms), name)
        for example in passed["errorExamples"]:
            self.assertTrue(example.startswith(passed["errorPrefix"]))

    def test_parallel_pipelines(self):
        """An engine switch for the lab. It is no flag of the app's (test_arguments holds the
        app to the flags table), and the renderer's patch reads the variable that the
        engine's patch sets."""
        feature = CONTRACT["features"]["parallel-pipelines"]
        self.assertEqual(feature, {"status": "locked", "variants": ["avo-vmm", "avo-vmm-dev"]})
        self.assertIn("--parallel-pipelines", CONTRACT["verbs"]["cuttlefish"]["engineOnly"])
        self.assertNotIn("--parallel-pipelines", CONTRACT["flags"])
        patches = ROOT / "Tools/Engine"
        engine, = (patches / "patches").glob("????-add-a-switch-for-pipelines-made-at-once.patch")
        engine = engine.read_text()
        renderer = (patches / "renderer-patches/0008-let-pipelines-of-several-threads-compile-together.patch").read_text()
        self.assertIn('+pub const PARALLEL_PIPELINES: &str = "AVO_PARALLEL_PIPELINES";', engine)
        self.assertIn('+    static const bool overlap = pipelinesOverlapFor(getenv("AVO_PARALLEL_PIPELINES"));', renderer)
        # Only the two commands that make pipelines, and each gives its number up once.
        self.assertEqual(renderer.count("+                LongCommand longCommand(seqnoPtr, m_queueSubmitWithCommandsEnabled,"), 2)
        self.assertEqual(renderer.count("+                longCommand.done();"), 2)
        self.assertEqual(renderer.count("-                    seqnoPtr->fetch_add(1, std::memory_order_seq_cst);"), 2)

    def test_guarded_revert(self):
        guard = CONTRACT["flags"]["--if-unstarted"]
        self.assertEqual(guard["feature"], "guarded-revert")
        self.assertEqual(guard["arg"], "current")
        self.assertEqual(CONTRACT["features"][guard["feature"]]["variants"], ["avo-vmm"])
        self.assertEqual(CONTRACT["state"]["started"], {"status": "guarded", "values": ["yes", "no"]})
        self.assertEqual(CONTRACT["exits"]["80"]["guardedWords"], ["not-unused"])

    def test_later_disk_counters(self):
        # Engines of earlier stages have the same words without these, so `diskCounters` must not list them.
        later = CONTRACT["features"]["stats"]["measuredDiskCounters"]
        self.assertEqual(later, ["disk.punch_unsupported", "disk.punch_us", "disk.punch_max_us"])
        outside = CONTRACT["features"]["stats"]["outsideDiskCounters"]
        self.assertEqual(outside, ["disk.discard_outside"])
        for feature in CONTRACT["features"].values():
            self.assertFalse(set(later + outside) & set(feature.get("diskCounters", [])))


class SwiftSourceTests(unittest.TestCase):
    """The Linux package omits the Mac launch code. Check its literals here."""

    @classmethod
    def setUpClass(cls):
        cls.files = {p.stem: without_comments(p.read_text(encoding="utf-8"))
                     for folder in ("Runtime/Engine", "Shared/PlayerCore", "macOS/Player")
                     for p in (ROOT / folder).glob("*.swift")}
        cls.held = "InstanceState" in cls.files
        cls.network = "public let localNetworkGuard: Bool" in cls.files["RuntimeGates"]
        cls.guarded = (ENGINES.index(CONTRACT["activeEngine"]) >= ENGINES.index("guarded")
                       or "guardedRevert" in cls.files.get("InstanceState", "")
                       or "ifUnstarted" in cls.files.get("InstanceEngine", ""))

    def expected(self, group):
        stages = {"main", "held"} if self.held else {"main"}
        if self.network:
            stages.add("network")
        if "public let spaceReturn: Bool" in self.files["RuntimeGates"]:
            stages.add("space")
        if self.guarded:
            stages.add("guarded")
        return {name for name, item in CONTRACT[group].items() if item.get("app") in stages}

    def test_engine_feature_checks(self):
        source = "\n".join(self.files.values())
        words = set(re.findall(r'\b(?:engine|features)\.contains\("([\w-]+)"\)', source))
        for match in re.finditer(r'static let (?:features?|\w+Feature)(?:: Set<String>)? = (.+)', source):
            words.update(quoted(match[1]))
        if self.held:
            words.update(quoted(self.files["InstanceState"].split("public struct InstanceState")[0]))
        self.assertEqual(words, self.expected("features"))

    def test_local_network_consent(self):
        if not self.network:
            return
        gates = self.files["RuntimeGates"]
        flag = "--allow-local-network"
        feature = CONTRACT["flags"][flag]["feature"]
        self.assertIn("public var allowLocalNetwork = false", gates)
        self.assertIn("decodeIfPresent(Bool.self, forKey: .allowLocalNetwork) ?? false", gates)
        self.assertIn(f'localNetworkGuard = engine.contains("{feature}")', gates)
        self.assertIn('if gates.localNetworkGuard && saved.allowLocalNetwork '
                      f'{{ arguments.append("{flag}") }}', gates)
        smoke = (ROOT / "Tests/UISmoke/avo-vmm").read_text()
        self.assertIn(f'parser.add_argument("{flag}", action="store_true")', smoke)
        self.assertIn("allowLocalNetwork=args.allow_local_network", smoke)

    def test_release_requirements(self):
        script = (ROOT / "Tools/Release/common.sh").read_text()
        release = script.split("check_release_engine() {")[1].split("\n}")[0]
        words = re.search(r'for word in ([\w -]+); do', release)[1].split()
        required = {word for word, item in CONTRACT["features"].items() if item.get("releaseRequired")}
        self.assertCountEqual(words, required)
        network = CONTRACT["flags"]["--allow-local-network"]["feature"]
        update = CONTRACT["verbs"]["update"]["feature"]
        boot_required = {item["feature"] for flag, item in CONTRACT["flags"].items()
                         if flag.startswith("--avb-")}
        self.assertEqual(required, boot_required | {network, "instance-state", update})
        boot = self.files["VerifiedBoot"]
        self.assertEqual(set(re.findall(r'features\.contains\("([\w-]+)"\)', boot)), boot_required)
        flag = "--avb-min-rollback"
        feature = CONTRACT["flags"][flag]["feature"]
        self.assertIn(f'minimum == nil || features.contains("{feature}")', boot)
        self.assertIn("minimumRollback: floors?.rollbackIndex", boot)
        minimum = "minimumRollback" if self.held else "minimum"
        path = "key.path" if self.held else "file.path"
        self.assertIn(f'["--avb-key", {path}] + ({minimum}.map', boot)
        self.assertIn(f'{minimum}.map {{ ["{flag}", String($0)] }}', boot)
        self.assertIn("arguments += try files.boot.arguments(in: runtime)", self.files["RuntimeConfiguration"])
        if self.held:
            self.assertIn("Self.arguments(key: $0, minimumRollback: minimumRollback)", boot)
            self.assertIn('let instanceState = "instance-state"', self.files["InstanceState"])
            self.assertIn(f'let updatesInPlace = "{update}"', self.files["InstanceState"])
            self.assertIn("guard features.contains(EngineWord.instanceState)", self.files["RuntimeConfiguration"])
            tools = self.files["InstanceTools"]
            self.assertIn("try boot.checkEngine(identity: identity, features: features)", tools)
            self.assertIn("guard features.contains(EngineWord.updatesInPlace)", tools)
            for verb in ("update", "revert"):
                call = tools.split(f"try engine.{verb}(")[1].split("\n    }")[0]
                self.assertIn("minimumRollback: boot.minimumRollback", call)
        smoke = (ROOT / "Tests/UISmoke/avo-vmm").read_text()
        self.assertIn(f'parser.add_argument("{flag}", type=int', smoke)

    def test_arguments(self):
        files = ["EngineVersion", "RuntimeConfiguration", "RuntimeGates", "VerifiedBoot", "OutputLevel"]
        if self.held:
            files.append("InstanceEngine")
        text = "\n".join(self.files[file] for file in files)
        flags = set(re.findall(r'"(--[\w-]+)"', text))
        verbs = set(re.findall(r'argument: "(--[\w-]+)"', text))
        verbs.update(re.findall(r'\[\s*"([a-z]+)",\s*(?:\w+\.path|"--)', text))
        self.assertEqual(verbs, self.expected("verbs"))
        self.assertEqual(flags - verbs, self.expected("flags"))
        for flag in flags - verbs:
            values = re.findall(rf'"{flag}"\s*,\s*([^\s,\]]+)', text)
            takes_value = any(not value.startswith('"--') for value in values)
            self.assertEqual(takes_value, "arg" in CONTRACT["flags"][flag], flag)
        self.assertIn('arguments += ["--gpu", "gfxstream", "--gfxstream-dir", renderer.path]', text)
        self.assertIn('process.arguments = arguments + options.arguments', text)
        self.assertIn('arguments += ["--cameras", camera.rawValue]', text)
        self.assertIn('arguments.append("--return-free-memory")', text)
        launch = CONTRACT["verbs"]["cuttlefish"]
        config = self.files["RuntimeConfiguration"]
        base = re.search(r'var arguments = \[\s*"cuttlefish",\s*(.*?)\]', config, re.S)[1]
        fields = [v.strip().strip('"') for v in base.rstrip().rstrip(",").split(",")]
        values = {
            "snapshot.path": "<images>", "images.path": "<images>", "instance.path": "<dir>",
            "runtime.path": "<dir>", "String(selected.dataSizeGiB)": "<GiB>",
            "String(dataSizeGiB)": "<GiB>", "String(cpus)": "<count>", "String(memoryMiB)": "<MiB>",
            r"\(displayWidth)x\(displayHeight)": "<widthxheight>", "String(refreshRate)": "<Hz>",
        }
        self.assertEqual([" ".join(values.get(v, v) for v in fields)], launch["args"])
        options = [form for form in launch["options"] if form.split()[0] in flags]
        self.assertEqual(set(re.findall(r'--[\w-]+', " ".join(launch["args"] + options))),
                         flags - verbs - UPDATE_ONLY)

    def test_update_arguments_when_present(self):
        if not self.held:
            return
        engine = self.files["InstanceEngine"]
        self.assertIn('run(["state", "--instance", instance.path]', engine)
        self.assertEqual(CONTRACT["verbs"]["state"]["args"], ["--instance <dir>"])
        adopt = engine.split("func adopt(")[1].split("\n  }")[0]
        self.assertIn('["adopt", "--instance", instance.path]', adopt)
        self.assertIn('if copy { arguments.append("--copy") }', adopt)
        self.assertIn("if let key { arguments += BootMode.arguments(key: key, minimumRollback: minimumRollback) }", adopt)
        config = self.files["RuntimeConfiguration"]
        self.assertIn('first = ["--label", label]', config)
        self.assertIn('] + first', config)
        self.assertIn('label: InstanceEngine.label(release.identity)', self.files["InstanceTools"])
        for verb, first in (("update", "images.path"), ("revert", '"--revert"')):
            body = engine.split(f"public func {verb}(")[1].split("\n  }")[0]
            self.assertIn(f'["update", {first}, "--instance", instance.path] '
                          '+ BootMode.arguments(key: key, minimumRollback: minimumRollback)',
                          " ".join(body.split()))
            self.assertEqual('arguments += ["--label", label]' in body, verb == "update")
            self.assertEqual('"--if-unstarted"' in body, self.guarded and verb == "revert")

    def test_automatic_revert_when_present(self):
        if not self.guarded:
            return
        tools = self.files["InstanceTools"]
        self.assertIn("features.contains(EngineWord.guardedRevert)", tools)
        self.assertIn("ifUnstarted: automatic ? current : nil", " ".join(tools.split()))
        revert = self.files["InstanceEngine"].split("public func revert(")[1].split("\n  }")[0]
        self.assertIn('["--if-unstarted", String(ifUnstarted)]', revert)
        self.assertLess(revert.index("BootMode.arguments("), revert.index('"--if-unstarted"'))

    def test_only_a_persons_start_can_ask_about_an_instance(self):
        def calls(name):
            return re.findall(r'\bstart\(mayAsk: (.+?)\)$', self.files[name], re.M)

        manager = self.files["RuntimeManager"]
        signature = "func start(mayAsk: Bool = false)"
        self.assertIn(signature, manager)
        start = manager.split(signature, 1)[1].split("\n  }", 1)[0]
        # Follow the origin question, independently of the local callback's name.
        question = re.search(r'let (\w+): @MainActor \(InstanceOrigin\.Refused\)', start)
        self.assertIsNotNone(question)
        self.assertIn(f"ask: mayAsk ? {question[1]} : nil", start)
        # Starting, choosing and switching all stop at the refusal and go on with the answer.
        self.assertIn("try tools.checkOrigin(of: selected.id, snapshot.state)", self.files["RuntimeConfiguration"])
        self.assertEqual(manager.count("InstanceOrigin.settle"), 3)
        self.assertEqual(manager.count("if let answered { try requested.adopt(answered) }"), 3)
        self.assertEqual({name: calls(name) for name in self.files if calls(name)},
                         {"LibraryModel": ["true"], "RuntimeView": ["true"], "BackgroundActivity": ["event == .openApp"]})
        # A bare reference would drop the argument.
        self.assertNotRegex(self.files["RuntimeView"], r"action: session\.start\b")

    def test_command_names(self):
        encoders = ("EngineCommand", "FrameSubscription", "LocationFix", "GamepadReport",
                    "SurfaceProtocol", "OutputLevel")
        text = "\n".join(self.files[name] for name in encoders)
        names = set(re.findall(r'(?:return (?:enabled \? )?|into: |Data\()"([a-z-]+)(?= |")', text))
        queries = self.files["EngineQuery"].split("package static func")[0]
        for cases in re.findall(r'\bcase ([\w, ]+)', queries):
            names.update(cases.split(", "))
        names.update(re.findall(r'static let query = "([a-z-]+)"', self.files["OutputLevel"]))
        self.assertEqual(names, self.expected("commands"))

    def test_event_dispatch(self):
        dispatch = self.files["EngineEvent"].split("switch fields.first")[1].split("default:")[0]
        names = set(quoted(dispatch))
        manager = self.files["RuntimeManager"]
        names.update(re.findall(r'case \.other\((?:let line\) where line.hasPrefix\()?"([a-z-]+) ', manager))
        if self.held:
            self.assertIn("BootMilestones(event:", manager)
            names.add("milestone")
        self.assertIn('case .other("identity replaced") where gates.instanceIdentity:', manager)
        self.assertEqual(names, self.expected("events"))
        # An older engine's `audio playback` line is one more unknown event:
        # it falls through to `default: break`, which does and logs nothing.
        self.assertNotIn("audio", names)
        self.assertNotIn("audio playback", "\n".join(self.files.values()))
        receive = manager.split("private func receive(_ event: EngineEvent)")[1].split("\n  }\n")[0]
        self.assertTrue(receive.rstrip().endswith("default: break\n    }"), receive[-80:])
        # So no event names that engine's sound memory. The app removes the name when an
        # engine of its own has ended, beside the frame names, whatever the engine said.
        finish = manager.split("private func finish() {")[1].split("\n  }\n")[0]
        ended = finish.split("if let process = plan?.process, !process.isRunning {")[1].split("\n    }\n")[0]
        self.assertIn('_ = shm_unlink("/avo.\\(process.processIdentifier).audio")', ended)

    def test_exit_codes_and_words(self):
        boot = self.files["BootFailure"]
        manager = self.files["RuntimeManager"]
        codes = set(re.findall(r'case (\d+):', manager))
        codes.update(re.findall(r'status == (\d+)', boot))
        verified = CONTRACT["exits"]["78"]
        if self.held:
            state = self.files["InstanceState"]
            self.assertIn(f'let boot = "{verified["subject"]}: "', state)
            self.assertIn(f'switch refusal.word(of: "{verified["subject"]}")', boot)
            if self.guarded:
                self.assertIn("let parts = Self.split(rest, into: 3)", state)
                self.assertIn("parts.count == 3, parts.allSatisfy({ !$0.isEmpty })", state)
                self.assertEqual('fields = ["verified boot"] + parts.dropFirst()' in state, verified["partition"])
            else:
                self.assertEqual("Self.split(rest, into: 3).dropFirst()" in state, verified["partition"])
        else:
            self.assertIn(f'"error: {verified["subject"]}: "', boot)
            self.assertEqual("switch fields[1]" in boot, verified["partition"])
        cases = re.findall(r'case ("[^:]+"):', boot)
        self.assertCountEqual(quoted(" ".join(cases)), verified["words"])
        if self.held:
            update = self.files["UpdateFlow"]
            instance = self.files["InstanceText"]
            codes.update(re.findall(r'(?:case |status == |case \()(8\d)', update + instance))
            known = re.search(r'let known = \[(.*?)\]', self.files["InstanceState"])[1]
            self.assertCountEqual(quoted(known), [e["subject"] for e in CONTRACT["exits"].values()
                                                  if "words" in e])
            for number, words in [("80", re.findall(r'case \(80, "([\w-]+)"\)', update)),
                                  ("81", re.findall(r'case "([\w-]+)":', instance))]:
                entry = CONTRACT["exits"][number]
                if number == "80" and self.guarded:
                    words += re.findall(r'refusal\.status == 80,\s*refusal\.word\(of: "update"\) == "([\w-]+)"', update)
                extra = entry.get("guardedWords", []) if self.guarded else []
                if number == "81":
                    recovery = state.split("enum InstanceRecovery:")[1].split("package init?")[0]
                    self.assertCountEqual(re.findall(r"case (\w+)", recovery), entry["lockedWords"])
                self.assertEqual(set(words), set(entry["words"] + entry.get("updateWords", []) + extra))
            fixture = (ROOT / "Tests/UISmoke/instances.py").read_text()
            wipe = CONTRACT["exits"]["82"]
            self.assertIn(f'Refusal(82, "{wipe["subject"]}", "{wipe["words"][0]}"', fixture)
        self.assertEqual(codes, self.expected("exits"))

    def test_instance_protocol_when_present(self):
        if not self.held:
            self.assertNotIn("update-confirm ", self.files["EngineCommand"])
            return
        state = self.files["InstanceState"]
        parser = state.split("public init(line:")[1].split("public struct EngineRefusal")[0]
        keys = set(re.findall(r'(?:fields\[|(?:number|date|digest|flag)\()"([\w-]+)"', parser))
        for args in re.findall(r'try disks\((.*?)\)', parser):
            keys.update(quoted(args))
        expected = {key for key, item in CONTRACT["state"].items()
                    if self.guarded or item["status"] != "guarded"}
        self.assertEqual(keys, expected)
        self.assertIn('fields["leftover"]', parser)
        leftover = CONTRACT["state"]["leftover"]
        self.assertTrue(leftover["optional"])
        self.assertCountEqual(leftover["forms"], ["disks-<n>", ".disks-<n>.new"])
        for form in leftover["forms"]:
            self.assertIn('name == "' + form.replace("<n>", r"\(number)") + '"', parser)
        self.assertIn('held = try flag("held")', parser)
        if self.guarded:
            self.assertIn('started = try flag("started")', parser)
        words = [word for name in ("state", "boot") for word in
                 CONTRACT["state"][name]["values"] + CONTRACT["state"][name].get("updateValues", [])]
        if self.guarded:
            words += CONTRACT["state"]["started"]["values"]
        self.assertCountEqual(re.findall(r'case "([\w-]+)":', parser), words)
        self.assertCountEqual(re.findall(r'\.damaged\(reason: "([\w-]+)"\)', self.files["InstanceText"]),
                              CONTRACT["state"]["reason"]["values"])
        self.assertIn('fields["clone"] != "no"', parser)
        self.assertCountEqual(re.findall(r'\.damaged\(reason: "([\w-]+)"\)', state),
                              CONTRACT["state"]["reason"]["lockedValues"])
        for name, item in CONTRACT["state"].items():
            if item.get("type") in ("positive", "unsigned") and name not in ("current", "previous"):
                minimum = int(item["type"] == "positive")
                self.assertIn(f'number("{name}", from: {minimum})', parser)
            if item.get("type") == "date":
                self.assertIn(f'date("{name}")', parser)
        self.assertCountEqual(re.findall(r'case "milestone (\w+)"', state),
                              CONTRACT["events"]["milestone"]["args"][0].split("|"))
        self.assertIn('return "update-confirm \\(current)"', self.files["EngineCommand"])
        self.assertEqual(re.findall(r'reason.hasPrefix\("([^"]+)"\)', state),
                         CONTRACT["commands"]["update-confirm"]["errors"])
        replies = CONTRACT["commands"]["update-confirm"]["lockedErrors"]
        confirm = state.split("public enum ConfirmAnswer")[1].split("public struct BootMilestones")[0]
        self.assertCountEqual(re.findall(r'case "([^"]+)":', confirm), replies)


class SimulatorTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.runtime = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.sim = stack.enter_context(Simulator(self.runtime))
        self.stack = stack

    def connection(self):
        sock = connect(self.stack, self.runtime / "control.sock", 2)
        return sock, self.stack.enter_context(sock.makefile("rb"))

    def test_dispatch_and_replies(self):
        # Check both directions, including an accidental new simulator command.
        dispatch = inspect.getsource(Simulator.command)
        names = set(re.findall(r'op == "([\w-]+)"', dispatch))
        for choices in re.findall(r'op in \((.*?)\)', dispatch):
            names.update(quoted(choices))
        names.update(re.findall(r'== \["([\w-]+)"\]', inspect.getsource(Control.handle)))
        self.assertEqual(names, {k for k, v in CONTRACT["commands"].items() if v.get("sim")})
        sock, stream = self.connection()
        for name, item in CONTRACT["commands"].items():
            for line in examples(name, item):
                with self.subTest(command=line):
                    if not item.get("sim"):
                        with self.assertRaises(Unsupported):
                            command(sock, stream, line)
                        continue
                    if item.get("reply") == "events":
                        command(*self.connection(), line)
                        continue
                    result = command(sock, stream, line)
                    if item.get("reply") == "words":
                        expected = [word for word, feature in CONTRACT["features"].items()
                                    if feature.get("sim")]
                        self.assertCountEqual(result.split(), expected)
                    elif item.get("reply") == "counters":
                        self.assertRegex(result, r'^(?:[\w.]+=\d+)(?: [\w.]+=\d+)*$')
                    else:
                        self.assertIsNone(result)

    def test_bad_arguments_and_unknown_command(self):
        sock, stream = self.connection()
        for line in ("typo", "stats extra", "features extra", "pause now", "resume now",
                     "display 2", "display 16 64 64", "display 2 64 64 0", "location 91 0",
                     "location off extra", "motion 1 2", "microphone yes", "key 3 2",
                     "gamepad 1", "touch 2 a:b:c", "subscribe 16", "subscribe none 2"):
            with self.subTest(command=line):
                sock.sendall((line + "\n").encode())
                self.assertTrue(stream.readline().startswith(b"error "))

    def test_subscription_does_not_accept_commands(self):
        sock, stream = self.connection()
        command(sock, stream, "subscribe none")
        sock.sendall(b"pause\n")
        self.assertEqual(stream.readline(), b"")
        self.assertIsNone(self.sim.paused)

    def test_disabled_commands_are_not_advertised(self):
        self.sim.unsupported.update(("motion", "stats", "subscribe"))
        self.assertEqual(command(*self.connection(), "features"), "")

    def test_event_stream(self):
        control = self.connection()
        sock, stream = self.connection()
        command(sock, stream, "subscribe 2")
        for line in ("pause", "pause", "resume", "resume", "display 2 96 80", "display 2 off"):
            command(*control, line)
        expected = {k: v for k, v in CONTRACT["events"].items() if v.get("sim")}
        seen = []
        while "frames-off" not in seen:
            name, *args = stream.readline().decode().split()
            seen.append(name)
            fields = expected[name]["args"][0].split()
            self.assertEqual(len(fields), len(args), name)
            for field, value in zip(fields, args):
                if field == "shm:<name>":
                    self.assertRegex(value, r"^shm:/[^/]+$")
                elif field == "<display>":
                    self.assertEqual(value, "2")
                elif "|" in field:
                    self.assertIn(value, field.split("|"))
                else:
                    self.assertTrue(value.isdigit(), (name, field, value))
        self.assertEqual(set(seen), set(expected))
        self.assertEqual(seen[:3], ["paused", "resumed", "frames"])

    def test_smoke_fixture_features(self):
        script = ROOT / "Tests/UISmoke/avo-vmm"
        source = script.read_text()
        words = subprocess.check_output([sys.executable, "-B", script, "--features"], text=True)
        stages = {"main", "held"} if (script.parent / "instances.py").exists() else {"main"}
        if "returnFreeSpace=" in source:
            stages.add("space")
            self.assertIn('parser.add_argument("--return-free-space", action="store_true")', source)
            for counter in CONTRACT["features"]["return-free-space"]["diskCounters"]:
                self.assertIn(f"{counter}=0", source)
        if "allowLocalNetwork=" in source:
            stages.add("network")
        if "held=yes" in (script.parent / "instances.py").read_text():
            stages.add("locked")
        if ENGINES.index(CONTRACT["activeEngine"]) >= ENGINES.index("guarded") or "args.if_unstarted" in source:
            stages.add("guarded")
            self.assertIn('parser.add_argument("--if-unstarted", type=disk_number)', source)
            self.assertIn("args.avb_min_rollback, args.if_unstarted", source)
            fixture = (script.parent / "instances.py").read_text()
            self.assertIn('Refusal(80, "update", "not-unused"', fixture)
            self.assertIn('fields.append("started="', fixture)
        self.assertCountEqual(words.split(), [k for k, v in CONTRACT["features"].items()
                                              if v.get("smoke") in stages])
        optional = re.search(r'words = "([^"]+)" if offers', source)[1].split()
        self.assertCountEqual(optional, [k for k, v in CONTRACT["features"].items()
                                         if v.get("smoke") == "optional"])


if __name__ == "__main__":
    unittest.main()
