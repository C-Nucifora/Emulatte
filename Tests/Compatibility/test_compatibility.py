"""Unit tests for the compatibility corpus manifest and offline fetcher.

Run with: python3 -B -m unittest discover -s Tests/Compatibility
"""

from __future__ import annotations

import hashlib
import http.server
import io
import json
import os
import re
import socketserver
import stat
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError, URLError
from urllib.parse import urlparse

COMPAT_DIR = Path(__file__).resolve().parent
REPO_ROOT = COMPAT_DIR.parents[1]
MANIFEST_PATH = COMPAT_DIR / "apps.json"
README_PATH = COMPAT_DIR / "README.md"

if str(COMPAT_DIR) not in sys.path:
    sys.path.insert(0, str(COMPAT_DIR))

import fetch  # noqa: E402
import inspect_apk  # noqa: E402


REQUIRED_EXERCISES = {
    "opengl_es",
    "vulkan",
    "heavy_3d_game",
    "2d_game",
    "video_decode",
    "audio_output",
    "low_latency_audio",
    "microphone",
    "camera",
    "location",
    "sensors_tilt",
    "rich_text_editor",
    "webview",
    "full_browser",
    "saf_file_picker",
    "notifications",
    "background_service",
    "multi_window",
    "landscape_only",
    "portrait_only",
    "terminal_emulator",
    "emulator_jit",
    "split_apk",
    "large_assets",
    "network_access",
    "gms_check",
    "gamepad",
    "hardware_keyboard",
    "non_latin_input",
    "share",
    "tablet_layout",
    "documents",
}

MULTI_APP_EXERCISES = {
    "gamepad",
    "hardware_keyboard",
    "non_latin_input",
    "share",
    "tablet_layout",
    "documents",
}

# Open-source licences for app source code (bundled assets or runtimes may carry separate terms).
ALLOWED_LICENSES = {
    "AGPL-3.0-only",
    "AGPL-3.0-or-later",
    "Apache-2.0",
    "BSD-2-Clause",
    "BSD-3-Clause",
    "GPL-2.0-only",
    "GPL-2.0-or-later",
    "GPL-3.0-only",
    "GPL-3.0-or-later",
    "ISC",
    "LGPL-2.1-or-later",
    "LGPL-3.0-only",
    "LGPL-3.0-or-later",
    "MIT",
    "MPL-2.0",
    "Unlicense",
}

DISALLOWED_HOSTS = (
    "play.google.com",
    "apkmirror.com",
    "apkpure.com",
    "uptodown.com",
    "aptoide.com",
)

FIRST_RUN_IDS = {"markor", "cromite", "supertuxkart", "mpv-android", "luanti"}
ID_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
PKG_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
GLES_RE = re.compile(r"^\d+\.\d+$")


