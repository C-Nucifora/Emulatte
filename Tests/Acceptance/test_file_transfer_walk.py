"""Exercise the hosted file fixtures without a window server."""

import base64
from contextlib import ExitStack, contextmanager
import hashlib
import io
import json
from pathlib import Path
import runpy
import socket
import socketserver
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parents[1] / "UISmoke"
sys.path.insert(0, str(HERE))
import file_transfer_walk as walk
from protocol import Guest, Rejected, read_exact, receive, send_json
import sim


class UploadSelectionTests(unittest.TestCase):
    def test_switch_views_once_and_select_only_the_confirmed_file(self):
        def wait(description, read):
            self.assertIsNone(read())
            self.assertIsNone(read())
            return read()

        def current(phase):
            self.assertEqual(phase, "list")
            value = next(states)
            if value is None:
                raise walk.obs.Unavailable()
            return value

        with patch.object(walk.subprocess, "run") as driver:
            driver.return_value.stdout = "release-ack 19 command\n"
            selected = []
            for end in ("ready", "row", "icon", "only file"):
                states = iter([None, "columns", end])
                walk.select_upload("driver", "columns", current, lambda *args: selected.append(args), wait)
                driver.assert_called_once_with(["driver", "hid", "events"],
                                               input="press 19 command\nrelease-ack 19 command\n",
                                               text=True, check=True, stdout=walk.subprocess.PIPE)
                driver.reset_mock()
            self.assertEqual(selected, [("select", "row"), ("select", "icon"), ("select", "only file")])
            driver.return_value.stdout = "release-ack 20 command\n"
            with self.assertRaisesRegex(RuntimeError, "shortcut"):
                walk.select_upload("driver", "columns", current, self.fail, wait)

    def test_focus_once_then_wait_for_the_file_column_or_a_new_view(self):
        def wait(description, read):
            for _ in range(3):
                result = read()
                if result:
                    return result
            raise TimeoutError(description)

        with patch.object(walk.subprocess, "run") as driver:
            driver.return_value.stdout = "release-ack 19 command\n"
            for end in ("only file", "ready", "row", "icon", "focus"):
                states = iter(["focus", "focus", "columns", end])
                calls = []

                def current(phase):
                    calls.append(("read", phase))
                    return next(states)

                def act(*args):
                    calls.append(args)

                if end == "focus":
                    with self.assertRaisesRegex(TimeoutError, "one-file list"):
                        walk.select_upload("driver", "columns", current, act, wait)
                else:
                    walk.select_upload("driver", "columns", current, act, wait)
                expected = [("read", "list"), ("focus",)] + [("read", "focused")] * 3
                if end not in ("ready", "focus"):
                    expected.append(("select", end))
                self.assertEqual(calls, expected)
                driver.assert_called_once()
                driver.reset_mock()

    def test_columns_without_a_writable_row_never_get_a_second_shortcut(self):
        def current(phase):
            self.assertEqual(phase, "list")
            raise walk.obs.Unavailable()

        def wait(description, read):
            for _ in range(5):
                self.assertIsNone(read())
            raise TimeoutError(description)

        with patch.object(walk.subprocess, "run") as driver:
            driver.return_value.stdout = "release-ack 19 command\n"
            with self.assertRaisesRegex(TimeoutError, "Upload selection"):
                walk.select_upload("driver", "columns", current, self.fail, wait)
            driver.assert_called_once()

    def test_direct_selection_needs_no_shortcut_or_second_attempt(self):
        with patch.object(walk.subprocess, "run") as driver:
            selected = []
            walk.select_upload("driver", "ready", self.fail, self.fail, self.fail)
            with self.assertRaises(RuntimeError):
                walk.select_upload("driver", "unknown", self.fail, self.fail, self.fail)

            def rejected(action, phase):
                self.assertEqual((action, phase), ("select", target))
                selected.append(target)
                raise walk.obs.Unavailable()

            for target in ("row", "icon"):
                with self.assertRaises(walk.obs.Unavailable):
                    walk.select_upload("driver", target, self.fail, rejected, self.fail)
            self.assertEqual(selected, ["row", "icon"])
            driver.assert_not_called()


class FileTransferTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.enter_context(patch.object(sys, "path", sys.path.copy()))
        stack.enter_context(patch.object(socketserver.ThreadingUnixStreamServer, "daemon_threads", True))
        fixture = runpy.run_path(str(HERE / "avo-vmm"))
        stack.enter_context(patch.object(sim, "Service", fixture["WindowService"]))
        self.sim = stack.enter_context(fixture["WindowSimulator"](self.home))
        self.sim.trace = io.StringIO()
        self.guest = Guest(self.home, timeout=30)

    def events(self, key):
        rows = map(json.loads, self.sim.trace.getvalue().splitlines())
        return [row for row in rows if key in row]

    def upload(self, name="note.txt", data=walk.NOTE, **fields):
        with self.guest.request("file.import", name=name, size=len(data), **fields) as (sock, stream):
            sock.sendall(data)
            return receive(stream)["name"]

    @contextmanager
    def install_prompt(self, package, data):
        parts = [dict(name="base.apk", size=len(data))]
        with self.guest.request("install", package=package, parts=parts, installPrompt=True) as (sock, stream):
            sock.sendall(data)
            self.assertEqual(receive(stream)["event"], "installPrompt")
            yield sock, stream

    def test_cancelling_an_install_leaves_the_next_answer_for_the_new_package(self):
        for package in ("test.second", "test.first"):
            with self.subTest(package=package):
                with self.install_prompt("test.first", b"old"):
                    self.assertEqual(self.sim.installed, {})
                with self.install_prompt(package, b"new") as (_, stream):
                    self.guest.call("test.confirmInstall", confirm=True)
                    self.assertEqual(receive(stream), dict(v=1, ok=True))
                    self.assertEqual(stream.read(), b"")
                self.assertEqual(self.sim.installed, {package: [("base.apk", hashlib.sha256(b"new").hexdigest())]})
                self.sim.installed.clear()

    def test_refusal_and_incompatibility_only_answer_the_front_prompt(self):
        with self.install_prompt("test.first", b"old") as (_, first):
            with self.install_prompt("test.second", b"new") as (_, second):
                self.guest.call("test.confirmInstall", confirm=False)
                with self.assertRaises(Rejected) as reply:
                    receive(second)
                self.assertEqual(reply.exception.code, "aborted")
            self.guest.call("test.incompatibleInstall")
            with self.assertRaisesRegex(Rejected, "incompatible"):
                receive(first)
        self.assertEqual(self.sim.installed, {})

    def test_closing_an_install_ends_its_prompt_without_an_answer(self):
        with self.install_prompt("test.first", b"apk") as (sock, stream):
            sock.shutdown(socket.SHUT_WR)
            self.assertEqual(stream.read(), b"")
        with self.assertRaises(Rejected):
            self.guest.call("test.confirmInstall", confirm=True)
        self.assertEqual(self.sim.installed, {})

    def test_receipts_include_the_actual_bytes_assigned_name_and_only_the_image_date(self):
        png = base64.b64decode(walk.icon(48)["png"])
        self.assertEqual(self.upload("picture.png", png, modified=walk.OLD_NS // 1_000_000),
                         "Android picture.png")
        self.assertEqual(self.upload(), "Android note.txt")
        self.assertEqual(self.sim.downloads, {"Android picture.png": png, "Android note.txt": walk.NOTE})
        image, note = self.events("fileImport")
        walk.check_import([image], "picture.png", png, image=True)
        walk.check_import([note], "note.txt", walk.NOTE, image=False)
        # Even a null modified field on a document is a regression.
        note["fileImport"]["modified"] = None
        with self.assertRaises(RuntimeError):
            walk.check_import([note], "note.txt", walk.NOTE, image=False)
        with self.assertRaises(RuntimeError):
            walk.check_import([image], "picture.png", png[::-1], image=True)

    def test_receive_the_chosen_download_and_decline_an_oversized_offer(self):
        name = self.upload()
        self.upload("second.txt", b"another file")
        self.guest.call("test.offerFile", name=name, mode="save")
        digest = hashlib.sha256()
        self.assertEqual(self.guest.export(name, digest), len(walk.NOTE))
        self.assertEqual(digest.digest(), hashlib.sha256(walk.NOTE).digest())
        for mode in ("existing", "oversize"):
            self.guest.call("test.offerFile", name=name, mode=mode)
            with self.guest.request("file.export") as (sock, stream):
                offer = receive(stream)
                self.assertEqual(offer["name"], name)
                self.assertEqual(offer.get("size"), 2**63 - 1 if mode == "oversize" else None)
                sock.shutdown(socket.SHUT_WR)
                stream.read()  # Wait for the server to close without accepting the offer.
            self.assertEqual(self.events("exportClosed")[-1], dict(exportClosed=mode, accepted=False))

    def test_cancellation_and_late_collision_hold_the_end_marker(self):
        name = self.upload()
        for mode in ("cancel", "occupied"):
            self.guest.call("test.offerFile", name=name, mode=mode)
            with self.guest.request("file.export") as (sock, stream):
                self.assertEqual(receive(stream)["name"], name)
                send_json(sock, "file.accept")
                size, = struct.unpack(">I", read_exact(stream, 4))
                self.assertEqual(read_exact(stream, size), walk.NOTE)
                if mode == "cancel":
                    sock.shutdown(socket.SHUT_WR)
                else:
                    self.guest.call("test.finishFile")
                    self.assertEqual(read_exact(stream, 4), bytes(4))
                    self.assertEqual(receive(stream), dict(v=1, ok=True))
                self.assertEqual(stream.read(), b"")
            self.assertEqual(self.events("exportClosed")[-1], dict(exportClosed=mode, accepted=True))

    def test_hidden_files_and_a_changed_date_fail_even_with_identical_bytes(self):
        folder = self.home / "destination"
        folder.mkdir()
        path = folder / "note.txt"
        walk.fixture(path, walk.ORIGINAL)
        walk.contents(path, walk.ORIGINAL, original=True)
        partial = folder / ".unfinished"
        partial.touch()
        with self.assertRaises(RuntimeError):
            walk.contents(path, walk.ORIGINAL, original=True)
        partial.unlink()
        path.touch()
        with self.assertRaises(RuntimeError):
            walk.contents(path, walk.ORIGINAL, original=True)


if __name__ == "__main__":
    unittest.main()
