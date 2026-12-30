"""Run with python3 -B Tests/Android/test_protocol_readme.py. No Android tools needed.

Checks that the guest README's protocol tables, examples and codes agree with
protocol.json. It reads names, not the prose around them.
"""

import json
import re
import unittest

import protocol_contract as pc


CONTRACT = pc.load()
OPERATIONS = CONTRACT["operations"]
README = (pc.GUEST / "README.md").read_text(encoding="utf-8")

# Field tables, as (operation, part of the contract) under a README heading.
FIELD_TABLES = {
    "App details": ("app.info", "reply"),
    "Image identity": ("image.info", "reply.image"),
    "Host state": ("host.state", "request"),
    "Accessibility": ("a11y.watch", "events.snapshot.nodes"),
}
# Streams whose events the README describes in sentences instead of a table.
PROSE_EVENTS = {"a11y.connect"}
# Lock table entries that are phrases rather than operation names.
LOCK_PHRASES = {"Mac folder access": "folder.attach",
                "content of notifications": "notifications.watch",
                "accessibility snapshots": "a11y.watch"}


def sections():
    """Heading to text, down to the next heading of any level."""
    parts = re.split(r"^#{2,4} (.+)\n", README, flags=re.M)
    return dict(zip(parts[1::2], parts[2::2]))


SECTIONS = sections()


def tables(text):
    """Each table as a list of rows, the first being the header."""
    for block in re.findall(r"(?:^\|.*\n)+", text, flags=re.M):
        rows = [[cell.strip() for cell in line.strip().strip("|").split("|")]
                for line in block.splitlines()]
        yield [rows[0], *rows[2:]]


def table(text, *header):
    found, = [t for t in tables(text) if t[0] == list(header)]
    return found[1:]


def code_spans(text):
    # A fenced block would otherwise pair its backticks with those of the prose.
    text = re.sub(r"^```.*?^```", "", text, flags=re.M | re.S)
    return re.findall(r"`([^`\n]+)`", text)


def mentioned(text):
    return {span for span in code_spans(text) if span in OPERATIONS}


def cell_fields(cell):
    """Field names in a table cell, with the braced names that follow one nested under it.

    "`apps` as `{package, label}`" gives {"apps": {"package", "label"}}.
    """
    fields = {}
    last = None
    for span in code_spans(cell):
        if span.startswith("{"):
            fields[last] = set(re.findall(r"\w+", span))
        elif re.fullmatch(r"[A-Za-z][A-Za-z0-9]*", span):
            fields[span] = set()
            last = span
    return fields


def contract_fields(shape):
    """The same form, from the contract. Only one level of nesting appears in a cell."""
    fields = {}
    for key, value in shape.items():
        value = value[0] if isinstance(value, list) else value
        fields[key.rstrip("?")] = pc.top(value) if isinstance(value, dict) else set()
    return fields


def without_values(cell):
    """Drops "for `setText`" and "of `low` or `high`", which name values and not fields."""
    return re.sub(r"\b(?:for|of) `\w+`(?: or `\w+`)*", "", cell)


def owned_tables(text, keep):
    """Each table with the last operation named above it that keep accepts."""
    for match in re.finditer(r"(?:^\|.*\n)+", text, flags=re.M):
        above = [span for span in code_spans(text[:match.start()])
                 if span in OPERATIONS and keep(OPERATIONS[span])]
        rows, = tables(match.group())
        yield rows, above[-1] if above else None


def words_after(cell, word):
    return set(cell_fields(cell[cell.index(word):])) if word in cell else set()