class TestAppsManifest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with MANIFEST_PATH.open("r", encoding="utf-8") as handle:
            cls.manifest = json.load(handle)
        cls.apps = cls.manifest["apps"]

    def test_top_level_schema(self):
        self.assertEqual(self.manifest.get("schema_version"), 1)
        self.assertRegex(str(self.manifest.get("verified_date", "")), DATE_RE)
        self.assertIsInstance(self.apps, list)
        self.assertGreaterEqual(len(self.apps), 40)
        self.assertLessEqual(len(self.apps), 150)

    def test_entries_valid_and_unique(self):
        seen_ids = set()
        seen_pkgs = set()
        for entry in self.apps:
            app_id = entry.get("id")
            self.assertIsInstance(app_id, str)
            self.assertRegex(app_id, ID_RE)
            self.assertNotIn(app_id, seen_ids, f"duplicate id: {app_id}")
            seen_ids.add(app_id)

            pkg = entry.get("package_name")
            self.assertIsInstance(pkg, str)
            self.assertRegex(pkg, PKG_RE, f"bad package_name for {app_id}: {pkg}")
            self.assertNotIn(pkg, seen_pkgs, f"duplicate package_name: {pkg}")
            seen_pkgs.add(pkg)

            self.assertIsInstance(entry.get("name"), str)
            self.assertTrue(entry["name"].strip())
            self.assertIsInstance(entry.get("version"), str)
            self.assertTrue(entry["version"].strip())

            url = entry.get("url", "")
            parsed = urlparse(url)
            self.assertEqual(parsed.scheme, "https", f"non-https url for {app_id}")
            self.assertTrue(parsed.netloc, f"missing host for {app_id}")
            host = parsed.netloc.lower()
            for banned in DISALLOWED_HOSTS:
                self.assertNotIn(banned, host, f"disallowed host for {app_id}: {host}")

            self.assertRegex(str(entry.get("sha256", "")), SHA256_RE, f"bad sha256 for {app_id}")
            self.assertIsInstance(entry.get("size"), int)
            self.assertGreater(entry["size"], 0, f"non-positive size for {app_id}")
            self.assertIn(entry.get("hash_source"), ("downloaded", "publisher"))
            self.assertRegex(str(entry.get("verified_date", "")), DATE_RE)

            self.assertIn(entry.get("license"), ALLOWED_LICENSES, f"unexpected license for {app_id}")
            if "asset_or_runtime_terms" in entry:
                terms = entry["asset_or_runtime_terms"]
                self.assertIsInstance(terms, str, f"bad asset_or_runtime_terms for {app_id}")
                self.assertTrue(terms.strip(), f"empty asset_or_runtime_terms for {app_id}")
            self.assertIsInstance(entry.get("min_sdk"), int)
            self.assertGreaterEqual(entry["min_sdk"], 1)
            self.assertLessEqual(entry["min_sdk"], 40)
            self.assertIn(entry.get("native_code"), ("arm64-v8a", "none"))
            self.assertIn(entry.get("format"), ("apk", "apks", "xapk"))

            if "version_code" in entry:
                vc = entry["version_code"]
                self.assertIsInstance(vc, int, f"bad version_code for {app_id}")
                self.assertNotIsInstance(vc, bool, f"bool version_code for {app_id}")
                self.assertGreaterEqual(vc, 1, f"non-positive version_code for {app_id}")

            if "target_sdk" in entry:
                tsdk = entry["target_sdk"]
                self.assertIsInstance(tsdk, int, f"bad target_sdk for {app_id}")
                self.assertNotIsInstance(tsdk, bool, f"bool target_sdk for {app_id}")
                self.assertGreaterEqual(tsdk, 1)
                self.assertLessEqual(tsdk, 40)

            if "abis" in entry:
                abis = entry["abis"]
                self.assertIsInstance(abis, list, f"bad abis for {app_id}")
                for abi in abis:
                    self.assertIsInstance(abi, str)
                    self.assertTrue(abi.strip())
                self.assertEqual(abis, sorted(set(abis)), f"unsorted or duplicate abis for {app_id}")
                if entry["native_code"] == "none":
                    self.assertEqual(abis, [], f"expected empty abis for pure app {app_id}")
                else:
                    self.assertIn("arm64-v8a", abis, f"missing arm64-v8a in abis for {app_id}")

            if "orientation" in entry:
                ori = entry["orientation"]
                self.assertIn(ori, inspect_apk.VALID_ORIENTATIONS, f"bad orientation for {app_id}: {ori}")

            self.assertIn(entry.get("engine"), inspect_apk.VALID_ENGINES, f"bad engine for {app_id}: {entry.get('engine')}")
            if "engine_version" in entry and entry["engine_version"] is not None:
                self.assertIsInstance(entry["engine_version"], str, f"bad engine_version for {app_id}")
                self.assertTrue(entry["engine_version"].strip(), f"empty engine_version for {app_id}")
            self.assertIn(
                entry.get("graphics_api"),
                inspect_apk.VALID_GRAPHICS_APIS,
                f"bad graphics_api for {app_id}: {entry.get('graphics_api')}",
            )

            if "obb" in entry:
                obb = entry["obb"]
                self.assertIsInstance(obb, dict, f"bad obb for {app_id}")
                self.assertIsInstance(obb.get("name"), str, f"bad obb name for {app_id}")
                fetch.validate_obb_name(obb["name"])
                obb_parsed = urlparse(str(obb.get("url", "")))
                self.assertEqual(obb_parsed.scheme, "https", f"non-https obb url for {app_id}")
                self.assertTrue(obb_parsed.netloc, f"missing obb host for {app_id}")
                for banned in DISALLOWED_HOSTS:
                    self.assertNotIn(banned, obb_parsed.netloc.lower(), f"disallowed obb host for {app_id}")
                self.assertIsInstance(obb.get("size"), int, f"bad obb size for {app_id}")
                self.assertNotIsInstance(obb.get("size"), bool, f"bool obb size for {app_id}")
                self.assertGreater(obb["size"], 0, f"non-positive obb size for {app_id}")
                self.assertRegex(str(obb.get("sha256", "")), SHA256_RE, f"bad obb sha256 for {app_id}")

            if "required_features" in entry:
                feats = entry["required_features"]
                self.assertIsInstance(feats, list, f"bad required_features for {app_id}")
                for feat in feats:
                    self.assertIsInstance(feat, str)
                    self.assertTrue(feat.strip())
                self.assertEqual(feats, sorted(set(feats)), f"unsorted or duplicate required_features for {app_id}")

            if "required_feature_versions" in entry:
                fvers = entry["required_feature_versions"]
                self.assertIsInstance(fvers, dict, f"bad required_feature_versions for {app_id}")
                for fname, fver in fvers.items():
                    self.assertIsInstance(fname, str)
                    self.assertIn(fname, entry.get("required_features", []), f"versioned feature {fname} not in required_features on {app_id}")
                    self.assertIsInstance(fver, int, f"bad feature version for {app_id}:{fname}")
                    self.assertNotIsInstance(fver, bool)

            if "required_gles_version" in entry and entry["required_gles_version"] is not None:
                self.assertIsInstance(entry["required_gles_version"], str, f"bad required_gles_version for {app_id}")
                self.assertRegex(entry["required_gles_version"], GLES_RE, f"bad required_gles_version format for {app_id}")

            if "required_gl_textures" in entry:
                textures = entry["required_gl_textures"]
                self.assertIsInstance(textures, list, f"bad required_gl_textures for {app_id}")
                for tex in textures:
                    self.assertIsInstance(tex, str)
                    self.assertTrue(tex.strip())
                self.assertEqual(textures, sorted(set(textures)), f"unsorted or duplicate required_gl_textures for {app_id}")

            if "screen_requirements" in entry:
                screens = entry["screen_requirements"]
                self.assertIsInstance(screens, dict, f"bad screen_requirements for {app_id}")

            for lib_field in ("required_libraries", "required_native_libraries"):
                if lib_field in entry:
                    libs = entry[lib_field]
                    self.assertIsInstance(libs, list, f"bad {lib_field} for {app_id}")
                    for lib in libs:
                        self.assertIsInstance(lib, str)
                        self.assertTrue(lib.strip())
                    self.assertEqual(libs, sorted(set(libs)), f"unsorted or duplicate {lib_field} for {app_id}")

            if "max_sdk" in entry and entry["max_sdk"] is not None:
                msdk = entry["max_sdk"]
                self.assertIsInstance(msdk, int, f"bad max_sdk for {app_id}")
                self.assertNotIsInstance(msdk, bool)
                self.assertGreaterEqual(msdk, entry["min_sdk"], f"max_sdk < min_sdk for {app_id}")

            if "expected_failure" in entry:
                self.assertIsInstance(entry["expected_failure"], str, f"bad expected_failure for {app_id}")
                self.assertTrue(entry["expected_failure"].strip())

            exercises = entry.get("exercises")
            self.assertIsInstance(exercises, list)
            self.assertTrue(exercises, f"empty exercises for {app_id}")
            for tag in exercises:
                self.assertIn(tag, REQUIRED_EXERCISES, f"unknown exercise tag '{tag}' on {app_id}")

            if "orientation" in entry:
                ori = entry["orientation"]
                self.assertEqual(
                    "landscape_only" in exercises,
                    ori in inspect_apk.LANDSCAPE_ORIENTATIONS,
                    f"landscape_only tag disagrees with orientation '{ori}' on {app_id}",
                )
                self.assertEqual(
                    "portrait_only" in exercises,
                    ori in inspect_apk.PORTRAIT_ORIENTATIONS,
                    f"portrait_only tag disagrees with orientation '{ori}' on {app_id}",
                )

            gms = entry.get("gms_check")
            self.assertIsInstance(gms, dict, f"missing gms_check on {app_id}")
            self.assertIsInstance(gms.get("checks_gms"), bool)
            self.assertIsInstance(gms.get("behavior"), str)
            self.assertTrue(gms["behavior"].strip())

            smoke = entry.get("smoke_test")
            self.assertIsInstance(smoke, dict, f"missing smoke_test on {app_id}")
            self.assertIsInstance(smoke.get("activity"), str)
            self.assertTrue(smoke["activity"].strip())
            checks = smoke.get("checks")
            self.assertIsInstance(checks, list)
            self.assertGreaterEqual(len(checks), 1)
            self.assertLessEqual(len(checks), 2)
            for check in checks:
                self.assertIsInstance(check, str)
                self.assertTrue(check.strip())

            is_game = bool({"heavy_3d_game", "2d_game"} & set(exercises))
            if is_game or "first_minute" in entry:
                fm = entry.get("first_minute")
                self.assertIsInstance(fm, dict, f"missing first_minute playtest steps on game {app_id}")
                steps = fm.get("steps")
                self.assertIsInstance(steps, list, f"bad first_minute.steps on {app_id}")
                self.assertTrue(steps, f"empty first_minute.steps on {app_id}")
                for step in steps:
                    self.assertIsInstance(step, str, f"non-string step in first_minute on {app_id}")
                    self.assertTrue(step.strip(), f"blank step in first_minute on {app_id}")
                self.assertIsInstance(fm.get("works"), str, f"bad first_minute.works on {app_id}")
                self.assertTrue(fm["works"].strip(), f"empty first_minute.works on {app_id}")
                self.assertIsInstance(fm.get("source"), str, f"bad first_minute.source on {app_id}")
                self.assertTrue(fm["source"].strip(), f"empty first_minute.source on {app_id}")

    def test_first_run_apps_present(self):
        ids = {entry["id"] for entry in self.apps}
        self.assertTrue(FIRST_RUN_IDS.issubset(ids), f"missing first-run apps: {FIRST_RUN_IDS - ids}")

    def test_required_coverage_complete(self):
        covered = set()
        gms_apps = []
        split_formats = []
        for entry in self.apps:
            covered.update(entry["exercises"])
            if entry["gms_check"]["checks_gms"]:
                gms_apps.append(entry["id"])
            if entry["format"] in ("apks", "xapk"):
                split_formats.append(entry["id"])

        missing = REQUIRED_EXERCISES - covered
        self.assertFalse(missing, f"uncovered exercise areas: {sorted(missing)}")
        for tag in sorted(MULTI_APP_EXERCISES):
            count = sum(1 for entry in self.apps if tag in entry["exercises"])
            self.assertGreaterEqual(count, 2, f"expected at least 2 apps tagged '{tag}', found {count}")
        self.assertGreaterEqual(len(gms_apps), 3, "expected at least 3 apps that check for GMS")
        self.assertTrue(split_formats, "expected at least one apks or xapk split bundle")

    def test_readme_counts_and_entries_match_manifest(self):
        readme = README_PATH.read_text(encoding="utf-8")
        match = re.search(
            r"a pinned set of (\d+) open-source Android apps and games \((\d+\.\d+) GiB total",
            readme,
        )
        self.assertIsNotNone(match, "README.md is missing the stated app count and total size")
        assert match is not None
        stated_count = int(match.group(1))
        stated_gib = match.group(2)
        actual_count = len(self.apps)
        total_bytes = sum(
            entry["size"] + (entry["obb"]["size"] if "obb" in entry else 0)
            for entry in self.apps
        )
        actual_gib = f"{total_bytes / (1024 ** 3):.2f}"
        self.assertEqual(
            stated_count,
            actual_count,
            f"README.md states {stated_count} apps, but apps.json has {actual_count}",
        )
        self.assertEqual(
            stated_gib,
            actual_gib,
            f"README.md states {stated_gib} GiB total, but apps.json sums to {actual_gib} GiB",
        )

        engine_marker = "## Coverage by engine"
        self.assertIn(engine_marker, readme, "README.md is missing the Coverage by engine section")
        eng_start = readme.index(engine_marker) + len(engine_marker)
        next_heading = re.search(r"^## ", readme[eng_start:], re.MULTILINE)
        eng_section = readme[eng_start : eng_start + next_heading.start()] if next_heading else readme[eng_start:]
        readme_engine_rows = re.findall(r"^\| `([a-z0-9-]+)` \| (\d+) \|", eng_section, re.MULTILINE)
        self.assertEqual(
            len(readme_engine_rows),
            len({name for name, _ in readme_engine_rows}),
            "duplicate engine names in README.md Coverage by engine table",
        )
        readme_engines = {name: int(cnt) for name, cnt in readme_engine_rows}
        actual_engines = inspect_apk.summarize_engines(self.manifest)["counts"]
        self.assertEqual(
            readme_engines,
            actual_engines,
            f"README.md engine counts differ from apps.json: readme={readme_engines}, actual={actual_engines}",
        )

        marker = "## Corpus entries"
        self.assertIn(marker, readme)
        corpus_section = readme[readme.index(marker) :]
        table_rows = re.findall(
            r"^\| `([a-z0-9-]+)` \| [^|]+ \| `[^`]+` \| `[^`]+` \| ([^|]+) \|",
            corpus_section,
            re.MULTILINE,
        )
        table_ids = [row_id for row_id, _ in table_rows]
        self.assertEqual(len(table_ids), len(set(table_ids)), "duplicate IDs in README.md corpus tables")
        manifest_ids = {entry["id"] for entry in self.apps}
        self.assertEqual(
            set(table_ids),
            manifest_ids,
            f"README.md corpus tables differ from apps.json: "
            f"missing={sorted(manifest_ids - set(table_ids))}, extra={sorted(set(table_ids) - manifest_ids)}",
        )
        readme_licenses = {row_id: lic.strip() for row_id, lic in table_rows}
        manifest_licenses = {entry["id"]: entry["license"] for entry in self.apps}
        self.assertEqual(
            readme_licenses,
            manifest_licenses,
            "README.md corpus table licences differ from apps.json",
        )


