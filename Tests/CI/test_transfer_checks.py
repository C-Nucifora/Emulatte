"""Check the Sharing walk with synthetic receipts and a disposable account."""

import hashlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "UISmoke"))
import file_transfer_walk as walk


class RunnerFolderTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.account = Path(directory.name)
        account = patch("transfer_folders.pwd.getpwuid")
        account.start().return_value.pw_dir = str(self.account)
        self.addCleanup(account.stop)
        for name in ("Desktop", "Documents", "Downloads"):
            (self.account / name).mkdir()

    def test_check_each_folder_including_hidden_entries(self):
        for folder in self.account.iterdir():
            with self.subTest(folder=folder.name):
                path = folder / ".partial"
                with walk.watch_runner_folders() as verify:
                    path.touch()
                    try:
                        with self.assertRaisesRegex(RuntimeError, folder.name):
                            verify()
                        self.assertTrue(path.exists())
                    finally:
                        path.unlink()

    def test_check_on_failure_even_before_save_finishes(self):
        with self.assertRaisesRegex(RuntimeError, "Android note"):
            with walk.watch_runner_folders():
                (self.account / "Documents/Android note.txt").touch()
                raise TimeoutError("Panel did not close")

    def test_existing_files_and_the_test_destination_are_allowed(self):
        (self.account / "Downloads/Android note.txt").touch()
        with walk.watch_runner_folders() as verify:
            (self.account / "ui-smoke-test").mkdir()
            verify()

    def test_an_unreadable_listing_cannot_pass(self):
        with patch.object(Path, "iterdir", side_effect=PermissionError), self.assertRaises(PermissionError):
            with walk.watch_runner_folders():
                self.fail("Started a transfer without a listing")


class TransferChecks(unittest.TestCase):
    def test_an_overwrite_with_the_original_date_fails(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "Android note.txt"
            walk.fixture(path, walk.NOTE)
            walk.contents(path, walk.NOTE)
            with self.assertRaisesRegex(RuntimeError, hashlib.sha256(walk.NOTE).hexdigest()):
                walk.contents(path, walk.ORIGINAL, original=True)

    def test_image_date_must_be_a_json_integer(self):
        name = "picture.png"
        data = b"picture"
        request = dict(v=1, op="file.import", name=name, size=len(data), modified=walk.OLD_NS // 1_000_000)
        receipt = dict(v=1, ok=True, name="Android " + name, size=len(data),
                       sha256=hashlib.sha256(data).hexdigest())
        rows = [dict(fileImport=request, receipt=receipt)]
        walk.check_import(rows, name, data, image=True)
        request["modified"] = float(request["modified"])
        with self.assertRaises(RuntimeError):
            walk.check_import(rows, name, data, image=True)


if __name__ == "__main__":
    unittest.main()