class OperationTableTests(unittest.TestCase):
    rows = {code_spans(row[0])[0]: row[1:] for row in table(
        SECTIONS["Protocol v1"], "`op`", "Request fields", "Success reply fields")}

    def test_window_operation_table(self):
        rows = table(SECTIONS["Window connections"], "Operation", "5702", "Mac call site")
        self.assertCountEqual([code_spans(row[0])[0] for row in rows], OPERATIONS.keys())
        window = CONTRACT["ports"]["5702"]
        for name, access, site in rows:
            op, = code_spans(name)
            self.assertEqual(access, "Leased" if op in window["operations"] else "No", op)
            self.assertTrue(site, op)

    def test_optional_virtual_windows(self):
        operations = CONTRACT["features"]["vdm"]["operations"]
        rows = {code_spans(row[0])[0]: row[1:] for row in table(
            SECTIONS["Virtual windows"], "`op`", "Request fields", "Success reply fields")}
        self.assertEqual(set(rows), set(operations))
        host = (pc.GUEST / "vdm/Host.md").read_text()
        for name, op in operations.items():
            self.assertEqual(cell_fields(rows[name][0]), contract_fields(op.get("request", {})))
            self.assertEqual(set(code_spans(rows[name][1])), set(op["events"]))
            for command in op["followups"]:
                self.assertIn(f"`{command}`", host)

    def test_same_operations(self):
        self.assertEqual(sorted(set(OPERATIONS) - set(self.rows)), [], "not in the README table")
        self.assertEqual(sorted(set(self.rows) - set(OPERATIONS)), [], "in the README table only")

    def test_request_fields(self):
        for name, op in OPERATIONS.items():
            with self.subTest(op=name):
                cell = without_values(self.rows[name][0])
                request = op.get("request", {})
                either = set(op.get("one_of", []))
                listed = cell_fields(cell)
                # A follow-up such as file.accept is named in the cell and is not a field.
                self.assertEqual(sorted(code for code in code_spans(cell) if "." in code),
                                 sorted(f for f in op.get("followups", {}) if "." in f))
                expected = contract_fields(request)
                self.assertEqual(set(listed), set(expected), cell)
                for field, nested in listed.items():
                    if nested:
                        self.assertEqual(nested, expected[field], cell)
                # "with `text` for `setText`" is a field that only some requests carry.
                self.assertEqual(words_after(cell, "optional") | words_after(cell, "with"),
                                 pc.optional(request) - either, cell)
                self.assertEqual(words_after(cell, "either"), either, cell)
                self.assertEqual("raw bytes" in cell, op.get("bytes", False), cell)
                self.assertEqual(cell.startswith("none"), not request, cell)

    def test_reply_fields(self):
        for name, op in OPERATIONS.items():
            with self.subTest(op=name):
                cell = self.rows[name][1]
                reply = op.get("reply", {})
                self.assertEqual("event stream" in cell, "events" in op, cell)
                self.assertEqual("reverse RPC" in cell, "guest_ops" in op, cell)
                if cell.startswith("see "):
                    # The fields are described below the table.
                    self.assertTrue(reply, cell)
                    continue
                if "events" in op or "guest_ops" in op:
                    continue
                expected = contract_fields(reply)
                listed = cell_fields(cell)
                self.assertEqual(set(listed), set(expected), cell)
                for field, nested in listed.items():
                    if nested:
                        self.assertEqual(nested, expected[field], cell)
                self.assertEqual(cell.startswith("none"), not reply, cell)


