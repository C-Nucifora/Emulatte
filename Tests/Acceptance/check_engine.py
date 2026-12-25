"""Check both variants in a fresh Tools/Engine/engine-source.sh checkout.

Run separately from unittest discovery so the offline tests never need Git or
an upstream download. The Linux CI job prepares the same checkout as Engine CI.
"""

from pathlib import Path
import re
import subprocess
import sys
import unittest

from engine_contract import CONTRACT, quoted, without_comments


def git(*args):
    return subprocess.check_output(["git", "-C", TREE, *args], text=True)


def sources(revision):
    root = "engine/hvf/vmm/src/"
    files = git("ls-tree", "--name-only", "-r", revision, root).splitlines()
    result = {}
    for path in files:
        name = path[len(root):]
        if name in ("main.rs", "control.rs", "features.rs", "cuttlefish.rs", "instance.rs",
                    "avb.rs", "milestones.rs", "frames.rs", "camera.rs", "modem.rs", "sensors.rs",
                    "gnss.rs", "link.rs", "virtio/gpu/render.rs",
                    "virtio/gpu/surfaces.rs", "virtio/sound/tap.rs"):
            source = git("show", f"{revision}:{path}")
            result[name] = without_comments(source.split("mod tests {")[0])
    return result


class EngineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        commits = git("log", "--reverse", "--format=%H %s", "upstream..series").splitlines()
        first = next(line.split()[0] for line in commits if line.split()[1] == "harden")
        cls.builds = {"avo-vmm": sources("series"), "avo-vmm-dev": sources(first + "^")}

    def entries(self, files, group):
        # Staged patches can land separately. Never infer presence from the
        # word under test: removing it must still break the check.
        for name, item in CONTRACT[group].items():
            marker = "milestones.rs" if name in ("milestone", "milestones") else "instance.rs"
            if item["status"] == "held-avb" and "avb.rs" in files:
                yield name, item
            elif item["status"] == "main" or (item["status"] == "held" and marker in files):
                yield name, item

    def test_features_and_variant(self):
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                main = files["main.rs"]
                self.assertIn(f'const VARIANT: &str = "{CONTRACT["variants"][binary]}"', main)
                features = files["features.rs"]
                body = re.search(r'const FEATURES:.*?=\s*\[(.*?)\];', features, re.S)
                self.assertIsNotNone(body)
                expected = [word for word, item in self.entries(files, "features")
                            if binary in item["variants"]]
                self.assertCountEqual(quoted(body[1]), expected)
                self.assertIn('FEATURES.join(" ")', features)
                self.assertIn("features::line()", main)
                self.assertIn("features::line()", files["control.rs"])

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
                self.assertEqual(names, {name for name, _ in self.entries(files, "commands")})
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

    def test_event_formats(self):
        for binary, files in self.builds.items():
            source = "\n".join(files.values())
            # Count formatted arguments, including the named ones in Rust.
            formats = re.findall(r'(?:format!|emit(?:_sticky)?)\(\s*"([^"]+)"', source)
            for name, entry in self.entries(files, "events"):
                for args in entry["args"]:
                    with self.subTest(binary=binary, event=name, args=args):
                        fields = [name, *args.split()]
                        matches = [s for s in formats if s.split()[:1] == [name]]
                        self.assertTrue(any(len(s.split()) == len(fields) and all(
                            value.startswith("{") or value in field.split("|")
                            for value, field in zip(s.split(), fields)) for s in matches), matches)
            if "milestones.rs" in files:
                words = re.search(r'const MILESTONES:.*?=\s*\[(.*?)\];', files["milestones.rs"], re.S)
                self.assertEqual(quoted(words[1]), CONTRACT["events"]["milestone"]["args"][0].split("|"))

    def test_cli(self):
        for binary, files in self.builds.items():
            main = files["main.rs"]
            verbs = set(re.findall(r'Some\("([\w-]+)"\)', main.split("fn main()")[1]))
            flags = dict(re.findall(r'^\s*"(--[\w-]+)" => (.*?)(?=^\s*"(?:--|$)|^\s*other )',
                                    main, re.M | re.S))
            self.assertIn(f'Some("{CONTRACT["flags"]["--gpu"]["arg"]}")', main)
            for camera in CONTRACT["flags"]["--cameras"]["arg"].split("|"):
                self.assertIn(f'"{camera}" =>', files["camera.rs"])
            for group, found in (("verbs", verbs), ("flags", flags)):
                active = dict(self.entries(files, group))
                for name in CONTRACT[group]:
                    with self.subTest(binary=binary, name=name):
                        self.assertEqual(name in found, name in active)
                        if group == "flags" and name in active:
                            self.assertEqual("value(i)" in flags[name], "arg" in active[name])

    def test_exits(self):
        for binary, files in self.builds.items():
            with self.subTest(binary=binary):
                engine = files["cuttlefish.rs"]
                codes = dict(re.findall(r'const (EXIT_\w+): i32 = (\d+);', engine))
                expected = {entry["constant"]: code for code, entry in self.entries(files, "exits")
                            if "constant" in entry}
                self.assertEqual(codes, expected)
                for code, entry in self.entries(files, "exits"):
                    if "constant" not in entry:
                        self.assertIn(f"cuttlefish::exit({code})", files["main.rs"])
                    if "subject" in entry:
                        subject = entry["subject"].replace("<instance>", "{}")
                        self.assertRegex(engine, rf'error: {re.escape(subject)}:[^\n]*\n\s*exit\({entry["constant"]}\)')
                if "avb.rs" in files:
                    avb = files["avb.rs"]
                    words = re.findall(r'(?:refuse\([^,]+, |word: )"([\w-]+)"', avb)
                    self.assertEqual(set(words), set(CONTRACT["exits"]["78"]["words"]))
                    self.assertIn('self.partition, self.word, self.why', avb)
                if "instance.rs" in files:
                    words = re.findall(r'(?:refused|Problem::Refused)\("([\w-]+)"', files["instance.rs"])
                    self.assertEqual(set(words), set(CONTRACT["exits"]["81"]["words"]))

    def test_state(self):
        for binary, files in self.builds.items():
            if "instance.rs" not in files:
                continue
            with self.subTest(binary=binary):
                source = files["instance.rs"]
                state = source.split("pub fn state(")[1].split("\n}")[0]
                keys = set(re.findall(r'\b([a-z][a-z-]*)=', state))
                self.assertEqual(keys, dict(self.entries(files, "state")).keys())
                for key in ("state", "boot"):
                    self.assertCountEqual(re.findall(rf'{key}=([a-z-]+)', state),
                                          CONTRACT["state"][key]["values"])
                reasons = re.findall(r'Look::Damaged\("([a-z-]+)"\)', source)
                self.assertEqual(set(reasons), set(CONTRACT["state"]["reason"]["values"]))
                for value in CONTRACT["state"]["clone"]["values"]:
                    self.assertIn(f'"{value}"', state)


if __name__ == "__main__":
    TREE = Path(sys.argv.pop(1)).resolve()
    unittest.main()
