from contextlib import contextmanager, redirect_stdout
import io
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import Mock, patch

if __package__:
    from . import collect
else:
    import collect


def frame(data):
    return struct.pack(">I", len(data)) + data


def reply(**fields):
    return frame(json.dumps({"v": 1, "ok": True, **fields}).encode())


class Collection(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.apk = Path(directory.name) / "probe.apk"
        self.apk.write_bytes(b"test")
        self.output = self.apk.with_suffix(".json")

    def run_export(self, export):
        guest = collect.Guest(self.apk.parent, timeout=None)
        responses = iter([reply(), reply(), export])
        requests = []

        @contextmanager
        def connection():
            sock = Mock()
            sock.sendall.side_effect = requests.append
            yield sock, io.BytesIO(next(responses))

        with patch.object(guest, "connection", connection), patch("builtins.input"), redirect_stdout(io.StringIO()):
            collect.collect(guest, self.apk, self.output)
        return requests

    def test_installs_launches_and_waits_for_the_final_frame(self):
        first, second = b'{"schema":2,', b'"build":{}}'
        requests = self.run_export(reply(name="report.json") + frame(first) + frame(second) + frame(b"") + reply())
        self.assertEqual(self.output.read_bytes(), first + second)
        self.assertEqual(requests.pop(1), b"test")
        messages = [json.loads(request[4:]) for request in requests]
        self.assertEqual([msg["op"] for msg in messages], ["install", "launch", "file.export", "file.accept"])
        self.assertEqual(messages[1]["activity"], "org.local.emulatte.probe.ProbeActivity")
        self.assertEqual(messages[1]["display"], 0)

    def test_wrong_document_and_incomplete_exports_leave_no_output(self):
        for response in (reply(name="other.json"), reply(name="report.json") + frame(b"{}") + frame(b""),
                         reply(name="report.json") + frame(b"{}") + frame(b"") + reply()):
            with self.subTest(response=response), self.assertRaises((ConnectionError, ValueError)):
                self.run_export(response)
            self.assertFalse(self.output.exists())

    def test_preserves_previous_report(self):
        self.output.write_bytes(b"old")
        with self.assertRaises(FileExistsError):
            self.run_export(b"")
        self.assertEqual(self.output.read_bytes(), b"old")
