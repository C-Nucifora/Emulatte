"""Run with python3 -B Tests/Android/test_protocol_contract.py. No Android tools needed.

Checks protocol.json against its schema, the guest service, the Mac client and
the Python test client. These are source scans. See the guest README for what
they can and cannot prove.
"""

import re
import sys
import unittest

import protocol_contract as pc


CONTRACT = pc.load()
OPERATIONS = CONTRACT["operations"]
LINKS = CONTRACT["features"]["links"]["operations"]
VDM = CONTRACT["features"]["vdm"]["operations"]

# Operations that the acceptance fixtures answer and the guest service does not.
FIXTURE_OPERATIONS = {"status", "test.lock"}


class SchemaTests(unittest.TestCase):
    def shape(self, value, where):
        if isinstance(value, str):
            self.assertIn(value, pc.SCALARS, where)
        elif isinstance(value, list):
            self.assertEqual(len(value), 1, where)
            self.shape(value[0], where + "[]")
        else:
            self.object(value, where)

    def object(self, value, where):
        self.assertIsInstance(value, dict, where)
        self.assertEqual(len(value), len(pc.top(value)), where + " repeats a field")
        for key, shape in value.items():
            self.assertRegex(key, r"^[A-Za-z][A-Za-z0-9]*\??$", where)
            self.shape(shape, f"{where}.{key}")

    def strings(self, value, where):
        self.assertIsInstance(value, list, where)
        self.assertTrue(value and all(isinstance(item, str) and item for item in value), where)
        self.assertEqual(len(value), len(set(value)), where)

    def message(self, value, where, extra=()):
        """The keys shared by an operation, a follow-up and a guest request."""
        self.assertLessEqual(set(value), {"request", "reply", "bytes", "reply_bytes", *extra}, where)
        for key in ("request", "reply"):
            if key in value:
                self.object(value[key], f"{where}.{key}")
        for key in ("bytes", "reply_bytes"):
            if key in value:
                self.assertIs(value[key], True, f"{where}.{key} is true or left out")

    def test_top_level(self):
        self.assertEqual(set(CONTRACT), {"version", "envelope", "unknown_operation",
                                        "operations", "features", "ports"})
        self.assertEqual(set(CONTRACT["features"]), {"vdm", "links"})
        self.assertFalse(set(VDM) & set(OPERATIONS))
        self.assertEqual(CONTRACT["version"], 1)
        self.assertEqual(set(CONTRACT["envelope"]), {"request", "reply"})
        for key, value in CONTRACT["envelope"].items():
            self.object(value, "envelope." + key)

    def test_notification_actions_use_the_watch_id(self):
        events = OPERATIONS["notifications.watch"]["events"]
        self.assertEqual(events["posted"], {key: "string" for key in
                                            ("id", "package", "label", "title", "text")})
        self.assertEqual(events["removed"], {"id": "string"})
        self.assertEqual(events["disconnected"], {"code?": "string"})
        self.assertEqual(OPERATIONS["notifications.watch"]["codes"], ["revoked"])
        for action in ("open", "dismiss"):
            op = OPERATIONS["notifications." + action]
            fields = {"id": "string"}
            if action == "open":
                fields.update(OPERATIONS["launch"]["request"])
            self.assertEqual(op["request"], fields)
            self.assertFalse(op.get("reply"))
            self.assertEqual(op["lock"], "unlocked")
            self.assertEqual(set(op["codes"]), {"locked", "stale", "refused"})

    def test_accessibility_status_reports_the_android_switch(self):
        status = OPERATIONS["a11y.status"]
        self.assertEqual(status["reply"], {"instance": "string", "revision": "string",
                                          "revoked": "boolean", "enabled?": "boolean"})
        self.assertEqual(status["codes"], ["unavailable"])

    def test_accessibility_truncation_is_optional_on_each_node(self):
        snapshot = OPERATIONS["a11y.watch"]["events"]["snapshot"]
        self.assertEqual(snapshot["truncated"], "boolean")
        self.assertEqual(snapshot["nodes"][0]["truncated?"], "boolean")

    def test_accessibility_landmarks_are_optional_on_each_node(self):
        node, = OPERATIONS["a11y.watch"]["events"]["snapshot"]["nodes"]
        self.assertEqual(node["heading?"], "boolean")
        self.assertEqual(node["paneTitle?"], "string")
        self.assertEqual(node["containerTitle?"], "string")

    def test_accessibility_node_details_are_optional(self):
        watch = OPERATIONS["a11y.watch"]
        node, = watch["events"]["snapshot"]["nodes"]
        self.assertEqual(node["error?"], "string")
        self.assertEqual(node["roleDescription?"], "string")
        self.assertEqual(node["labeledBy?"], "integer")
        self.assertEqual(node["links?"], [{"start": "integer", "end": "integer", "action": "integer"}])
        self.assertEqual(set(watch["node_rules"]), {"links", "labeledBy", "header", "previousField"})
        self.assertIn("UTF-16", watch["node_rules"]["links"])
        self.assertIn("same window", watch["node_rules"]["labeledBy"])

    def test_typing_hint_belongs_only_to_the_new_node(self):
        watch = OPERATIONS["a11y.watch"]
        snapshot = watch["events"]["snapshot"]
        node, = snapshot["nodes"]
        self.assertEqual(node["previousField?"], "integer")
        self.assertNotIn("previousField?", snapshot)
        self.assertNotIn("previousField?", OPERATIONS["a11y.action"]["request"])
        self.assertIn("same watch", watch["node_rules"]["previousField"])

    def test_only_replacement_steps_can_report_an_unavailable_swap(self):
        commands = OPERATIONS["folder.attach"]["guest_ops"]
        refusals = {name for name, op in commands.items() if "swapUnavailable" in op.get("codes", [])}
        self.assertEqual(refusals, {"truncate", "sync", "close"})

    def test_import_accepts_an_optional_modification_time(self):
        self.assertEqual(OPERATIONS["file.import"]["request"],
                         {"name": "string", "size": "integer", "modified?": "integer"})
        self.assertIn("var modified: Int64?", pc.Swift().files["GuestFiles"])

    def test_import_sets_the_file_time_after_writing_before_publication(self):
        source = pc.Java().files["DownloadImport"]
        write = source.index("write(context, pending, in, size, volume);")
        publish = source.index("resolver.applyBatch(")
        self.assertLess(source.index('DownloadTime.parse(request.opt("modified")'), write)
        self.assertRegex(source[write:publish],
                         r"if \(modified != null\) \{\s*requireUnlocked\(context\);\s*"
                         r"volume\.requirePrimary\(Environment\.getExternalStorageDirectory\(\)\);\s*"
                         r"setModified\(resolver, pending, stagingName, modified\);")

    def test_table_headers_are_optional_references(self):
        watch = OPERATIONS["a11y.watch"]
        node, = watch["events"]["snapshot"]["nodes"]
        self.assertEqual(node["header?"], "string")
        self.assertEqual(node["rowHeader?"], "integer")
        self.assertEqual(node["columnHeader?"], "integer")
        self.assertIn("same collection", watch["node_rules"]["header"])

    def test_import_reserves_android_storage(self):
        self.assertEqual(OPERATIONS["file.import"]["size_rule"],
                         "usable_minus_storage_low_bytes_and_pending_imports")
        source = pc.Java().files["DownloadImport"]
        self.assertIn("getStorageLowBytes(root)", source)
        self.assertLess(source.index("DownloadSpace.claim("), source.index("Wire.copyExactly("))
        self.assertIn("space::written", source)

    def test_log_is_an_unlocked_download_without_arguments(self):
        self.assertEqual(OPERATIONS["diagnostics.log"],
                         {"reply_bytes": True, "codes": ["locked", "log_cooldown"], "lock": "unlocked"})

    def test_every_lock_refusal_has_a_code(self):
        self.assertEqual([name for name, op in (OPERATIONS | VDM | LINKS).items() if op["lock"] == "unlocked"
                          and "locked" not in op.get("codes", [])], [])

    def test_operations(self):
        extra = ("lock", "codes", "events", "one_of", "followups", "guest_ops", "matched_text")
        for name, op in (OPERATIONS | VDM | LINKS).items():
            with self.subTest(op=name):
                self.assertRegex(name, r"^[a-z0-9]+(\.[a-z]+)*$")
                rules = {"a11y.watch": ("node_rules",), "file.import": ("size_rule",)}
                self.message(op, name, extra + rules.get(name, ()))
                self.assertIn(op.get("lock"), pc.LOCKS)
                for key in ("codes", "matched_text", "one_of"):
                    if key in op:
                        self.strings(op[key], f"{name}.{key}")
                for field in op.get("one_of", []):
                    self.assertIn(field + "?", op["request"])
                for event, shape in op.get("events", {}).items():
                    self.object(shape, f"{name}.{event}")
                for followup, message in op.get("followups", {}).items():
                    self.message(message, followup)
                for guest_op, message in op.get("guest_ops", {}).items():
                    self.message(message, f"{name}.{guest_op}", ("codes", "confirmation"))
                    if "confirmation" in message:
                        self.object(message["confirmation"], f"{name}.{guest_op}.confirmation")
                        self.assertEqual(message["request"]["confirm?"], "boolean")
                        self.assertEqual(message["reply"]["receipt?"], "string")
                        self.assertEqual(message["confirmation"], {"v": "integer", "receipt": "string"})
                    if "codes" in message:
                        self.strings(message["codes"], f"{name}.{guest_op}.codes")


