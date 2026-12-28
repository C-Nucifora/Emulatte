"""Small offline fixtures for the Android CI inventory and its SDK metadata."""

import hashlib
from io import BytesIO
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import sdk_inputs as sdk


def file(key, name):
    return {"SPDXID": key, "fileName": name, "licenseConcluded": "NOASSERTION",
            "checksums": [{"algorithm": "SHA1", "checksumValue": sdk.EMPTY_SHA1}]}


def link(start, end, kind="STATIC_LINK"):
    return {"spdxElementId": start, "relatedSpdxElement": end, "relationshipType": kind}


def inventory():
    return {
        "packages": [{"SPDXID": "SPDXRef-PRODUCT", "hasFiles": ["one", "two"]}],
        "files": [
            file("one", "/product/app/One.apk"), file("two", "/system/lib/Two.jar"),
            file("middle", "builder/Intermediate.jar"),
            file("used", "prebuilts/sdk/current/lib/example/android_common/combined/example.jar"),
            file("import", "prebuilts/sdk/current/lib/example-nodeps/android_common/aar/example-nodeps.jar"),
            file("unused", "prebuilts/sdk/current/other/unused.jar"),
        ],
        "relationships": [
            link("one", "middle"), link("middle", "used"), link("used", "middle"),
            link("two", "used"), link("used", "import"), link("one", "unused", "DYNAMIC_LINK"),
        ],
    }


BLUEPRINT = b"""android_library {
    name: "example",
    static_libs: [
        "example-nodeps",
    ],
}

android_library_import {
    name: "example-nodeps",
    aars: ["org/sample/library/1.0/library-1.0.aar"],
}
"""
POM = b"""<project xmlns="http://maven.apache.org/POM/4.0.0">
  <groupId>org.sample</groupId><artifactId>library</artifactId><version>1.0</version>
  <licenses><license><name>Example</name><url>https://example.org/</url></license></licenses>
</project>"""


class SDKTraceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.doc = inventory()
        self.bp = self.root / "current/lib/Android.bp"
        self.pom = self.bp.parent / "org/sample/library/1.0/library-1.0.pom"
        self.pom.parent.mkdir(parents=True)
        self.bp.write_bytes(BLUEPRINT)
        self.pom.write_bytes(POM)
        manifest = "".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(self.root)}\n"
                           for p in (self.bp, self.pom))
        self.metadata = hashlib.sha256(manifest.encode()).hexdigest()

    def trace(self, archives=False):
        data = json.dumps(self.doc).encode()
        with patch.object(sdk, "SBOM", hashlib.sha256(data).hexdigest()), patch.object(sdk, "METADATA", self.metadata):
            return sdk.trace(data, self.root, archives)["modules"]

    def test_follows_only_product_static_links_and_groups_the_wrapper_with_its_import(self):
        self.doc["files"][3]["checksums"][0]["checksumValue"] = "a" * 40
        item, = self.trace()
        self.assertEqual(item["module"], "example")
        self.assertEqual(item["paths"], ["/product/app/One.apk", "/system/lib/Two.jar"])
        self.assertEqual(len(item["inputs"]), 2)
        self.assertEqual(item["coordinate"], "org.sample:library:1.0")
        self.assertEqual(item["licenses"], [{"name": "Example", "url": "https://example.org/"}])
        self.assertEqual({f["spdxLicense"] for f in item["inputs"]}, {"NOASSERTION"})
        self.assertEqual({f["sha1"] for f in item["inputs"]}, {None, "a" * 40})
        self.assertNotIn("credits", item)

    def test_matches_credits_to_their_archive_and_nested_jar(self):
        jar = BytesIO()
        with ZipFile(jar, "w") as nested:
            nested.writestr("META-INF/NOTICE.txt", b"nested")
            nested.writestr("org/example/License.class", b"bytecode")
        path = self.pom.with_suffix(".aar")
        with ZipFile(path, "w") as aar:
            aar.writestr("META-INF/LICENSE", b"archive")
            aar.writestr("lint.jar", jar.getvalue())
        h = hashlib.sha256(path.read_bytes()).hexdigest()
        with patch.object(sdk, "ARCHIVES", sdk.inventory_hash({str(path.relative_to(self.root)): h})):
            item, = self.trace(archives=True)
        self.assertEqual(item["sha256"], h)
        self.assertEqual(item["credits"], [
            {"entry": "META-INF/LICENSE", "sha256": hashlib.sha256(b"archive").hexdigest()},
            {"entry": "lint.jar!META-INF/NOTICE.txt", "sha256": hashlib.sha256(b"nested").hexdigest()},
        ])

    def test_rejects_changed_archives_before_opening_them(self):
        self.pom.with_suffix(".aar").write_bytes(b"invalid archive")
        with self.assertRaisesRegex(ValueError, "archives differ"):
            self.trace(archives=True)

    def test_distinguishes_no_matching_credits_from_a_skipped_archive(self):
        jar = BytesIO()
        with ZipFile(jar, "w") as target:
            target.writestr("org/example/Main.class", b"bytecode")
        self.assertEqual(list(sdk.credits(jar.getvalue())), [])

    def test_shared_id_is_an_error_anywhere_on_a_path_to_the_sdk(self):
        self.doc["files"].append(file("unused", "unrelated.jar"))
        self.assertEqual(len(self.trace()), 1)
        self.doc["files"].append(file("middle", "other.jar"))
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.trace()

    def test_missing_relationship_target_is_an_error(self):
        self.doc["relationships"].append(link("middle", "missing"))
        with self.assertRaisesRegex(ValueError, "missing file"):
            self.trace()

    def test_checks_both_the_inventory_and_the_exact_local_files(self):
        with self.assertRaisesRegex(ValueError, "17174557"):
            sdk.trace(b"{}", self.root)
        self.pom.write_bytes(POM.replace(b"Example", b"Changed"))
        with self.assertRaisesRegex(ValueError, "metadata differs"):
            self.trace()
        self.pom.unlink()
        with self.assertRaises(FileNotFoundError):
            self.trace()

    def test_cannot_substitute_a_file_outside_the_sdk(self):
        self.pom.unlink()
        self.pom.symlink_to(self.bp)
        with self.assertRaisesRegex(ValueError, "regular SDK"):
            self.trace()

    def test_wrapper_has_to_name_the_actual_import(self):
        self.bp.write_bytes(BLUEPRINT.replace(b'"example-nodeps"', b'"other"', 1))
        with self.assertRaisesRegex(ValueError, "missing import"):
            self.trace()
        self.bp.write_bytes(BLUEPRINT * 2)
        with self.assertRaisesRegex(ValueError, "duplicate"):
            self.trace()

    def test_legacy_group_requires_a_wrapper_instead_of_an_invented_coordinate(self):
        name = "androidx.legacy_legacy-support-v4"
        modules = {name: ("android_library", '    static_libs: ["another"],')}
        self.assertIsNone(sdk.archive(modules, name))
        modules[name] = ("android_library", '    srcs: ["file.java"],')
        with self.assertRaisesRegex(ValueError, "wrapper"):
            sdk.archive(modules, name)

    def test_coordinate_must_match_the_archive_and_include_license_details(self):
        self.pom.write_bytes(POM.replace(b"1.0", b"2.0"))
        with self.assertRaisesRegex(ValueError, "coordinates disagree"):
            self.trace()
        self.pom.write_bytes(POM.replace(b"<name>Example</name>", b""))
        with self.assertRaisesRegex(ValueError, "missing licence"):
            self.trace()


if __name__ == "__main__":
    unittest.main()
