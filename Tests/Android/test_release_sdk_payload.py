"""Compare a tiny signed image with its original target files, without Android tools."""

import gzip
import hashlib
from io import BytesIO
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import notices
import sdk_payload

APK = "/product/app/Camera/Camera.apk"
LINK = "/product/app/Camera/lib/arm64/libcamera.so"
TARGET = "/product/lib64/libcamera.so"
JAR = "/system_ext/framework/androidx.window.extensions.jar"
ODEX = "/system_ext/framework/oat/arm64/androidx.window.extensions.odex"
VDEX = "/system_ext/framework/oat/arm64/androidx.window.extensions.vdex"
ABSENT = "/system_ext/priv-app/ThreadNetworkDemoApp/ThreadNetworkDemoApp.apk"
PAYLOAD = {"classes.dex": b"code", "classes2.dex": b"more code", "AndroidManifest.xml": b"manifest",
           "META-INF/services/parser": b"provider", "META-INF/nested/CERT.SF": b"ordinary data",
           "META-INF/other.MF": b"other", "META-INF/CERT.sf": b"lowercase", "assets/CERT.RSA": b"asset"}


def apk(entries, compression=ZIP_STORED):
    data = BytesIO()
    with ZipFile(data, "w", compression) as archive:
        for name, body in entries:
            archive.writestr(name, body)
    return data.getvalue()


def digest(data):
    return hashlib.sha256(data).hexdigest()


class SdkPayloadTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.fs = Path(folder.name) / "fs"
        self.archive = self.fs.parent / "target.zip"
        original = PAYLOAD | {"META-INF/MANIFEST.MF": b"old", "META-INF/CERT.SF": b"old", "META-INF/CERT.RSA": b"old"}
        signed = PAYLOAD | {"META-INF/MANIFEST.MF": b"new", "META-INF/A.EC": b"new", "META-INF/B.DSA": b"new"}
        self.stock = {APK: apk(original.items()), LINK: TARGET.encode(), TARGET: b"library", ABSENT: b"removed",
                      JAR: b"jar", ODEX: b"odex", VDEX: b"vdex"}
        self.links = {LINK}
        for name, data in self.stock.items():
            path = self.path(name)
            path.parent.mkdir(parents=True, exist_ok=True)
            if name == LINK:
                path.symlink_to(TARGET)
            elif name != ABSENT:
                path.write_bytes(data)
        self.path(APK).write_bytes(apk(reversed(signed.items()), ZIP_DEFLATED))
        self.indexes = {}
        for partition, directory in notices.ROOTS.items():
            notice = self.fs / directory / "etc/NOTICE.xml.gz"
            notice.parent.mkdir(parents=True)
            rows = "".join(f'<file-name contentId="{notices.SDK}">{name}</file-name>' for name in self.stock
                           if name.startswith(f"/{partition}/") and name != TARGET)
            data = gzip.compress(f"<licenses>{rows}</licenses>".encode())
            self.indexes[f"/{partition}/etc/NOTICE.xml.gz"] = data
            notice.write_bytes(data)
        self.partitions = notices.inventory(self.fs, "test")["partitions"]
        self.product = self.partitions["product"]["sdkAgreement"]

    def path(self, name):
        return self.fs / name[1:]

    def check(self):
        with ZipFile(self.archive, "w") as archive:
            for name, data in (self.stock | self.indexes).items():
                _, partition, rest = name.split("/", 2)
                entry = ZipInfo(f"{partition.upper()}/{rest}")
                if name in self.links:
                    entry.external_attr = 0o120777 << 16
                archive.writestr(entry, data)
        return sdk_payload.check(self.fs, self.archive, self.partitions)

    def test_signing_reorders_and_recompresses_entries_and_changes_signatures(self):
        report = self.check()
        self.assertEqual(report, json.loads(json.dumps(report)))
        self.assertEqual(set(report["files"]), {APK, JAR, ODEX, VDEX})
        self.assertEqual(report["files"][APK], dict(stockSha256=digest(self.stock[APK]),
                                                    installedSha256=digest(self.path(APK).read_bytes()),
                                                    nonSignatureEntries=len(PAYLOAD)))
        for name in (JAR, ODEX, VDEX):
            expected = digest(self.stock[name])
            self.assertEqual(report["files"][name], dict(stockSha256=expected, installedSha256=expected))
        library = digest(self.stock[TARGET])
        self.assertEqual(report["links"], {LINK: dict(target=TARGET, stockSha256=library, installedSha256=library)})
        self.assertEqual(report["absent"], {ABSENT: dict(stockSha256=digest(self.stock[ABSENT]))})

    def test_every_other_entry_including_dex_and_meta_inf_must_match(self):
        for name in PAYLOAD:
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                self.path(APK).write_bytes(apk((PAYLOAD | {name: b"changed"}).items()))
                self.check()
        renamed = PAYLOAD.copy()
        renamed["other.dex"] = renamed.pop("classes.dex")
        self.path(APK).write_bytes(apk(renamed.items()))
        with self.assertRaisesRegex(ValueError, "missing .*classes.dex.*added .*other.dex"):
            self.check()

    def test_compare_reads_past_the_first_chunk_across_compression_methods(self):
        prefix = b"a" * (1024 * 1024)
        original = apk([("lib/native.so", prefix + b"b")])
        for last in (b"b", b"c"):
            installed = apk([("lib/native.so", prefix + last)], ZIP_DEFLATED)
            if last == b"b":
                self.assertEqual(sdk_payload.compare_apk(original, installed), 1)
            else:
                with self.assertRaisesRegex(ValueError, "lib/native.so"):
                    sdk_payload.compare_apk(original, installed)

    def test_reject_duplicate_entries_even_in_signatures_and_reject_unsafe_names(self):
        for name in ("classes.dex", "META-INF/CERT.SF"):
            with self.subTest(name=name), self.assertWarns(UserWarning):
                data = apk([(name, b"a"), (name, b"b")])
            with patch.dict(self.stock, {APK: data}), self.assertRaisesRegex(ValueError, "duplicate APK entry"):
                self.check()
        for name in ("../classes.dex", "META-INF/../CERT.SF", "/classes.dex", "assets\\file"):
            self.path(APK).write_bytes(apk([(name, b"x")]))
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "unsafe APK entry"):
                self.check()
        self.path(APK).write_bytes(b"broken")
        with self.assertRaisesRegex(ValueError, APK):
            self.check()

    def test_jar_compiled_code_and_jni_library_must_match_byte_for_byte(self):
        for name in (JAR, ODEX, VDEX, TARGET):
            with self.subTest(name=name), patch.dict(self.stock, {name: b"changed"}), self.assertRaisesRegex(
                    ValueError, name):
                self.check()

    def test_stock_must_have_one_copy_of_each_file_with_the_right_type(self):
        for name in self.stock.copy():
            with self.subTest(name=name), patch.dict(self.stock), self.assertRaisesRegex(ValueError, Path(name).name):
                del self.stock[name]
                self.check()
            with self.subTest(name=name), patch.object(self, "links", self.links ^ {name}):
                with self.assertRaisesRegex(ValueError, Path(name).name):
                    self.check()
        self.check()
        with ZipFile(self.archive, "a") as archive, self.assertWarns(UserWarning):
            archive.writestr("PRODUCT" + TARGET.removeprefix("/product"), self.stock[TARGET])
        with self.assertRaisesRegex(ValueError, "libcamera.so.*found 2"):
            sdk_payload.check(self.fs, self.archive, self.partitions)

    def test_compare_link_text_without_normalising_it_or_following_it_on_the_host(self):
        alternate = "/product/lib64/./libcamera.so"
        with patch.dict(self.stock, {LINK: alternate.encode()}), self.assertRaisesRegex(ValueError, LINK):
            self.check()
        path = self.path(LINK)
        path.unlink()
        path.symlink_to(alternate)
        with self.assertRaisesRegex(ValueError, LINK):
            self.check()
        with patch.dict(self.stock, {LINK: alternate.encode()}), self.assertRaisesRegex(ValueError, "unsafe"):
            self.check()
        path.unlink()
        path.write_bytes(TARGET.encode())
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.check()

    def test_reject_missing_or_linked_files_and_linked_parents(self):
        for name in (APK, TARGET):
            path = self.path(name)
            saved = path.rename(path.with_suffix(".saved"))
            with self.assertRaisesRegex(ValueError, "missing installed"):
                self.check()
            path.symlink_to(saved)
            with self.assertRaisesRegex(ValueError, "regular installed"):
                self.check()
            path.unlink()
            saved.rename(path)
        parent = self.path(TARGET).parent
        elsewhere = parent.rename(self.fs / "elsewhere")
        parent.symlink_to(elsewhere, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.check()

    def test_absent_means_no_file_directory_or_dangling_link(self):
        path = self.path(ABSENT)
        path.parent.rmdir()
        self.check()
        path.parent.mkdir()
        path.symlink_to("/missing")
        with self.assertRaisesRegex(ValueError, "ThreadNetworkDemoApp.*absent"):
            self.check()
        path.unlink()
        path.mkdir()
        with self.assertRaisesRegex(ValueError, "ThreadNetworkDemoApp.*absent"):
            self.check()
        self.path(APK).unlink()
        path.rmdir()
        self.partitions = notices.inventory(self.fs, "test")["partitions"]
        with self.assertRaisesRegex(ValueError, "Camera.apk.*absent"):
            self.check()

    def test_path_validation_catches_substitutions_with_the_same_counts(self):
        for name in ("product/app/A/A.apk", "/system_ext/app/A/A.apk", "/product/app/../A.apk",
                     "/product//app/A/A.apk", "/product/app/A/A.bin", "/product/framework/A.jar", LINK):
            with self.subTest(name=name), patch.dict(self.product, files=[name]), self.assertRaisesRegex(
                    ValueError, "unsafe|unexpected|expected"):
                self.check()
        self.product["files"].append(APK)
        with self.assertRaisesRegex(ValueError, "duplicate SDK path"):
            self.check()

    def test_only_the_original_sdk_paths_count_even_when_a_replacement_matches_stock(self):
        other = "/product/app/Other/Other.apk"
        self.path(other).parent.mkdir()
        self.path(other).write_bytes(self.stock[APK])
        self.stock[other] = self.stock[APK]
        self.product["files"] = [other]
        with self.assertRaisesRegex(ValueError, "missing .*Camera.apk.*unexpected .*Other.apk"):
            self.check()
        self.product["files"] = []
        with self.assertRaisesRegex(ValueError, "missing .*Camera.apk"):
            self.check()

    def test_stock_notices_must_be_readable(self):
        name = "/product/etc/NOTICE.xml.gz"
        for broken in (b"not gzip", gzip.compress(b"<licenses>")):
            self.indexes[name] = broken
            with self.assertRaisesRegex(ValueError, name):
                self.check()
        del self.indexes[name]
        with self.assertRaisesRegex(ValueError, "PRODUCT/etc/NOTICE.xml.gz"):
            self.check()


if __name__ == "__main__":
    unittest.main()