class SectionTests(unittest.TestCase):
    def test_every_operation_is_described(self):
        rest = "".join(text for heading, text in SECTIONS.items()
                       if heading not in ("Protocol v1", "Lock state"))
        described = mentioned(rest) | set(re.findall(r'"op":"([a-z0-9_.]+)"', rest))
        self.assertEqual(sorted(set(OPERATIONS) - described), [])

    def test_field_tables(self):
        for heading, (name, part) in FIELD_TABLES.items():
            with self.subTest(section=heading):
                shape = OPERATIONS[name]
                for key in part.split("."):
                    shape = pc.field(shape, key)
                    shape = shape[0] if isinstance(shape, list) else shape
                rows, = [t for t in tables(SECTIONS[heading]) if t[0][0] == "Field"]
                listed = {field for row in rows[1:] for field in code_spans(row[0])}
                self.assertEqual(listed, pc.top(shape))
                # The App details table writes nested fields as `{a, b}` in the value column.
                for row in rows[1:]:
                    braces = [span for span in code_spans(row[1]) if span.startswith("{")]
                    if braces:
                        nested, = contract_fields({"f": pc.field(shape, code_spans(row[0])[0])}
                                                  ).values()
                        # Custom actions share a list with names, so the contract says "any".
                        if nested:
                            self.assertEqual(set(re.findall(r"\w+", braces[0])), nested, row[0])

    def test_event_tables(self):
        described = set()
        for heading, text in SECTIONS.items():
            for rows, name in owned_tables(text, lambda op: "events" in op):
                if rows[0] != ["`event`", "Other fields"]:
                    continue
                described.add(name)
                events = OPERATIONS[name]["events"]
                listed = {code_spans(event)[0]: cell for event, cell in rows[1:]}
                self.assertEqual(set(listed), set(events), heading)
                for event, cell in listed.items():
                    with self.subTest(op=name, event=event):
                        expected = pc.top(events[event])
                        # "The full `displays` array" and "`id`, `package`" both work.
                        self.assertEqual(set(cell_fields(without_values(cell))), expected, cell)
        streams = {n for n, op in OPERATIONS.items() if "events" in op}
        self.assertEqual(described, streams - PROSE_EVENTS)
        for name in PROSE_EVENTS:
            # The paragraph that opens with the name. The section has other streams too.
            prose = "".join(re.findall(rf"^\*\*`{re.escape(name)}`\*\*.*$", README, flags=re.M))
            self.assertLessEqual(set(OPERATIONS[name]["events"]), set(code_spans(prose)), name)

    def test_code_tables_in_sections(self):
        for heading, text in SECTIONS.items():
            if heading == "Errors and logs":
                continue
            for rows, name in owned_tables(text, lambda op: True):
                if rows[0] == ["`code`", "Meaning"]:
                    with self.subTest(op=name):
                        listed = {code_spans(row[0])[0] for row in rows[1:]}
                        self.assertEqual(listed, set(OPERATIONS[name].get("codes", [])))

    def test_guest_operation_table(self):
        rows = table(SECTIONS["Mac folder"], "Guest `op`", "Request fields", "Mac success reply")
        guest_ops = OPERATIONS["folder.attach"]["guest_ops"]
        listed = {code_spans(row[0])[0]: row[1:] for row in rows}
        self.assertEqual(set(listed), set(guest_ops))
        for name, (request, reply) in listed.items():
            with self.subTest(guest_op=name):
                op = guest_ops[name]
                # `r`, `rw` and the rest are values of mode, not fields.
                request_names = set(cell_fields(re.sub(r" of `.*", "", request)))
                self.assertEqual(request_names, pc.top(op["request"]), request)
                self.assertEqual(set(cell_fields(reply.replace("done: true", "done"))),
                                 pc.top(op.get("reply", {})), reply)
                self.assertEqual("raw bytes" in request, op.get("bytes", False))
                self.assertEqual("raw bytes" in reply, op.get("reply_bytes", False))

    def test_mac_operation_tables(self):
        """Operations the Mac sends on an open stream. Every one of them carries seq."""
        for heading, text in SECTIONS.items():
            for rows in tables(text):
                if rows[0] != ["`op`", "Other fields", "Effect"]:
                    continue
                streams = [name for name in mentioned(text) if "followups" in OPERATIONS[name]]
                self.assertEqual(len(streams), 1, f"{heading} names {streams}")
                name, = streams
                followups = OPERATIONS[name]["followups"]
                listed = {code_spans(row[0])[0]: row[1] for row in rows[1:]}
                self.assertEqual(set(listed), set(followups), heading)
                for followup, cell in listed.items():
                    with self.subTest(op=name, followup=followup):
                        request = followups[followup]["request"]
                        # `[start, end]` and the like describe a value.
                        fields = set(cell_fields(re.sub(r"`\[[^`]*`", "", cell)))
                        self.assertEqual(fields, pc.top(request) - {"seq"}, cell)
                        self.assertEqual(words_after(re.sub(r"`\[[^`]*`", "", cell), "optional"),
                                         pc.optional(request), cell)

    def test_request_examples(self):
        requests = dict(OPERATIONS)
        for op in OPERATIONS.values():
            requests.update(op.get("followups", {}))
        types = {str: "string", bool: "boolean", int: "integer", float: "number",
                 list: list, dict: dict}
        for example in self.examples(README):
            if "op" not in example:
                continue
            with self.subTest(example=example):
                self.assertIn(example["op"], requests)
                shape = requests[example["op"]].get("request", {})
                sent = set(example) - set(CONTRACT["envelope"]["request"])
                self.assertLessEqual(sent, pc.top(shape))
                self.assertLessEqual(pc.top(shape) - pc.optional(shape), sent)
                for field in sent:
                    kind = pc.field(shape, field)
                    given = types[type(example[field])]
                    if isinstance(kind, str):
                        # JSON writes a whole number where any number is allowed.
                        self.assertIn(given, (kind, "integer" if kind == "number" else kind), field)
                    else:
                        self.assertEqual(given, type(kind), field)

    def test_reply_examples(self):
        for heading, text in SECTIONS.items():
            for example in self.examples(text):
                if "ok" not in example:
                    continue
                fields = set(example) - set(CONTRACT["envelope"]["reply"])
                known = set()
                for name in mentioned(text):
                    known |= pc.top(OPERATIONS[name].get("reply", {}))
                with self.subTest(section=heading, example=example):
                    self.assertLessEqual(fields, known)

    def examples(self, text):
        """Every one line v1 frame in a code block or code span. `...` stands for a number."""
        for found in re.findall(r'\{"v":1.*?\}(?=`|$)', text, flags=re.M):
            yield json.loads(found.replace(":...", ":0"))

    def test_codes_in_sections(self):
        for heading, text in SECTIONS.items():
            allowed = {code for name in mentioned(text)
                       for op in (OPERATIONS[name], *OPERATIONS[name].get("guest_ops", {}).values())
                       for code in op.get("codes", [])}
            for code in re.findall(r'"code":"(\w+)"|`code` `(\w+)`', text):
                code = "".join(code)
                with self.subTest(section=heading, code=code):
                    self.assertIn(code, allowed)

    def test_code_table(self):
        listed = {code_spans(row[0])[0]
                  for row in table(SECTIONS["Errors and logs"], "`code`", "Meaning")}
        mac_codes = {code for op in OPERATIONS.values()
                     for reply in op.get("guest_ops", {}).values() for code in reply.get("codes", [])}
        expected = pc.codes(CONTRACT) | mac_codes
        self.assertEqual(sorted(listed - expected), [], "no operation returns these")
        self.assertEqual(sorted(expected - listed), [], "not in the README table")

    def test_lock_table(self):
        rows = table(SECTIONS["Lock state"], "Requirement", "Operations")
        any_time, unlocked = [mentioned(row[1]) | {op for phrase, op in LOCK_PHRASES.items()
                                                   if phrase in row[1]} for row in rows]
        by_lock = {lock: {n for n, op in OPERATIONS.items() if op["lock"] == lock}
                   for lock in pc.LOCKS}
        # A "content" operation may also be listed as connecting at any time.
        self.assertEqual(sorted(any_time - by_lock["content"]), sorted(by_lock["any"]))
        self.assertEqual(sorted(unlocked),
                         sorted(by_lock["unlocked"] | by_lock["content"]))


if __name__ == "__main__":
    unittest.main()
