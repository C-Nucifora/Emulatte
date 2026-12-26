"""Check which services leave a release and that nothing else in their scripts changes."""

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Android/Image/release"), str(ROOT / "Android/Image/remix")]
import release
import services

VENDOR = """on boot
    mkdir /data/vendor/wifi 0770 wifi wifi
    start socket_vsock_proxy
    start nfc_hal_service

service socket_vsock_proxy /vendor/bin/socket_vsock_proxy -server_vsock_port=6520
    user root

service bugreport /system/bin/dumpstate
    disabled
"""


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
