"""Notice coverage in a tiny unpacked image. All names and texts are test data."""

import gzip
import hashlib
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import notices


def put(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def entry(path, key):
    return f'<file-name contentId="{key}">{path}</file-name>'.encode()


def text(key, body=b"Sample"):
    return f'<file-content contentId="{key}"><![CDATA['.encode() + body + b']]></file-content>'


class NoticeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.fs = Path(temp.name)
        for name in notices.ROOTS:
            self.write_index(name)
        self.system = self.fs / "system/system"

    def write_index(self, name, *items):
        raw = b"<licenses>" + b"".join(items) + b"</licenses>"
        return put(self.fs / notices.ROOTS[name] / "etc/NOTICE.xml.gz", gzip.compress(raw))

    def part(self, name="system"):
        return notices.inventory(self.fs, "test")["partitions"][name]

    def test_sdk_comparison_requires_the_pinned_target_files_offline(self):
        folder = self.fs / "images"
        for name in notices.kernel.IMAGES:
            put(folder / name, b"image")
        build = notices.remix.DEFAULT_BUILD
        target = notices.remix.DEFAULT_TARGET
        cache = self.fs / "cache" / f"{build}-{target}"
        args = [str(folder), "--compare-sdk"]
        with patch("subprocess.run") as command:
            with self.assertRaises(FileNotFoundError):
                notices.main(args)
            self.assertFalse(cache.exists())
            archive = f"{target.removesuffix('-userdebug')}-target_files-{build}.zip"
            put(cache / archive, b"wrong")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                notices.main(args)
            command.assert_not_called()

    def test_webview_credits_use_the_verified_product_and_original_output_path(self):
        folder = self.fs / "images"
        for name in notices.kernel.IMAGES:
            put(folder / name, b"image")
        name = "/product/app/webview/webview.apk"
        output = self.fs.resolve() / "credits.bin"

        def unpack(command, destination, image):
            self.assertEqual(command, "fsck.erofs")
            partition = Path(destination.removeprefix("--extract="))
            self.assertEqual(image, f"lp/{partition.name}_a.img")
            root = partition / "system" if partition.name == "system" else partition
            put(root / "etc/NOTICE.xml.gz", gzip.compress(b"<licenses/>"))
            if partition.name == "product":
                put(partition / "app/webview/webview.apk", b"test WebView")

        def extract(apk, path):
            self.assertEqual(apk.read_bytes(), b"test WebView")
            self.assertEqual(path, output)
            return {"entries": 3, "apk": str(apk)}

        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.fs)
        stdout = io.StringIO()
        with patch.dict(os.environ), redirect_stdout(stdout), patch.object(notices.compare, "tools") as tools, \
                patch.object(notices.compare, "verified_boot") as verify, \
                patch.object(notices.compare, "out", side_effect=unpack), \
                patch.object(notices.webview_credits, "inspect", side_effect=extract):
            notices.main([str(folder), "--webview-credits", output.name])
        verify.assert_called_once()
        self.assertTrue(tools.call_args.kwargs["offline"])
        report = json.loads(stdout.getvalue())
        self.assertEqual(report["webviewCredits"], {"entries": 3, "apk": name})
        self.assertNotIn("sdkPayload", report)

    def test_exact_paths_across_all_five_program_directories(self):
        for folder in notices.PROGRAMS:
            put(self.system / folder / "a/b", b"x")
        put(self.system / "etc/a/b", b"x")
        self.write_index("system", entry("/system/bin/a/b", "ok"), entry("/system/lib/b", "ok"), text("ok"))
        self.write_index("product", entry("/system/app/a/b", "other"), text("other"))
        report = self.part()
        self.assertTrue(report["strictXml"])
        self.assertEqual(report["programFiles"], 5)
        self.assertEqual(report["unlisted"], ["/system/app/a/b", "/system/lib/a/b", "/system/lib64/a/b",
                                             "/system/priv-app/a/b"])

    def test_a_link_is_neither_another_program_nor_a_missing_file(self):
        product = self.fs / "product"
        put(product / "lib64/lib.so", b"x")
        (product / "app").mkdir()
        (product / "app/lib.so").symlink_to("/product/lib64/lib.so")
        (product / "app/link").symlink_to(self.system, target_is_directory=True)
        put(self.system / "app/other", b"x")
        names = ["/product/lib64/lib.so", "/product/app/lib.so", "/product/app/gone.apk"]
        self.write_index("product", *(entry(name, notices.SDK) for name in names), text(notices.SDK))
        report = self.part("product")
        self.assertEqual(report["programFiles"], 1)
        self.assertEqual(report["sdkAgreement"], {"files": [names[0]], "links": [names[1]], "absent": [names[2]]})

    def test_referenced_empty_and_missing_texts_are_reported_once(self):
        self.write_index("vendor", entry("/vendor/bin/tool", "a"), entry("/vendor/bin/tool", "b"),
                         entry("/vendor/bin/tool", "c"), entry("/vendor/bin/other", "b"),
                         text("a"), text("c", b"  "))
        report = self.part("vendor")
        self.assertEqual(report["indexedPaths"], 2)
        self.assertEqual(report["missingContentIds"], ["b", "c"])

    def test_unreadable_folder_stops_the_count(self):
        put(self.system / "bin/app", b"x")
        scan = os.scandir

        def read(path):
            if Path(path) == self.system / "bin":
                raise PermissionError("cannot list bin")
            return scan(path)

        with patch("os.scandir", read):
            with self.assertRaisesRegex(ValueError, "system: cannot list bin"):
                self.part()

    def test_split_licence_text_with_invalid_bytes(self):
        self.write_index("system", entry("/system/bin/tool", "a"),
                         b'<file-content contentId="a">\n<![CDATA[one\x0c]]><![CDATA[two\xff]]></file-content>')
        report = self.part()
        self.assertFalse(report["strictXml"])
        self.assertEqual(report["missingContentIds"], [])

    def test_invalid_bytes_in_text_leave_the_original_file_and_paths_intact(self):
        for bad in (b"\x0c", b"\xff", b"\x80\x81"):
            with self.subTest(bad=bad):
                body = b"Sample" + bad + entry("/system/bin/other", notices.SDK)
                put(self.system / "bin/other", b"x")
                path = self.write_index("system", entry("/system/bin/tool", "a"), text("a", body))
                original = path.read_bytes()
                report = self.part()
                self.assertFalse(report["strictXml"])
                self.assertEqual(report["unlisted"], ["/system/bin/other"])
                self.assertEqual(report["indexedPaths"], 1)
                self.assertEqual(report["sha256"], hashlib.sha256(original).hexdigest())
                self.assertEqual(path.read_bytes(), original)

    def test_invalid_indexes_are_never_reported_as_covered(self):
        for broken in (entry("relative", "a"), entry("/bad\x0c", "a"), entry("/file", ""),
                       b"<unknown/>", b"<file-name>", b'<file-name contentId="a">/bad\xff</file-name>',
                       b'<file-name contentId="a"><![CDATA[/bad\x0c]]></file-name>',
                       text(""), b'<file-content contentId="a">before<file-name/></file-content>'):
            with self.subTest(broken=broken):
                self.write_index("system_ext", broken, text("a", b"bad\x0c"))
                with self.assertRaisesRegex(ValueError, "system_ext"):
                    self.part("system_ext")

    def test_refuse_to_follow_a_notice_outside_a_partition(self):
        path = self.write_index("product")
        path.unlink()
        path.symlink_to(self.system / "etc/NOTICE.xml.gz")
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.part("product")

    def test_apexes_have_separate_hashes_even_with_the_same_basename(self):
        expected = {}
        for name, body, heading in (("system", b"GNU LESSER GENERAL PUBLIC LICENSE", True),
                                    ("vendor", b"GNU LIBRARY\nGENERAL PUBLIC LICENSE", True),
                                    ("system_ext", b"See the GNU Lesser General Public License.", False),
                                    ("product", None, None)):
            path = self.fs / notices.ROOTS[name] / "apex/package.apex"
            path.parent.mkdir()
            with ZipFile(path, "w") as z:
                if body:
                    raw = gzip.compress(body)
                    z.writestr(notices.APEX_NOTICE, raw)
            expected[name] = {f"/{name}/apex/package.apex":
                              {"sha256": hashlib.sha256(raw).hexdigest(), "lgplPhrase": heading} if body else None}
        report = notices.inventory(self.fs, "test")
        self.assertEqual(report, json.loads(json.dumps(report)))
        self.assertEqual(report["identity"], "test")
        for name, value in expected.items():
            self.assertEqual(report["partitions"][name]["apexes"], value)

    def test_uppercase_phrase_does_not_establish_a_heading(self):
        path = self.system / "demo.apex"
        for body, match in ((b"<p>See the GNU LESSER GENERAL PUBLIC LICENSE here.</p>", True),
                            (b"GNU LIBRARY GENERAL PUBLIC LICENSES", False),
                            (b"GNU&nbsp;LESSER GENERAL PUBLIC LICENSE", False)):
            with self.subTest(body=body):
                with ZipFile(path, "w") as z:
                    z.writestr(notices.APEX_NOTICE, gzip.compress(body))
                self.assertIs(notices.apex_notice(path)["lgplPhrase"], match)

    def test_damaged_apex_names_its_partition(self):
        path = put(self.system / "apex/broken.apex", b"broken")
        with self.assertRaisesRegex(ValueError, "notices in system"):
            self.part()
        for data in (b"broken", gzip.compress(b"")):
            with ZipFile(path, "w") as z:
                z.writestr(notices.APEX_NOTICE, data)
            with self.assertRaisesRegex(ValueError, "notices in system"):
                self.part()


if __name__ == "__main__":
    unittest.main()
