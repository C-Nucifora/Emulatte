"""Check the licence files installed in a macOS app without building the app."""

import hashlib
import importlib.util
import plistlib
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("check_licenses", ROOT / "Tools/Release/check-licenses.py")
licences = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(licences)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class BundleLicenceTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.resources = self.root / "Emulatte.app/Contents/Resources"
        self.folder = self.resources / "Licenses"
        self.renderer = self.folder / "Renderer"
        (self.renderer / "loader").mkdir(parents=True)
        for name in ("LICENSE", "NOTICE"):
            shutil.copy(ROOT / name, self.resources)
        shutil.copytree(ROOT / "ThirdParty/AvoPackages", self.resources / "AvoPackages")
        shutil.copytree(ROOT / "ThirdParty/ANGLE", self.renderer / "angle")

        self.sources = self.root / "renderer.sources"
        self.sources.write_text("loader example/loader revision archive\n")
        self.text = self.renderer / "loader/LICENSE"
        self.text.write_bytes(b"Loader licence\n")
        self.inventory = self.root / "renderer-licenses.sha256"
        self.write_inventory(self.text)
        self.index = self.renderer / "INDEX.txt"
        self.write_holders(b"loader/loader/\nCopyright 2026 Example\n")
        self.assertEqual(self.problems(), [])

    def write_inventory(self, *paths):
        rows = [f"# renderer.sources {digest(self.sources.read_bytes())}"]
        for path in paths:
            rows.append(f"{digest(path.read_bytes())}  {path.relative_to(self.renderer)}")
        self.inventory.write_text("\n".join(rows) + "\n")

    def write_holders(self, data):
        (self.renderer / "copyright-holders.txt").write_bytes(data)
        self.index.write_text(
            f"copyright-holders.txt SHA-256 {digest(data)}\n\n"
            "Licence directory and source revision\nloader/  example/loader@revision\n")

    def problems(self):
        with patch.object(licences, "check_engine", return_value=0):
            return licences.check(self.folder, self.sources)[0]

    def assert_problem(self, name):
        problems = self.problems()
        self.assertTrue(any(name in problem for problem in problems), problems)

    def test_each_app_text_must_match_the_checkout(self):
        for name in ("LICENSE", "NOTICE", "AvoPackages/LICENSE", "AvoPackages/NOTICE", "AvoPackages/README.md"):
            path = self.resources / name
            original = path.read_bytes()
            for data in (None, b"", b"old text\n"):
                with self.subTest(name=name, data=data):
                    if data is None:
                        path.unlink()
                    else:
                        path.write_bytes(data)
                    self.assert_problem("Contents/Resources/" + name)
            path.write_bytes(original)

    def test_exchanged_notices_do_not_pass(self):
        app = self.resources / "NOTICE"
        avo = self.resources / "AvoPackages/NOTICE"
        first, second = app.read_bytes(), avo.read_bytes()
        app.write_bytes(second)
        avo.write_bytes(first)
        self.assert_problem("Contents/Resources/NOTICE")
        self.assert_problem("Contents/Resources/AvoPackages/NOTICE")

    def test_only_a_bundled_framework_needs_sparkle_terms(self):
        info = self.resources.parent / "Frameworks/Sparkle.framework/Versions/B/Resources/Info.plist"
        info.parent.mkdir(parents=True)
        info.write_bytes(plistlib.dumps({"CFBundleShortVersionString": "2.11.1"}))
        path = self.folder / "Sparkle/LICENSE"
        self.assert_problem("Sparkle/LICENSE")
        path.parent.mkdir()
        for text in (b"", b" \n", (ROOT / "LICENSE").read_bytes()):
            path.write_bytes(text)
            self.assert_problem("Sparkle/LICENSE")
        original = b"Example licence with a trailing space \n"
        with patch.dict(licences.SPARKLE_LICENCES, {"2.11.1": digest(original)}):
            path.write_bytes(original)
            self.assertEqual(self.problems(), [])
            path.write_bytes(original.rstrip() + b"\n")
            self.assert_problem("Sparkle/LICENSE")

    def test_sparkle_needs_a_reviewed_version(self):
        info = self.resources.parent / "Frameworks/Sparkle.framework/Versions/B/Resources/Info.plist"
        info.parent.mkdir(parents=True)
        self.assert_problem("Info.plist")
        for invalid in (b"invalid", b'<?xml version="1.0"?><plist>'):
            info.write_bytes(invalid)
            self.assert_problem("Info.plist")
        for metadata in ([], {}, {"CFBundleShortVersionString": []}, {"CFBundleShortVersionString": "99"}):
            info.write_bytes(plistlib.dumps(metadata))
            self.assert_problem("No reviewed licence")

    def test_standalone_licences_need_no_app(self):
        self.folder = self.folder.rename(self.root / "Licenses")
        self.assertEqual(self.problems(), [])

    def test_mislabelled_or_stale_renderer_text(self):
        self.text.rename(self.text.with_name("NOTICE"))
        self.assert_problem("Renderer/loader/LICENSE")
        self.text.write_bytes(b"Another licence\n")
        self.assert_problem("Renderer/loader/LICENSE")

    def test_a_parent_and_a_nested_source_each_need_a_licence(self):
        with self.sources.open("a") as sources:
            sources.write("loader/child example/child revision archive\n")
        with self.index.open("a") as index:
            index.write("loader/child/  example/child@revision\n")
        child = self.renderer / "loader/child/LICENSE"
        child.parent.mkdir()
        child.write_bytes(b"Child licence\n")
        self.write_inventory(self.text, child)
        self.assertEqual(self.problems(), [])
        self.text.unlink()
        self.write_inventory(child)
        self.assert_problem("no licence text for loader")

    def test_notice_without_licence(self):
        notice = self.text.rename(self.text.with_name("NOTICE"))
        self.write_inventory(notice)
        self.assert_problem("no licence text for loader")

    def test_a_source_can_list_its_terms_in_licenses(self):
        terms = self.text.parent / "LICENSES/MIT.txt"
        terms.parent.mkdir()
        self.text.rename(terms)
        self.write_inventory(terms)
        self.assertEqual(self.problems(), [])

    def test_a_pinned_blank_text_is_empty(self):
        self.text.write_bytes(b" \n\t")
        self.write_inventory(self.text)
        self.assert_problem("Renderer/loader/LICENSE")

    def test_invalid_inventory_row_names_the_inventory(self):
        with self.inventory.open("a") as inventory:
            inventory.write("missing-path\n")
        self.assert_problem("renderer-licenses.sha256")

    def test_matching_hash_alone_cannot_replace_the_holders(self):
        for data in (b" \n", b"loader/loader/\n\n"):
            with self.subTest(data=data):
                self.write_holders(data)
                self.assert_problem("Renderer/copyright-holders.txt")

    def test_repeated_or_broken_source_list(self):
        original = self.index.read_text()
        for data in (original + "\nLicence directory and source revision\nloader/  example/loader@old\n",
                     original.replace("loader/  ", "")):
            with self.subTest(data=data):
                self.index.write_text(data)
                self.assert_problem("Renderer/INDEX.txt")