class _FixtureHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class TestFetcherOffline(unittest.TestCase):
    def setUp(self):
        self.files = {
            "/good.apk": b"PK\x03\x04" + b"emulatte-test-payload-" * 512,
            "/good.obb": b"OBB-expansion-payload-" * 400,
            "/resume.apk": bytes(range(256)) * 64,
            "/reject-range.apk": b"full-file-only",
            "/no-range.apk": b"no-range-support-" * 300,
            "/corrupt.apk": b"this-does-not-match-the-manifest",
            "/corrupt.obb": b"bad-obb-payload",
        }
        self.requests_log = []
        self.ignore_range_paths = {"/no-range.apk"}

        files = self.files
        requests_log = self.requests_log
        ignore_range_paths = self.ignore_range_paths

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                requests_log.append((self.path, self.headers.get("Range")))
                if self.path not in files:
                    self.send_response(404)
                    self.end_headers()
                    return
                payload = files[self.path]
                range_hdr = self.headers.get("Range")
                if range_hdr and self.path not in ignore_range_paths and range_hdr.startswith("bytes="):
                    spec = range_hdr[len("bytes="):].split("-", 1)
                    start = int(spec[0]) if spec[0] else 0
                    end = int(spec[1]) if len(spec) > 1 and spec[1] else len(payload) - 1
                    if self.path == "/reject-range.apk" or start >= len(payload) or start > end:
                        self.send_response(416)
                        self.send_header("Content-Range", f"bytes */{len(payload)}")
                        self.end_headers()
                        return
                    chunk = payload[start : end + 1]
                    self.send_response(206)
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(payload)}")
                    self.send_header("Content-Length", str(len(chunk)))
                    self.end_headers()
                    self.wfile.write(chunk)
                    return

                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, fmt, *args):
                pass

        self.server = _FixtureHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.tmpdir = tempfile.TemporaryDirectory()
        # macOS keeps temporary folders behind the /var symlink; the fetcher returns resolved paths.
        self.cache_dir = Path(self.tmpdir.name).resolve() / "cache"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.tmpdir.cleanup()

    def _entry(
        self,
        app_id,
        path,
        payload,
        fmt="apk",
        sha_override=None,
        size_override=None,
        exercises=None,
        obb=None,
    ):
        entry = {
            "id": app_id,
            "name": app_id,
            "package_name": f"org.example.{app_id.replace('-', '_')}",
            "version": "1.0",
            "url": f"http://127.0.0.1:{self.port}{path}",
            "sha256": sha_override or hashlib.sha256(payload).hexdigest(),
            "size": size_override if size_override is not None else len(payload),
            "format": fmt,
            "exercises": exercises or ["opengl_es"],
        }
        if obb is not None:
            entry["obb"] = obb
        return entry

    def test_download_and_reuse_cached_file(self):
        payload = self.files["/good.apk"]
        entry = self._entry("good-app", "/good.apk", payload)
        dest = fetch.fetch_app(entry, self.cache_dir)
        self.assertEqual(dest, self.cache_dir / "good-app.apk")
        self.assertEqual(dest.read_bytes(), payload)
        self.assertFalse((self.cache_dir / "good-app.apk.part").exists())
        mode = stat.S_IMODE(dest.stat().st_mode)
        self.assertEqual(mode & 0o111, 0, "downloaded package must not be executable")
        self.assertEqual(len(self.requests_log), 1)

        # Second call reuses the verified file without making a new request
        dest2 = fetch.fetch_app(entry, self.cache_dir)
        self.assertEqual(dest2, dest)
        self.assertEqual(len(self.requests_log), 1)

    def test_refuses_hash_mismatch(self):
        payload = self.files["/corrupt.apk"]
        entry = self._entry("bad-hash", "/corrupt.apk", payload, sha_override="0" * 64)
        with self.assertRaises(fetch.VerificationError):
            fetch.fetch_app(entry, self.cache_dir)
        self.assertFalse((self.cache_dir / "bad-hash.apk").exists())
        self.assertFalse((self.cache_dir / "bad-hash.apk.part").exists())

    def test_refuses_size_mismatch(self):
        payload = self.files["/good.apk"]
        entry = self._entry("bad-size", "/good.apk", payload, size_override=len(payload) + 17)
        with self.assertRaises(fetch.VerificationError):
            fetch.fetch_app(entry, self.cache_dir)
        self.assertFalse((self.cache_dir / "bad-size.apk").exists())
        self.assertFalse((self.cache_dir / "bad-size.apk.part").exists())

    def test_refuses_corrupt_cached_file(self):
        payload = self.files["/good.apk"]
        entry = self._entry("tampered", "/good.apk", payload)
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        (self.cache_dir / "tampered.apk").write_bytes(b"corrupted" + payload[9:])
        with self.assertRaises(fetch.VerificationError):
            fetch.fetch_app(entry, self.cache_dir)

    def test_resumes_partial_download(self):
        payload = self.files["/resume.apk"]
        entry = self._entry("resume-app", "/resume.apk", payload)
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        partial_len = 4096
        (self.cache_dir / "resume-app.apk.part").write_bytes(payload[:partial_len])

        dest = fetch.fetch_app(entry, self.cache_dir)
        self.assertEqual(dest.read_bytes(), payload)
        self.assertEqual(self.requests_log, [("/resume.apk", f"bytes={partial_len}-")])

    def test_resume_falls_back_on_200_ok(self):
        payload = self.files["/no-range.apk"]
        entry = self._entry("no-range", "/no-range.apk", payload)
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        (self.cache_dir / "no-range.apk.part").write_bytes(payload[:512])

        dest = fetch.fetch_app(entry, self.cache_dir)
        self.assertEqual(dest.read_bytes(), payload)
        self.assertEqual(self.requests_log, [("/no-range.apk", "bytes=512-")])

    def test_retries_a_rejected_range_from_the_start(self):
        payload = self.files["/reject-range.apk"]
        entry = self._entry("retry", "/reject-range.apk", payload)
        self.cache_dir.mkdir()
        (self.cache_dir / "retry.apk.part").write_bytes(b"old")
        dest = fetch.fetch_app(entry, self.cache_dir)
        self.assertEqual(dest.read_bytes(), payload)
        self.assertEqual(self.requests_log, [("/reject-range.apk", "bytes=3-"), ("/reject-range.apk", None)])

    def test_failed_range_retry_closes_responses_and_reports_the_error(self):
        entry = self._entry("retry", "/resume.apk", self.files["/resume.apk"])
        self.cache_dir.mkdir()
        part = self.cache_dir / "retry.apk.part"
        for error, message in (
            (HTTPError(entry["url"], 416, "Range", {}, io.BytesIO()), "HTTP 416"),
            (URLError("offline"), "Network error.*offline"),
        ):
            with self.subTest(error=message):
                part.write_bytes(b"old")
                rejected = HTTPError(entry["url"], 416, "Range", {}, io.BytesIO())
                with patch("urllib.request.urlopen", side_effect=[rejected, error]) as opened:
                    with self.assertRaisesRegex(fetch.FetchError, message) as failed:
                        fetch.fetch_app(entry, self.cache_dir)
                self.assertEqual(opened.call_count, 2)
                self.assertIs(failed.exception.__cause__, error)
                self.assertTrue(rejected.closed)
                if isinstance(error, HTTPError):
                    self.assertTrue(error.closed)
                self.assertFalse(part.exists())

    def test_refuses_cache_inside_repository(self):
        entry = self._entry("good-app", "/good.apk", self.files["/good.apk"])
        for bad_dir in (REPO_ROOT, REPO_ROOT / "Tests" / "Compatibility" / "cache"):
            with self.assertRaises(fetch.CacheLocationError):
                fetch.fetch_app(entry, bad_dir)
        self.assertFalse((REPO_ROOT / "Tests" / "Compatibility" / "cache").exists())

    def test_select_apps_and_cli(self):
        manifest = {
            "schema_version": 1,
            "apps": [
                self._entry("a", "/good.apk", self.files["/good.apk"], exercises=["vulkan"]),
                self._entry("b", "/resume.apk", self.files["/resume.apk"], exercises=["camera"]),
            ],
        }
        self.assertEqual([e["id"] for e in fetch.select_apps(manifest, ids=["b"])], ["b"])
        self.assertEqual([e["id"] for e in fetch.select_apps(manifest, exercises=["vulkan"])], ["a"])
        self.assertEqual([e["id"] for e in fetch.select_apps(manifest, select_all=True)], ["a", "b"])
        with self.assertRaises(fetch.FetchError):
            fetch.select_apps(manifest, ids=["missing"])

        manifest_file = Path(self.tmpdir.name) / "apps.json"
        manifest_file.write_text(json.dumps(manifest), encoding="utf-8")
        rc = fetch.main(["--manifest", str(manifest_file), "--cache-dir", str(self.cache_dir), "--apps", "a"])
        self.assertEqual(rc, 0)
        self.assertTrue((self.cache_dir / "a.apk").exists())

        rc_bad = fetch.main(["--manifest", str(manifest_file), "--cache-dir", str(REPO_ROOT / "bad-cache"), "--apps", "a"])
        self.assertEqual(rc_bad, 1)

    def test_download_and_reuse_app_with_obb(self):
        apk_payload = self.files["/good.apk"]
        obb_payload = self.files["/good.obb"]
        obb_name = "main.9.org.example.obb_app.obb"
        entry = self._entry(
            "obb-app",
            "/good.apk",
            apk_payload,
            obb={
                "name": obb_name,
                "url": f"http://127.0.0.1:{self.port}/good.obb",
                "size": len(obb_payload),
                "sha256": hashlib.sha256(obb_payload).hexdigest(),
            },
        )
        dest = fetch.fetch_app(entry, self.cache_dir)
        obb_dest = self.cache_dir / obb_name
        self.assertEqual(dest, self.cache_dir / "obb-app.apk")
        self.assertEqual(dest.read_bytes(), apk_payload)
        self.assertTrue(obb_dest.exists())
        self.assertEqual(obb_dest.read_bytes(), obb_payload)
        self.assertEqual(stat.S_IMODE(obb_dest.stat().st_mode) & 0o111, 0)
        self.assertEqual(len(self.requests_log), 2)

        # Second call reuses both verified files with no new HTTP requests.
        fetch.fetch_app(entry, self.cache_dir)
        self.assertEqual(len(self.requests_log), 2)

    def test_refuses_missing_corrupt_or_tampered_obb(self):
        apk_payload = self.files["/good.apk"]
        obb_payload = self.files["/corrupt.obb"]
        obb_name = "main.1.org.example.bad_obb.obb"

        # Hash mismatch on OBB fails and cleans up the partial file.
        bad_hash = self._entry(
            "bad-obb-hash",
            "/good.apk",
            apk_payload,
            obb={
                "name": obb_name,
                "url": f"http://127.0.0.1:{self.port}/corrupt.obb",
                "size": len(obb_payload),
                "sha256": "0" * 64,
            },
        )
        with self.assertRaises(fetch.VerificationError):
            fetch.fetch_app(bad_hash, self.cache_dir)
        self.assertFalse((self.cache_dir / obb_name).exists())
        self.assertFalse((self.cache_dir / f"{obb_name}.part").exists())

        # Missing upstream OBB (HTTP 404) fails instead of succeeding with only the APK.
        missing_obb = self._entry(
            "missing-obb",
            "/good.apk",
            apk_payload,
            obb={
                "name": "main.1.org.example.missing.obb",
                "url": f"http://127.0.0.1:{self.port}/does-not-exist.obb",
                "size": 128,
                "sha256": "1" * 64,
            },
        )
        with self.assertRaisesRegex(fetch.FetchError, "HTTP 404") as failed:
            fetch.fetch_app(missing_obb, self.cache_dir)
        self.assertTrue(failed.exception.__cause__.closed)

        # Tampered cached OBB fails verification even when the APK is intact.
        good_obb = self.files["/good.obb"]
        tampered = self._entry(
            "tampered-obb",
            "/good.apk",
            apk_payload,
            obb={
                "name": "main.2.org.example.tampered.obb",
                "url": f"http://127.0.0.1:{self.port}/good.obb",
                "size": len(good_obb),
                "sha256": hashlib.sha256(good_obb).hexdigest(),
            },
        )
        fetch.fetch_app(tampered, self.cache_dir)
        (self.cache_dir / "main.2.org.example.tampered.obb").write_bytes(b"X" * len(good_obb))
        with self.assertRaises(fetch.VerificationError):
            fetch.fetch_app(tampered, self.cache_dir)

        # Unsafe OBB filenames (traversal, control chars/newline, lone surrogate) are rejected.
        for bad_name in ("../escape.obb", "main.1.pkg\n.obb", "main.1.pkg\r.obb", "main.1.pkg\x7f.obb", "\ud800.obb"):
            with self.subTest(bad_name=bad_name):
                with self.assertRaises(fetch.FetchError):
                    fetch.validate_obb_name(bad_name)

    def test_missing_or_invalid_size_raises_fetch_error_cleanly(self):
        base = self._entry("nosize", "/good.apk", self.files["/good.apk"])
        for bad_size in (None, False, True, 0, -5, "123"):
            entry = dict(base, size=bad_size)
            with self.subTest(bad_size=bad_size):
                with self.assertRaises(fetch.FetchError):
                    fetch.fetch_app(entry, self.cache_dir)

        missing = dict(base)
        del missing["size"]
        with self.assertRaises(fetch.FetchError):
            fetch.fetch_app(missing, self.cache_dir)

        manifest_file = Path(self.tmpdir.name) / "missing_size.json"
        manifest_file.write_text(json.dumps({"schema_version": 1, "apps": [missing]}), encoding="utf-8")
        self.assertEqual(fetch.main(["--manifest", str(manifest_file), "--list"]), 1)

        obb_missing_size = self._entry(
            "obb-nosize",
            "/good.apk",
            self.files["/good.apk"],
            obb={
                "name": "main.1.org.example.obb_nosize.obb",
                "url": f"http://127.0.0.1:{self.port}/good.obb",
                "sha256": hashlib.sha256(self.files["/good.obb"]).hexdigest(),
            },
        )
        with self.assertRaises(fetch.FetchError):
            fetch.fetch_app(obb_missing_size, self.cache_dir)

    def test_stops_a_download_that_passes_its_declared_size(self):
        payload = self.files["/good.apk"]
        entry = self._entry("over", "/good.apk", payload, size_override=10)
        with self.assertRaisesRegex(fetch.FetchError, "more than the declared 10 bytes"):
            fetch.fetch_app(entry, self.cache_dir)
        self.assertEqual(list(self.cache_dir.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
