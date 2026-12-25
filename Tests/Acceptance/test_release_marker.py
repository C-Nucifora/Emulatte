from contextlib import contextmanager
import io
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import Mock, patch

from device_common import SERVICE
from protocol import Rejected
from release_marker import main


class ReleaseMarkerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.files = {"keep.obb": 42}
        self.image = dict(revision="", payloadSHA256="", stockBuild="", features=[], release="17",
                          sdk="37", type="user", securityPatch="2026-12-05")
        self.writes = []
        self.boot("first")

    def boot(self, fingerprint):
        self.image["fingerprint"] = fingerprint
        android = dict(fingerprint=fingerprint, securityPatch=dict(system="2026-12-05"))
        facts = dict(kind="emulatte-image-facts", format=1, sdk=37, android=android,
                     secure=True, debuggable=False, osVersion="17")
        self.facts = self.root / "release.facts.json"
        self.facts.write_text(json.dumps(facts))

    def call(self, op, **args):
        if op == "list":
            return dict(sdk=37, apps=[])
        if op == "image.info":
            return dict(image=self.image)
        self.assertEqual((op, args), ("obb.list", dict(package=SERVICE)))
        return dict(files=[dict(name=n, size=s) for n, s in self.files.items()], free=1024)

    @contextmanager
    def request(self, op, *, package, name, size):
        self.assertEqual((op, package), ("obb.import", SERVICE))
        self.writes.append(name)
        body = b'{"v":1,"ok":true}'
        sock = Mock()
        yield sock, io.BytesIO(struct.pack(">I", len(body)) + body)
        self.assertEqual(len(sock.sendall.call_args.args[0]), size)
        self.files[name] = size

    def phase(self, *args):
        with patch("release_marker.Guest", return_value=self) as guest, \
                patch("release_marker.secrets.token_hex", return_value="ab" * 16):
            name = main(["--disposable-runtime", str(self.root), "--facts", str(self.facts), *args])
            guest.assert_called_once_with(self.root, timeout=None)
            return name

    def test_update_and_both_restart_outcomes(self):
        name = self.phase("init")
        original = self.files.copy()
        self.boot("second")
        self.phase("update", name)
        self.assertNotEqual(original[name], self.files[name])
        self.phase("confirmed", name)
        self.assertRaises(ValueError, self.phase, "reverted", name)
        self.files = original
        self.boot("first")
        self.phase("reverted", name)
        self.assertRaises(ValueError, self.phase, "confirmed", name)
        self.assertEqual(self.files["keep.obb"], 42)
        self.assertEqual(self.writes, [name, name])

    def test_wrong_build_stops_before_write(self):
        for key in ("fingerprint", "type", "sdk", "release", "securityPatch"):
            with patch.dict(self.image, {key: "wrong"}), self.assertRaisesRegex(ValueError, key):
                self.phase("init")
        self.assertFalse(self.writes)

    def test_development_facts_stop_before_contacting_android(self):
        facts = json.loads(self.facts.read_text())
        for changes in (dict(secure=False), dict(debuggable=True), dict(secure=1)):
            self.facts.write_text(json.dumps({**facts, **changes}))
            with patch.object(self, "call") as call, self.assertRaises(ValueError):
                self.phase("init")
            call.assert_not_called()
        self.assertFalse(self.writes)

    def test_collision_missing_wrong_size_and_refusal(self):
        name = self.phase("init")
        self.assertRaises(ValueError, self.phase, "init")
        self.files[name] = 999
        self.assertRaises(ValueError, self.phase, "update", name)
        del self.files[name]
        self.assertRaises(ValueError, self.phase, "update", name)
        error = Rejected(dict(code="locked"))
        with patch.object(self, "request", side_effect=error), self.assertRaises(Rejected):
            self.phase("init")
        self.assertEqual(self.writes, [name])
