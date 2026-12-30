"""Loads Android/GuestService/protocol.json for the protocol tests.

A shape is a JSON type name, a one item list for an array, or an object that
maps field names to shapes. A field name that ends in "?" is optional.
"""

import json
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
GUEST = ROOT / "Android/GuestService"

# "any" is for a value that can have more than one JSON type.
SCALARS = {"string", "integer", "number", "boolean", "any"}
# "content" connects at any time but sends personal data only while unlocked.
LOCKS = {"any", "unlocked", "content"}


def unique_keys(pairs):
    keys = [key for key, _ in pairs]
    repeated = {key for key in keys if keys.count(key) > 1}
    if repeated:
        raise ValueError(f"repeated keys in protocol.json: {sorted(repeated)}")
    return dict(pairs)


def load():
    text = (GUEST / "protocol.json").read_text(encoding="utf-8")
    return json.loads(text, object_pairs_hook=unique_keys)


def names(shape):
    """Every field name in a shape, at any depth, without the optional mark."""
    if isinstance(shape, list):
        return names(shape[0])
    if not isinstance(shape, dict):
        return set()
    found = set()
    for key, value in shape.items():
        found |= {key.rstrip("?")} | names(value)
    return found


def top(shape):
    return {key.rstrip("?") for key in shape}


def optional(shape):
    return {key[:-1] for key in shape if key.endswith("?")}


def field(shape, name):
    """The shape of one field of an object shape."""
    return shape[name] if name in shape else shape[name + "?"]


def java_reads(contract):
    """Field names the guest reads: requests and the Mac's answers to guest requests."""
    found = set(contract["envelope"]["request"]) | top(contract["envelope"]["reply"])
    for op in contract["operations"].values():
        found |= names(op.get("request", {}))
        for followup in op.get("followups", {}).values():
            found |= names(followup.get("request", {}))
        for guest_op in op.get("guest_ops", {}).values():
            found |= names(guest_op.get("reply", {}))
    return found


def java_writes(contract):
    """Field names the guest writes: replies, events and its own requests."""
    found = set(contract["envelope"]["request"]) | top(contract["envelope"]["reply"])
    for op in contract["operations"].values():
        found |= names(op.get("reply", {}))
        for event in op.get("events", {}).values():
            found |= names(event)
        for guest_op in op.get("guest_ops", {}).values():
            found |= names(guest_op.get("request", {}))
            found |= names(guest_op.get("confirmation", {}))
    return found


def codes(contract):
    return {code for op in contract["operations"].values() for code in op.get("codes", [])}


def strip_comments(source):
    """Removes comments from Java or Swift, and leaves string literals alone."""
    pattern = r'("(?:\\.|[^"\\\n])*")|//[^\n]*|/\*.*?\*/'
    return re.sub(pattern, lambda match: match.group(1) or " ", source, flags=re.S)


def sources(*folders):
    return {path.stem: strip_comments(path.read_text(encoding="utf-8"))
            for folder in folders for path in sorted((ROOT / folder).rglob("*"))
            if path.suffix in (".java", ".swift")}


class Java:
    """The guest service, cut down to the classes one operation can reach."""

    def __init__(self):
        self.files = sources("Android/GuestService/src")
        # Startup is no operation's code. Following it would give every operation that
        # checks the lock the accessibility classes too.
        self.files["GuestApplication"] = re.sub(r"\bvoid onCreate\(\).*?^    \}", "",
                                                self.files["GuestApplication"], flags=re.S | re.M)
        handler = self.files["RequestHandler"]
        # One case can name several operations.
        parts = re.split(r'\bcase\s+((?:"[^"]+"\s*,\s*)*"[^"]+")\s*->|\bdefault\s*->', handler)
        self.prelude = parts[0]
        # Private methods of the handler belong to the cases that call them.
        helpers = {match.group(1): match.group() for match in re.finditer(
            r"^    private [\w.<>\[\]]+ (\w+)\(.*?^    \}", handler, flags=re.S | re.M)}
        self.cases = {}
        self.case_names = []
        for labels, body in zip(parts[1::2], parts[2::2]):
            if labels:
                called = [text for name, text in helpers.items() if re.search(rf"\b{name}\(", body)]
                for name in re.findall(r'"([^"]+)"', labels):
                    self.case_names.append(name)
                    self.cases[name] = "\n".join([body, *called])
        self.members = dict((member, kind) for kind, member in
                            re.findall(r"\bfinal\s+(\w+)\s+(m[A-Z]\w*);", handler))
        # Dispatch parameters can supply a case with its receiver, e.g. the scoped displays.
        parameters = re.search(r"boolean handle\(([^)]*)\)", self.prelude)[1]
        self.members.update((name, kind) for kind, name in
                            re.findall(r"([A-Z]\w+) (\w+)", parameters))

    def references(self, text):
        words = set(re.findall(r"\b\w+\b", text))
        words |= {self.members[word] for word in words & set(self.members)}
        return (words & set(self.files)) - {"RequestHandler"}

    def scope(self, op):
        """The dispatch case and every class it reaches, as one string."""
        found = set()
        waiting = self.references(self.cases[op])
        while waiting:
            name = waiting.pop()
            found.add(name)
            waiting |= self.references(self.files[name]) - found
        return "\n".join([self.prelude, self.cases[op]] + [self.files[n] for n in sorted(found)])

    def all(self):
        return "\n".join(self.files.values())


