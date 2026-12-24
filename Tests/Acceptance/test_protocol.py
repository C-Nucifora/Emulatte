import io
import json
from pathlib import Path
import socket
import struct
import tempfile
import unittest
from unittest.mock import patch, PropertyMock
import zlib

from emulatte_acceptance import check_identity, keystrokes
from frames import Layout, Ring, Unavailable, save_png
from protocol import receive, Rejected, send_json
from sim import Screen


def frame(body):
    return io.BytesIO(struct.pack(">I", len(body)) + body)


class ProtocolTests(unittest.TestCase):
    def test_v1_request_length_and_unicode(self):
        client, peer = socket.socketpair()
        with client, peer, peer.makefile("rb") as stream:
            send_json(client, "clipboard.set", text="café")
            length, = struct.unpack(">I", stream.read(4))
            self.assertEqual(json.loads(stream.read(length)),
                             {"op": "clipboard.set", "v": 1, "text": "café"})

    def test_oversized_request(self):
        with self.assertRaisesRegex(ValueError, "1 MiB"):
            send_json(None, "clipboard.set", text="a" * (1 << 20))

    def test_invalid_reply_sizes_and_truncated_read(self):
        for size in (0, 16 * 1024 * 1024 + 1):
            with self.subTest(size=size), self.assertRaises(ValueError):
                receive(io.BytesIO(struct.pack(">I", size)))
        with self.assertRaises(ConnectionError):
            receive(io.BytesIO(b"\0\0\0\x04{}"))

    def test_invalid_json_and_envelopes(self):
        for data in (b"\xff", b"[]", b'{"v":1,"ok":1}', b'{"v":true,"ok":true}',
                     b'{"v":2,"ok":true}', b'{"v":1,"ok":false,"error":5}'):
            with self.subTest(data=data), self.assertRaises(ValueError):
                receive(frame(data))

    def test_explicit_lock_code_only(self):
        for code in ("locked", "denied", None):
            reply = dict(v=1, ok=False, error="Unlock Android")
            if code:
                reply["code"] = code
            with self.assertRaises(Rejected) as result:
                receive(frame(json.dumps(reply).encode()))
            self.assertEqual(result.exception.code, code)

    def test_guest_client_allows_missing_error_message(self):
        with self.assertRaisesRegex(Rejected, "Android declined"):
            receive(frame(b'{"v":1,"ok":false}'))

    def test_key_positions(self):
        self.assertEqual(list(keystrokes("Az0? ")),
                         [(30, True), (44, False), (11, False), (53, True), (57, False)])
        with self.assertRaises(ValueError):
            list(keystrokes("é"))

    def test_size_and_hash_are_both_required(self):
        expected = {"size": 3, "sha256": "abc"}
        for mismatch in ({"size": 4}, {"sha256": "abd"}):
            with self.assertRaises(ValueError):
                check_identity(expected, {**expected, **mismatch})

    def test_layout_validation(self):
        valid = "frames 2 9 80 65 320 1 shm:/frame 2"
        self.assertEqual(Layout.parse(valid.split(" ", 7)).name, "/frame 2")
        for old, new in (("320", "324"), ("320", "316"), ("80", "0"), ("1 shm", "2 shm"),
                         ("shm:", "file:"), (" 9 ", " -1 ")):
            with self.subTest(new=new), self.assertRaises(ValueError):
                Layout.parse(valid.replace(old, new).split(" ", 7))


class RingTests(unittest.TestCase):
    def screen(self, generation):
        try:
            screen = Screen(1, generation, 67, 65, 60)
        except Unavailable as error:
            self.skipTest(str(error))
        self.addCleanup(screen.close)
        return screen, Layout.parse(screen.layout.split(" ", 7))

    def test_page_alignment_slot_selection_and_colour_order(self):
        for generation, pixel in ((1, b"\x10\x20\x30"), (2, b"\x30\x20\x10")):
            screen, layout = self.screen(generation)
            self.assertEqual(layout.slot_size, 32768)
            ring = Ring(layout)
            self.addCleanup(ring.close)
            self.assertIsNone(ring.snapshot())
            for seq in range(1, 5):
                screen.paint()
                self.assertEqual(ring.sequence, seq)
                self.assertEqual(ring.snapshot(), pixel * (67 * 65))
                self.assertIsNone(ring.snapshot(seq + 1))

    def test_overwritten_slot_is_discarded(self):
        screen, layout = self.screen(1)
        screen.paint()
        ring = Ring(layout)
        self.addCleanup(ring.close)
        with patch.object(Ring, "sequence", new_callable=PropertyMock, side_effect=[1, 3]):
            self.assertIsNone(ring.snapshot())

    def test_header_must_match_event(self):
        screen, layout = self.screen(1)
        screen.data[8] = 2
        with self.assertRaisesRegex(ValueError, "header"):
            Ring(layout)

    def test_png_has_opaque_rgb_scanlines_and_valid_checksums(self):
        screen, layout = self.screen(2)
        screen.paint()
        ring = Ring(layout)
        self.addCleanup(ring.close)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "frame.png"
            save_png(path, layout, ring.snapshot())
            data = io.BytesIO(path.read_bytes())
        self.assertEqual(data.read(8), b"\x89PNG\r\n\x1a\n")
        chunks = {}
        for expected in (b"IHDR", b"IDAT", b"IEND"):
            length, tag = struct.unpack(">I4s", data.read(8))
            self.assertEqual(tag, expected)
            chunks[tag] = data.read(length)
            self.assertEqual(data.read(4), struct.pack(">I", zlib.crc32(tag + chunks[tag])))
        self.assertEqual(struct.unpack(">2I5B", chunks[b"IHDR"]), (67, 65, 8, 2, 0, 0, 0))
        self.assertEqual(zlib.decompress(chunks[b"IDAT"]), (b"\0" + b"\x30\x20\x10" * 67) * 65)
