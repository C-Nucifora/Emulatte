"""Check which services leave a release and that nothing else in their scripts changes."""

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Android/Image/release"), str(ROOT / "Android/Image/remix")]
import release
import services
import source_target

VENDOR = """on boot
    mkdir /data/vendor/wifi 0770 wifi wifi
    start socket_vsock_proxy
    start nfc_hal_service

service socket_vsock_proxy /vendor/bin/socket_vsock_proxy -server_vsock_port=6520
    user root

service bugreport /system/bin/dumpstate
    disabled
"""

SERIAL = "VENDOR/etc/init/seriallogging.rc"
PROXY = "VENDOR/etc/init/init.cutf_cvm.rc"
CRASH = "PRODUCT/etc/init/init.rc"
OTHER = "VENDOR_BOOT/RAMDISK/init.other.rc"
SOCKET_PROGRAM = "VENDOR/bin/socket_vsock_proxy"
CRASH_PROGRAM = "PRODUCT/bin/tombstone_transmit"


class SourceServices(unittest.TestCase):
    def setUp(self):
        self.entries = {
            SERIAL: "service seriallogging /system/bin/logcat -b all -f /dev/hvc2\n    class main\n",
            PROXY: VENDOR,
            CRASH: "service tombstone_transmit /product/bin/tombstone_transmit\n    class late_start\n",
            SOCKET_PROGRAM: b"proxy",
            CRASH_PROGRAM: b"transmit",
            "SYSTEM/bin/logcat": b"logcat",
            OTHER: "# service seriallogging /not/a/program\non boot\n    start seriallogging2\n",
        }

    def inspect(self, omit=()):
        data = io.BytesIO()
        with ZipFile(data, "w") as archive:
            for path, content in self.entries.items():
                archive.writestr(path, content)
        before = data.getvalue()
        blockers = []
        with ZipFile(data) as archive:
            files = source_target.members(archive, blockers) - set(omit)
            plan = services.inspect_source(archive, files, blockers)
        self.assertEqual(data.getvalue(), before)
        self.assertEqual(json.loads(json.dumps(plan)), plan)
        return plan, "\n".join(blockers)

    def test_preview_keeps_logcat_and_only_edits_the_shared_script(self):
        plan, errors = self.inspect()
        self.assertEqual(errors, "")
        self.assertEqual(set(plan), set(services.REMOVED))
        for name, path, script_action, program, program_action in (
            ("seriallogging", SERIAL, "delete", "SYSTEM/bin/logcat", "keep"),
            ("socket_vsock_proxy", PROXY, "edit", SOCKET_PROGRAM, "delete"),
            ("tombstone_transmit", CRASH, "delete", CRASH_PROGRAM, "delete"),
        ):
            self.assertEqual(plan[name], dict(script=path, declarations=[path], scriptAction=script_action,
                                             program=program, programAction=program_action))

    def test_keep_comments_imports_and_other_sections_verbatim(self):
        prefix = ("# service seriallogging /ignored\r\n  on boot && property:test=\\\r\n    ready\r\n"
                  "    start seriallogging2  # start seriallogging\r\n")
        suffix = ("  # Leave this import in place.\r\n  import /vendor/etc/other.rc\r\n"
                  "\tservice other /system/bin/logcat\r\n    user logd\r\n"
                  "  on property:test=1\r\n    write /dev/kmsg \"start seriallogging\"")
        self.entries[SERIAL] = (prefix + "    start seriallogging # comment\r\n"
                                "  service\tseriallogging /system/bin/logcat -b all\r\n    class main\r\n" + suffix)
        self.assertEqual(services.strip(self.entries[SERIAL], "seriallogging"), prefix + suffix)
        plan, errors = self.inspect()
        self.assertEqual(errors, "")
        self.assertEqual(plan["seriallogging"]["scriptAction"], "edit")

    def test_only_an_import_still_needs_the_script(self):
        self.entries[CRASH] += "\timport /product/etc/other.rc\n"
        plan, errors = self.inspect()
        self.assertEqual(errors, "")
        self.assertEqual(plan["tombstone_transmit"]["scriptAction"], "edit")

    def test_each_declaration_must_be_unique_and_at_its_pinned_path(self):
        declaration = self.entries.pop(SERIAL)
        self.assertIn(SERIAL, self.inspect()[1])
        self.entries[OTHER] += declaration
        plan, errors = self.inspect()
        self.assertIn(SERIAL, errors)
        self.assertIn(OTHER, errors)
        self.assertEqual(plan["seriallogging"]["declarations"], [OTHER])
        self.entries[SERIAL] = declaration
        self.assertIn(OTHER, self.inspect()[1])
        self.entries[SERIAL] += "  " + declaration
        del self.entries[OTHER]
        plan, errors = self.inspect()
        self.assertIn("seriallogging", errors)
        self.assertEqual(plan["seriallogging"]["declarations"], [SERIAL, SERIAL])
        with self.assertRaisesRegex(ValueError, "seriallogging"):
            services.strip(self.entries[SERIAL], "seriallogging")

    def test_required_inputs_must_be_regular_nonempty_members(self):
        for path in (SERIAL, PROXY, CRASH, SOCKET_PROGRAM, CRASH_PROGRAM, "SYSTEM/bin/logcat"):
            with self.subTest(path):
                self.assertIn(path, self.inspect(omit=[path])[1])
                saved = self.entries.pop(path)
                self.assertIn(path, self.inspect()[1])
                self.entries[path] = b""
                self.assertIn(path, self.inspect()[1])
                del self.entries[path]
                link = ZipInfo(path)
                link.external_attr = 0o120777 << 16
                self.entries[link] = "elsewhere"
                self.assertIn(path, self.inspect()[1])
                del self.entries[link]
                self.entries[path] = saved

    def test_another_script_cannot_hide_launches_behind_a_symlink(self):
        link = ZipInfo(OTHER)
        link.external_attr = 0o120777 << 16
        del self.entries[OTHER]
        self.entries[link] = "init.real.rc"
        self.assertIn(OTHER, self.inspect()[1])

    def test_boringssl_aliases_must_point_to_the_checked_vendor_script(self):
        target = "boringssl_self_test.zygote64_32.rc"
        regular = "VENDOR/etc/" + target
        links = [ZipInfo("VENDOR/etc/boringssl_self_test." + mode + ".rc") for mode in ("no_zygote", "zygote32")]
        for link in links:
            link.external_attr = 0o120777 << 16
            self.entries[link] = target
        self.assertIn(links[0].filename, self.inspect()[1])
        self.entries[regular] = "on boot\n    start self_test\n"
        self.assertEqual(self.inspect()[1], "")
        self.entries[regular] += "    restart seriallogging\n"
        self.assertIn(f"{regular} would still start seriallogging", self.inspect()[1])
        self.entries[links[1]] = "../etc/" + target
        self.assertIn(links[1].filename, self.inspect()[1])

    def test_service_inventory_recognises_android_quoting_and_line_continuations(self):
        text = '  service "seriallogging" /system/bin/logcat\nservice socket_\\\n    vsock_proxy /vendor/bin/proxy\n'
        self.assertEqual(services.names(text), {"seriallogging", "socket_vsock_proxy"})

    def test_reject_malformed_scripts_without_printing_their_contents(self):
        valid = self.entries[SERIAL].encode()
        for content in (b"\xff", b"\0", b"service", b"service seriallogging # incomplete",
                        b"import", b"on", b"not a section", b"on boot\n    start seriallogging extra",
                        b'service seriallogging "unterminated', b"service other /bin/x\n    onrestart service"):
            with self.subTest(content):
                self.entries[SERIAL] = b"# private\n" + content + b"\n" + valid
                plan, errors = self.inspect()
                self.assertIn(SERIAL, errors)
                self.assertIn("malformed", errors)
                self.assertNotIn("private", errors + json.dumps(plan))

    def test_check_the_declared_program_without_echoing_it(self):
        self.entries[PROXY] = VENDOR.replace("/vendor/bin/socket_vsock_proxy", "/private/other")
        plan, errors = self.inspect()
        self.assertIn(PROXY, errors)
        self.assertNotIn("/private/other", errors + json.dumps(plan))

    def test_exclusive_binaries_cannot_have_another_user(self):
        for line in ("service other /vendor/bin/socket_vsock_proxy",
                     "on boot\n    exec -- /vendor/bin/socket_vsock_proxy",
                     "on boot\n    exec_background root root -- /vendor/bin/socket_vsock_proxy"):
            with self.subTest(line):
                self.entries[OTHER] = line
                errors = self.inspect()[1]
                self.assertIn(OTHER, errors)
                self.assertIn(SOCKET_PROGRAM, errors)

    def test_launches_in_another_script_would_survive_cleanup(self):
        for command in ("start", "enable", "restart", "exec_start", "restart --only-if-running",
                        "onrestart start", "setprop ctl.start", "start \\\n    "):
            with self.subTest(command):
                self.entries[OTHER] = f"on boot\n    {command} socket_vsock_proxy # comment\n"
                errors = self.inspect()[1]
                self.assertIn(OTHER, errors)
                self.assertIn("socket_vsock_proxy", errors)