class VirtualWindowTests(unittest.TestCase):
    def test_optional_dispatch_and_streams(self):
        folder = pc.GUEST / "vdm"
        dispatch = (folder / "dispatch.sed").read_text()
        self.assertEqual(set(VDM), set(re.findall(r'"(vdm[.]\w+)"', dispatch)))
        sources = "\n".join(p.read_text() for p in (folder / "src").rglob("*.java"))
        names = set(re.findall(r'"(vdm[.]\w+)"', sources))
        self.assertEqual(names | set(VDM),
                         set(VDM) | {name for op in VDM.values() for name in op["followups"]})
        for op in VDM.values():
            self.assertEqual(op["lock"], "unlocked")
            self.assertEqual(op["codes"], ["locked"])
        self.assertTrue(VDM["vdm.frames"]["reply_bytes"])
        self.assertEqual(set(CONTRACT["features"]["vdm"]["frame_errors"]), {"-2", "-3", "-4", "-5"})
        read = set(re.findall(r'(?:string|integer|number)\(\w+, "([a-zA-Z]+)"', sources))
        written = set(re.findall(r'\.put\("([a-zA-Z]+)"', sources))
        for op in VDM.values():
            self.assertLessEqual(pc.top(op.get("request", {})), read)
            for message in op["followups"].values():
                self.assertLessEqual(pc.top(message["request"]), read)
                self.assertLessEqual(pc.top(message.get("reply", {})), written)
            for event, fields in op["events"].items():
                self.assertIn(f'"{event}"', sources)
                self.assertLessEqual(pc.top(fields), written)


class GuestServiceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.java = pc.Java()

    def assertFound(self, pattern, name, text, where):
        self.assertTrue(re.search(pattern.format(re.escape(name)), text),
                        f'{where}: the guest service has no "{name}"')

    def test_dispatch_cases_match_the_contract(self):
        cases = self.java.case_names
        self.assertEqual(len(cases), len(set(cases)), "repeated dispatch case")
        self.assertEqual(sorted(set(OPERATIONS) - set(cases)), [], "in protocol.json only")
        self.assertEqual(sorted(set(cases) - set(OPERATIONS)), [], "in RequestHandler.java only")

    def test_listener_roles_and_window_prefix(self):
        ports = CONTRACT["ports"]
        self.assertEqual(set(ports), {"5701", "5702"})
        self.assertEqual(ports["5701"], {"role": "manager", "operations": "all"})
        window = ports["5702"]
        self.assertEqual(window["role"], "window")
        self.assertEqual(window["feature"], "window-port")
        self.assertEqual(window["prefix"], {"type": "uint8", "min": 1, "max": 15})
        self.assertNotIn("before_lease", window)
        self.assertEqual(window["first_request_ms"], 5000)
        self.assertIn("TIMEOUT_MS = 5_000;", self.java.files["WindowRequest"])
        allowed = set(window["operations"])
        self.assertEqual(len(allowed), len(window["operations"]))
        self.assertLessEqual(allowed, set(OPERATIONS))
        self.assertFalse(allowed & set(VDM))
        access = self.java.files["GuestAccess"]
        for port, role in ports.items():
            name = role["role"].upper() + "_PORT"
            self.assertIn(f"{name} = {port};", access)
            self.assertIn(f"new VsockServer(handler, GuestAccess.{name})",
                          (pc.GUEST / "src/org/local/emulatte/guest/GuestApplication.java").read_text())
        self.assertIn('FEATURE = "window-port";', access)
        self.assertIn("GuestAccess.FEATURE", self.java.files["Wire"])
        self.assertNotIn("BEFORE_LEASE", access)
        self.assertIn("PORTS = 16;", self.java.files["TextInputRules"])
        def group(name):
            body = re.search(rf"{name} = Set[.]of[(](.*?)[)];", access, re.S)[1]
            return set(re.findall(r'"([^"]+)"', body))
        self.assertEqual(group("LEASED"), allowed)
        server = self.java.files["VsockServer"]
        self.assertIn("VMADDR_CID_HOST", server)
        self.assertIn("GuestAccess.read(mPort, first == null ? in : first)", server)
        self.assertLess(server.index("mHandler.displays(access)"), server.index("Wire.readRequest("))
        self.assertIn("mHandler.monitor(displays,", server)
        self.assertIn("mHandler.handle(access, displays, frame, in, out, reply, order)", server)
        handler = self.java.files["RequestHandler"]
        self.assertLess(handler.index("access.authorize(op,"), handler.index("switch (op)"))
        self.assertIn("DisplayWatch.stream(mContext, displays,", handler)
        self.assertIn("mDisplays.forAccess(access)", handler)
        self.assertIn("TextInputSession.attach(mContext, displays,", handler)

    def test_window_lease_checked_before_clipboard_dispatch(self):
        handler = self.java.files["RequestHandler"].split("boolean handle(", 1)[1]
        guard = handler.index("if (!displays.active())")
        self.assertLess(guard, handler.index("access.authorize(op,"))
        self.assertIn("throw GuestAccess.denied();", handler[guard:handler.index("switch (op)")])
        self.assertLess(handler.index("switch (op)"), handler.index("mClipboard.read()"))

    def test_window_lease_checked_before_queueing_input_and_caret_events(self):
        service = self.java.files["TextInputService"]
        submit = service.split("static void submit(", 1)[1].split("static void reportBusy(", 1)[0]
        self.assertLess(submit.index("!session.active()"), submit.index("sPending.addLast("))
        self.assertIn("send(mPort, caret);", service)
        self.assertIn("session.port() == mPort && session.accepts(mEditorDisplay)", service.split("void moved(", 1)[1])
        send = service.split("static void send(int port,", 1)[1]
        self.assertLess(send.index("session.accepts(service.mEditorDisplay)"),
                        send.index("session.send(frame)"))

    def test_only_a_current_closed_connection_ends_typing_continuity(self):
        service = self.java.files["TextInputService"]
        confirmed = service.split("void confirmed(", 1)[1].split("void flush(", 1)[0]
        self.assertRegex(confirmed, r"if \(round != sRound\) \{\s*return;")
        self.assertIn("boolean current = (service == null ? null : service.mLink) == link;", confirmed)
        self.assertRegex(confirmed, r"if \(current && !open && link != null"
                         r" && service.mAccessibilityEditor != null\) \{\s*"
                         r"service.mAccessibilityEditor.disconnected\(\);")

    def test_recheck_display_after_lookup_and_before_typing(self):
        launch = self.java.files["Apps"].split("void launch(", 1)[1].split("void icon(", 1)[0]
        check = launch.index("if (!displays.stillAllowed(displayId))")
        self.assertLess(launch.index("launcherActivities(packageName)"), check)
        self.assertLess(check, launch.index("mContext.startActivity("))
        text = self.java.files["TextInputService"]
        editing = text.split("boolean stillEditing(EditorLink link)", 1)[1].split("}", 1)[0]
        self.assertIn("editorConnection() == link.connection", editing)
        apply = text.split(" apply(Pending next)", 1)[1].split("void onCreate(", 1)[0]
        lookup = apply.index("service.stillEditing(link)")
        recheck = apply.index("session.accepts(service.getDisplayId())")
        self.assertLess(apply.index("!session.accepts(service.mEditorDisplay)"), lookup)
        self.assertLess(lookup, recheck)
        target = apply.index("!next.target().matches(sFocus)")
        self.assertLess(recheck, target)
        self.assertLess(target, apply.index("service.perform("))
        writer = self.java.files["TextInputSession"].split("private void write()", 1)[1]
        self.assertLess(writer.index("mEvents.take()"), writer.index("if (!active())"))
        self.assertLess(writer.index("if (!active())"), writer.index("Wire.writeReply("))

    def test_version_and_unknown_operation(self):
        handler = self.java.files["RequestHandler"]
        self.assertIn(f"VERSION = {CONTRACT['version']};", handler)
        self.assertIn(f'"{CONTRACT["unknown_operation"]}"', handler)

    def test_reads_request_fields(self):
        for name, op in OPERATIONS.items():
            if name not in self.java.cases:
                continue  # The dispatch test reports it.
            scope = self.java.scope(name)
            wanted = pc.names(op.get("request", {}))
            for followup, message in op.get("followups", {}).items():
                self.assertIn(f'"{followup}"', scope, name)
                wanted |= pc.names(message.get("request", {}))
            # The guest reads the Mac's answers to its own requests too.
            for message in op.get("guest_ops", {}).values():
                wanted |= pc.names(message.get("reply", {}))
            for field in sorted(wanted):
                with self.subTest(op=name, field=field):
                    self.assertFound(pc.JAVA_READ, field, scope, name)

    def test_writes_reply_fields_and_events(self):
        for name, op in OPERATIONS.items():
            if name not in self.java.cases:
                continue
            scope = self.java.scope(name)
            wanted = pc.names(op.get("reply", {}))
            for event, shape in op.get("events", {}).items():
                with self.subTest(op=name, event=event):
                    self.assertFound(pc.JAVA_EVENT, event, scope, name)
                wanted |= pc.names(shape)
            for guest_op, message in op.get("guest_ops", {}).items():
                with self.subTest(op=name, guest_op=guest_op):
                    self.assertFound(r'(?:call\(|save\(|\?)\s*(?:"\w+"\s*:\s*)?"{}"', guest_op, scope, name)
                wanted |= pc.names(message.get("request", {}))
                wanted |= pc.names(message.get("confirmation", {}))
            for field in sorted(wanted):
                with self.subTest(op=name, field=field):
                    self.assertFound(pc.JAVA_WRITE, field, scope, name)

    def test_error_codes_and_matched_text(self):
        for name, op in OPERATIONS.items():
            if name not in self.java.cases:
                continue
            scope = self.java.scope(name)
            found = pc.java_codes(scope)
            for code in op.get("codes", []):
                with self.subTest(op=name, code=code):
                    self.assertIn(code, found)
            for text in op.get("matched_text", []):
                with self.subTest(op=name, text=text):
                    self.assertTrue(re.search(rf'"[^"\n]*{re.escape(text)}', scope), text)

    def test_the_guest_knows_the_codes_that_the_mac_answers_with(self):
        for name, op in OPERATIONS.items():
            answers = {code for message in op.get("guest_ops", {}).values()
                       for code in message.get("codes", [])}
            for code in answers:
                with self.subTest(op=name, code=code):
                    self.assertIn(f'"{code}".equals(', self.java.scope(name))
                    self.assertIn(f'"{code}"', pc.Swift().files["GuestFolder"])

    def test_lock_queries_go_to_the_system_services(self):
        """KeyguardManager reports an unlocked device when its query fails."""
        users = [name for name, text in self.java.files.items() if "KeyguardManager" in text]
        self.assertEqual(users, [])

    def test_reserved_link_messages(self):
        self.assertEqual(CONTRACT["features"]["links"]["status"], "reserved")
        self.assertFalse(set(LINKS) & (set(OPERATIONS) | set(VDM)))
        source = self.java.files["LinkWire"]
        for text in (source, pc.Swift().files["LinkWire"]):
            self.assertEqual(set(re.findall(r'"(links[.]\w+)"', text)), set(LINKS))
        target, = LINKS["links.resolve"]["reply"]["targets"]
        self.assertEqual(LINKS["links.open"]["request"]["target"], target)
        # These types have no dispatch case. Check their fields separately so
        # reserved names cannot silently become valid in the live protocol.
        contract = {**CONTRACT, "operations": LINKS}
        self.assert_guest_names(source, contract)
        reads = pc.java_names(r'(?:\btext|\bnumber)\(\w+,\s*"{}"', source)
        reads |= pc.java_names(pc.JAVA_READ, source)
        expected = set(CONTRACT["envelope"]["request"])
        for op in LINKS.values():
            expected |= pc.names(op.get("request", {}))
        self.assertEqual(reads, expected)

    def test_contract_lists_everything_the_guest_names(self):
        source = "\n".join(text for name, text in self.java.files.items() if name != "LinkWire")
        self.assert_guest_names(source, CONTRACT)

    def assert_guest_names(self, source, contract):
        read = pc.java_names(pc.JAVA_READ, source)
        self.assertEqual(sorted(read - pc.java_reads(contract)), [], "fields read")
        # A put call, a JsonWriter name, or a key in JSON text written by hand.
        written = pc.java_names(r'(?:\.put\(\s*"{0}"\s*,|\.name\(\s*"{0}"\s*\)|\\"{0}\\":)',
                                source)
        self.assertEqual(sorted(written - pc.java_writes(contract)), [], "fields written")
        self.assertEqual(sorted(pc.java_codes(source) - pc.codes(contract)), [], "error codes")
        events = pc.java_names(pc.JAVA_EVENT, source)
        listed = {event for op in contract["operations"].values() for event in op.get("events", {})}
        self.assertEqual(sorted(events - listed), [], "events")


class MacClientTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.swift = pc.Swift()
        cls.unsent = sorted(name for name in OPERATIONS if not cls.swift.senders(name))
        print(f"\nOperations with no Swift sender: {cls.unsent or 'none'}", file=sys.stderr)

    def assertDeclared(self, fields, bodies, where):
        for field in sorted(fields):
            with self.subTest(where=where, field=field):
                self.assertTrue(pc.swift_declares(field, bodies),
                                f'{where}: no Swift property "{field}"')

    def test_sends_only_known_operations(self):
        operations = OPERATIONS | VDM
        known = set(operations) | {followup for op in operations.values()
                                    for followup in op.get("followups", {})}
        self.assertEqual(sorted(self.swift.sent() - known), [])

    def test_virtual_window_commands_match_the_optional_protocol(self):
        expected = set(VDM) | {name for op in VDM.values() for name in op["followups"]}
        # The lab client dismisses blocked launches and never replays a ticket.
        sent = {name for name in self.swift.sent() if name.startswith("vdm.")}
        self.assertEqual(sent, expected - {"vdm.replay"})

    def test_fields_and_events(self):
        for name, op in OPERATIONS.items():
            if name in self.unsent:
                continue
            scope = self.swift.scope(name)
            sent = pc.swift_structs(scope, "Encodable")
            decoded = pc.swift_structs(scope, "Decodable")
            encodes = pc.names(op.get("request", {}))
            decodes = pc.names(op.get("reply", {}))
            for followup, message in op.get("followups", {}).items():
                with self.subTest(op=name, followup=followup):
                    self.assertIn(f'"{followup}"', scope)
                encodes |= pc.names(message.get("request", {}))
            for event, shape in op.get("events", {}).items():
                with self.subTest(op=name, event=event):
                    self.assertIn(f'"{event}"', scope)
                decodes |= pc.names(shape) | {"event"}
            guest_ops = op.get("guest_ops", {})
            if guest_ops:
                cases = re.search(r"\benum Op\b[^{]*\{\s*case ([\w, \n]+)", scope)
                self.assertEqual(set(re.findall(r"\w+", cases.group(1) if cases else "")),
                                 set(guest_ops), name)
            for message in guest_ops.values():
                # Here the guest asks and the Mac answers.
                decodes |= pc.names(message.get("request", {}))
                decodes |= pc.names(message.get("confirmation", {}))
                encodes |= pc.names(message.get("reply", {}))
            self.assertDeclared(encodes, sent, name + " sends")
            self.assertDeclared(decodes, decoded, name + " decodes")

    def test_matched_text(self):
        clients = "\n".join(self.swift.files.values()) + pc.python_client()
        for name, op in OPERATIONS.items():
            for text in op.get("matched_text", []):
                with self.subTest(op=name, text=text):
                    self.assertIn(f'"{text}', clients, "no client matches this any more")


class PythonClientTests(unittest.TestCase):
    """A report. The test client covers only what the runners need."""

    def test_report(self):
        source = pc.python_client()
        sent = pc.python_sent(source)
        followups = {name for op in OPERATIONS.values() for name in op.get("followups", {})}
        unnamed = {}
        for name, op in OPERATIONS.items():
            if name not in sent:
                continue
            missing = [field for field in sorted(pc.names(op.get("request", {}))
                                                 | pc.names(op.get("reply", {})))
                       if not re.search(rf'"{field}"|\b{field}=', source)]
            if missing:
                unnamed[name] = missing
        print(f"\nOperations the Python client never sends: {sorted(set(OPERATIONS) - sent)}"
              f"\nFields it never names, for operations it sends: {unnamed or 'none'}",
              file=sys.stderr)
        self.assertEqual(sorted(sent - set(OPERATIONS) - followups - FIXTURE_OPERATIONS), [],
                         "the Python client sends an unknown operation")


if __name__ == "__main__":
    unittest.main()