# bool and entry are unqualified helpers. Map.entry is something else.
JAVA_READ = (r"(?:\b(?:requireString|requireInteger|requireBoolean|opt|has)|(?<![.\w])(?:bool|entry))"
             r'\s*\(\s*(?:[\w.]+\s*,\s*)?"{}"')
# Frames are built with put, a JsonWriter's name, Map.of, a frame("event", "field", value)
# helper, a list of alternating names and values called fields, or JSON text written by hand.
JAVA_WRITE = (r'(?:\.put\(\s*"{0}"\s*,|\.name\(\s*"{0}"\s*\)|(?:Map\.of|\bframe)\([^;]*?"{0}"\s*,'
              r'|\bfields\.add\(\s*"{0}"\)|\b(?:string|flag|count)\(\s*"{0}"\s*,|\\"{0}\\":)')
JAVA_EVENT = r'(?:(?:\b(?:event|frame)\(\s*|"event"\s*,\s*)"{0}"|\\"event\\":\\"{0}\\")'


def java_names(pattern, text):
    """Every name that a pattern matches, whichever of its groups caught it."""
    found = re.findall(pattern.replace("{0}", "{}").replace("{}", r"(\w+)"), text)
    return {name for match in found for name in ([match] if isinstance(match, str) else match)
            if name}


def java_codes(text):
    """Error codes passed to RequestException: literals, named constants or `x ? "code" : null`."""
    found = set(re.findall(r'RequestException\([^;]*?,\s*"([a-z_]+)"\s*\)', text))
    found |= set(re.findall(r'RequestException\([^;]*?\?\s*"([a-z_]+)"\s*:\s*null\s*\)', text))
    for constant in re.findall(r"RequestException\([^;]*?,\s*(?:\w+\.)?([A-Z][A-Z_]+)\s*\)", text):
        found |= set(re.findall(rf'\bString\s+{constant}\s*=\s*"([a-z_]+)"', text))
    return found


class Swift:
    """The Mac client, cut down to the files one operation is sent from."""

    def __init__(self):
        self.files = sources("Shared/PlayerCore", "macOS/Player")
        self.shared_types = {}
        for name, text in self.files.items():
            for kind in re.findall(r"^(?:public |package |final )*(?:struct|class|enum|actor) (\w+)",
                                   text, re.M):
                self.shared_types[kind] = name

    def senders(self, op):
        send = rf'(?:\bop\b[^\n]*?|Socket\(\s*)"{re.escape(op)}"'
        return {name for name, text in self.files.items() if re.search(send, text)}

    def sent(self):
        found = set()
        for text in self.files.values():
            found |= set(re.findall(r'(?:\bop:\s*|\blet op = |Socket\(\s*)"([a-z0-9_.]+)"', text))
            # The optional streams use enum raw values and choose the frame
            # request or release at runtime. Match each complete wire name.
            found |= set(re.findall(r'"(vdm\.[^"\n]*)"', text))
        return found

    def scope(self, op):
        """The sender files, plus the files that declare the types they use."""
        found = self.senders(op)
        for name in list(found):
            words = set(re.findall(r"\b\w+\b", self.files[name]))
            found |= {self.shared_types[word] for word in words & set(self.shared_types)}
        return "\n".join(self.files[name] for name in sorted(found))


def swift_structs(text, protocol):
    """The bodies of structs that conform to Encodable or Decodable."""
    bodies = []
    for match in re.finditer(r"\bstruct\s+\w+\s*:([^{]*)\{", text):
        if not re.search(rf"\b(?:{protocol}|Codable)\b", match.group(1)):
            continue
        depth, end = 1, match.end()
        while depth and end < len(text):
            depth += {"{": 1, "}": -1}.get(text[end], 0)
            end += 1
        bodies.append(text[match.end():end])
    return "\n".join(bodies)


def swift_declares(field, bodies):
    """A property, also one of several on a line, or a case of a CodingKey enum."""
    if re.search(rf"\b(?:let|var)\s+(?:\w+,\s*)*{field}\b", bodies):
        return True
    keys = re.findall(r"\bCodingKey\s*\{\s*case ([\w, \n]+)", bodies)
    return any(field in re.findall(r"\w+", cases) for cases in keys)


def python_client():
    paths = ["Tests/Acceptance/protocol.py", "Tests/Acceptance/emulatte_acceptance.py",
             "Tests/Compatibility/run.py"]
    return "\n".join((ROOT / path).read_text(encoding="utf-8") for path in paths)


def python_sent(text):
    return set(re.findall(r'(?:\bcall|\brequest|send_json)\(\s*(?:sock\s*,\s*)?"([a-z0-9_.]+)"', text))