class Services(unittest.TestCase):
    def tree(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        tree = Path(directory.name)
        for name, (script, program) in services.REMOVED.items():
            for path in filter(None, (script, program)):
                (tree / path).parent.mkdir(parents=True, exist_ok=True)
                (tree / path).write_text(f"# note\nservice {name} /bin/x\n    user root\n")
        (tree / services.REMOVED["socket_vsock_proxy"][0]).write_text(VENDOR)
        return tree

    def files(self, tree):
        return sorted(str(p.relative_to(tree)) for p in tree.rglob("*") if p.is_file())

    def test_all_go(self):
        tree = self.tree()
        services.remove(tree)
        self.assertEqual(self.files(tree), ["VENDOR/etc/init/init.cutf_cvm.rc"])
        text = (tree / "VENDOR/etc/init/init.cutf_cvm.rc").read_text()
        self.assertEqual(services.names(text), {"bugreport"})
        # Every other line stays, in order.
        self.assertEqual(text.splitlines(), [line for line in VENDOR.splitlines() if "vsock" not in line and
                                             line != "    user root"][:4] + VENDOR.splitlines()[8:])

    def test_one_can_stay(self):
        tree = self.tree()
        services.remove(tree, ("seriallogging",))
        self.assertIn("VENDOR/etc/init/seriallogging.rc", self.files(tree))
        self.assertNotIn("PRODUCT/etc/init/init.rc", self.files(tree))

    def test_a_changed_build_stops_the_flow(self):
        tree = self.tree()
        services.remove(tree)
        with self.assertRaises(FileNotFoundError):
            services.remove(tree)
        with self.assertRaisesRegex(ValueError, "socket_vsock_proxy"):
            services.strip("service other /bin/other\n", "socket_vsock_proxy")
        # A name that only starts the same is another service.
        self.assertIn("start proxy2", services.strip("on boot\n    start proxy2\n    start proxy\nservice proxy /x\n", "proxy"))

    def test_the_list(self):
        self.assertFalse(services.REMOVED.keys() & services.KEPT.keys())
        self.assertEqual(set(services.REMOVED), {"seriallogging", "socket_vsock_proxy", "tombstone_transmit"})
        self.assertEqual(len(services.WATCHED), 9)

    def test_only_a_lab_build_keeps_the_log_stream(self):
        base = ["/tmp/release-work", "--keys", "/tmp/k", "--version", "1"]
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(release.arguments(base).keep, ())
            self.assertEqual(release.arguments(base + ["--lab-only-keep-log-stream"]).keep, ("seriallogging",))
            with self.assertRaises(SystemExit):
                release.arguments(base + ["--drop-log-stream"])


if __name__ == "__main__":
    unittest.main()
