"""Check the standalone composer build offline. No Android downloads or toolchains needed."""

import base64
import contextlib
import gzip
import hashlib
import io
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[2]
IMAGE = ROOT / "Android/Image"
TOOL = IMAGE / "composer"
sys.path.insert(0, str(TOOL))
import apex
import blueprint
import build
import elf
import inputs
import soong


GNU_TAR = "GNU tar" in subprocess.run(["tar", "--version"], capture_output=True, text=True).stdout


def tree_pin(files):
    """The two git tree IDs of a flat directory of {name: bytes}, computed apart from the tool."""
    pin = []
    for new in (hashlib.sha1, hashlib.sha256):
        body = b"".join(b"100644 " + name.encode() + b"\0" + new(b"blob %d\0" % len(data) + data).digest()
                        for name, data in sorted(files.items()))
        pin.append(new(b"tree %d\0" % len(body) + body).hexdigest())
    return tuple(pin)


class Scratch(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = Path(directory.name).resolve()

    def write(self, name, text):
        path = self.work / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path


class Pins(Scratch):
    def test_pins_cover_the_documented_revisions(self):
        pins = inputs.load()
        readme = (IMAGE / "README.md").read_text()
        for project, tree in (("device/generic/goldfish", "device/generic/goldfish"),
                              ("platform/build/soong", "build/soong")):
            commit = re.search(rf"`{project}` \| `([0-9a-f]{{40}})`", readme)[1]
            self.assertIn(f"/{project}/+archive/{commit}.tar.gz", pins["trees"][tree][-1])
        self.assertIn("prebuilts/clang/host/linux-x86/clang-r596125", pins["trees"])
        self.assertIn("prebuilts/rust-toolchain/linux-x86/1.96.0", pins["trees"])
        self.assertEqual(set(pins["stock"]), {"apex", "service"})
        # Tools come from the pinned prebuilts. The SDK's aidl generates other headers.
        self.assertIn(f"{soong.TOOLS}/aidl", pins["files"])
        for name in pins["trees"]:
            self.assertFalse(name.startswith("device/") and name != build.GOLDFISH)

    def test_no_keys_or_binaries_in_the_checkout(self):
        tracked = {p.suffix for p in TOOL.iterdir() if p.is_file()}
        self.assertLessEqual(tracked, {".py", ".ini", ".md", ".bp"})

    def test_expected_results_are_for_the_patches_in_the_checkout(self):
        payload = json.loads((IMAGE / "remix/payload.json").read_text())
        default = [ROOT / path for path in payload["composer"]["patches"]]
        self.assertEqual(default, build.arguments([str(ROOT.parent), "--stock-apex", "a", "--otatools", "b"]).patches)
        expected = {build.patch_set(patches) for patches in (default, [*default, IMAGE / "goldfish-external-display.patch"])}
        self.assertEqual(
            set(inputs.load()["patched"]), expected,
            "a composer patch changed. Build it from an empty base and patched folder with --unpinned, then update "
            "[patched] in Android/Image/composer/inputs.ini. The composer README has the steps")

    def test_composer_patches_mark_every_changed_file(self):
        # The optional display patch applies after the default patch. A file
        # touched by both should carry just one notice.
        changed = set()
        marked = []
        for name in ("goldfish-hwc3.patch", "goldfish-external-display.patch"):
            files = re.split(r"^\+\+\+ b/", (IMAGE / name).read_text(), flags=re.M)[1:]
            self.assertTrue(files, name)
            for file in files:
                path, diff = file.split("\n", 1)
                changed.add(path)
                marked.extend(path for line in diff.splitlines()
                              if line.startswith("+// Modified by Emulatte "))
            self.assertCountEqual(marked, changed)

    def test_malformed_pins(self):
        text = (TOOL / "inputs.ini").read_text()
        goldfish = re.search(r"^device/generic/goldfish = (\w+) (\w+) (\S+)$", text, re.M)
        patched = re.search(r"^(\w+) = (\w+) (\w+)$", text, re.M)
        for old, new in ((goldfish[1], goldfish[1][:-1]), ("https://", "http://"),
                         ("android.googlesource.com", "example.org"), ("[files]", "[other]"),
                         ("bin/aidl =", "bin/other ="), ("apex =", "image ="),
                         (goldfish[0], goldfish[0] + f"\ndevice/generic/goldfish/hals = {goldfish[1]} {goldfish[2]} {goldfish[3]}"),
                         (f"{goldfish[1]} {goldfish[2]}", goldfish[1]), ("[patched]", "[expected]"),
                         (patched[0], f"{patched[1]} = {patched[2]}"), (patched[0], f"x{patched[0]}"),
                         (goldfish[0], goldfish[0].replace("device/generic/goldfish", "device/../goldfish"))):
            self.assertIn(old, text)
            with self.subTest(new=new), self.assertRaises(ValueError):
                inputs.load(self.write("pins", text.replace(old, new)))

    def test_tree_id_is_the_git_tree(self):
        tree = self.work / "tree"
        self.write("tree/a.txt", "text\n")
        self.write("tree/dir/tool", "#!/bin/sh\n").chmod(0o755)
        self.write("tree/dir-x/b", "sorts after dir/ but before dir0\n")
        self.write("tree/dir0", "")
        (tree / "empty").mkdir()
        (tree / "link").symlink_to("dir/tool")
        environment = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
        expected = []
        for form in ("sha1", "sha256"):
            for command in (["init", "-q", f"--object-format={form}"], ["add", "-A"]):
                subprocess.run(["git", *command], cwd=tree, check=True, env=environment)
            expected.append(subprocess.check_output(["git", "write-tree"], cwd=tree, text=True, env=environment).strip())
            shutil.rmtree(tree / ".git")
        self.assertEqual([digest.hex() for digest in inputs.tree_ids(tree)], expected)
        self.assertIsNone(inputs.tree_ids(tree / "empty"))

    def archive(self, url, output, budget):
        with tarfile.open(output, "w:gz") as tar:
            for name, data in (("src/main.c", b"int main;\n"), ("Android.bp", b"")):
                info = tarfile.TarInfo(name)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))

    def test_tree_is_installed_only_when_its_hash_matches(self):
        root = self.work / "cache"
        good = []
        for new in (hashlib.sha1, hashlib.sha256):
            blob = [new(b"blob %d\0" % len(d) + d).digest() for d in (b"", b"int main;\n")]
            src = b"100644 main.c\0" + blob[1]
            src = new(b"tree %d\0" % len(src) + src).digest()
            body = b"100644 Android.bp\0" + blob[0] + b"40000 src\0" + src
            good.append(new(b"tree %d\0" % len(body) + body).hexdigest())
        with patch("inputs.download", side_effect=self.archive) as download, \
                contextlib.redirect_stdout(io.StringIO()):
            # Both IDs have to match. Finding one more tree for a SHA-1 is no longer enough.
            for pin in (("0" * 40, good[1]), (good[0], "0" * 64)):
                with self.subTest(pin=pin), self.assertRaisesRegex(ValueError, "git tree mismatch"):
                    inputs.fetch_tree(root, "external/demo", *pin, inputs.HOST + "demo")
                self.assertFalse((root / "external/demo").exists())
            inputs.fetch_tree(root, "external/demo", *good, inputs.HOST + "demo")
            inputs.fetch_tree(root, "external/demo", *good, inputs.HOST + "demo")
            self.assertEqual(download.call_count, 3)
        self.assertEqual((root / "external/demo/src/main.c").read_bytes(), b"int main;\n")
        self.assertEqual(list((root / ".tmp").iterdir()), [])

    def test_bad_cached_input_is_never_replaced(self):
        root = self.work / "cache"
        self.write("cache/external/demo/file", "changed")
        self.write("cache/bin/tool", "changed")
        with patch("inputs.download") as download:
            with self.assertRaisesRegex(ValueError, "git tree mismatch"):
                inputs.fetch_tree(root, "external/demo", "0" * 40, "0" * 64, inputs.HOST + "demo")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                inputs.fetch_file(root, "bin/tool", "0" * 64, inputs.HOST + "tool")
        download.assert_not_called()
        self.assertEqual((root / "external/demo/file").read_text(), "changed")

    def test_fetch_checks_cached_inputs_and_clears_stale_downloads(self):
        root = self.work / "cache"
        self.write("cache/.tmp/killed/archive.tar.gz", "partial")
        self.write("cache/bin/tool", "tool")
        self.write("cache/external/demo/a.c", "")
        pins = {"trees": {"external/demo": (*tree_pin({"a.c": b""}), "")},
                "files": {"bin/tool": (hashlib.sha256(b"tool").hexdigest(), "")}}
        with patch("inputs.download") as download:
            inputs.fetch(root, pins)
            self.assertFalse((root / ".tmp").exists())
            self.write("cache/external/demo/a.c", "edited")
            with self.assertRaisesRegex(ValueError, "git tree mismatch"):
                inputs.fetch(root, pins)
        download.assert_not_called()

    def test_unpinned_neighbours_are_refused(self):
        root = self.work / "cache"
        self.write("cache/external/demo/a.c", "")
        self.write("cache/prebuilts/bin/tool", "tool")
        pins = {"trees": {"external/demo": (*tree_pin({"a.c": b""}), "")},
                "files": {"prebuilts/bin/tool": (hashlib.sha256(b"tool").hexdigest(), "")}}
        inputs.fetch(root, pins)
        # A second module of the same name, a library beside a tool, a new top folder.
        for name in ("external/aaa/Android.bp", "prebuilts/bin/libc++.so", "vendor/file"):
            planted = self.write(f"cache/{name}", "")
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "unpinned entry"):
                inputs.fetch(root, pins)
            planted.unlink()
            if planted.parent.name in ("aaa", "vendor"):
                planted.parent.rmdir()
        inputs.fetch(root, pins)
        # The content behind a link can change after the check.
        (root / "external/demo").rename(self.work / "demo")
        (root / "external/demo").symlink_to(self.work / "demo")
        with self.assertRaisesRegex(ValueError, "unpinned entry"):
            inputs.fetch(root, pins)

    def test_fetch_states_its_connection_limit(self):
        pins = {"trees": {}, "files": {"bin/tool": (hashlib.sha256(b"tool").hexdigest(), inputs.HOST + "tool")}}

        def download(url, output, budget):
            Path(output).write_bytes(base64.b64encode(b"tool"))

        with patch("inputs.download", side_effect=download), contextlib.redirect_stdout(io.StringIO()) as first:
            inputs.fetch(self.work / "cache", pins)
        self.assertIn("Fetching 1 of 1 composer inputs over at most 4 connections.", first.getvalue())
        with contextlib.redirect_stdout(io.StringIO()) as second:
            inputs.fetch(self.work / "cache", pins)
        self.assertEqual(second.getvalue(), "")

    def test_archive_modes_do_not_reach_the_cache(self):
        self.archive("", self.work / "a.tar.gz", None)
        (self.work / "tree").mkdir()
        with patch("subprocess.Popen", wraps=subprocess.Popen) as started:
            inputs.unpack(self.work / "a.tar.gz", self.work / "tree", inputs.budgets()[1])
        # Only root sees the difference, so check the command.
        self.assertLessEqual({"--no-same-owner", "--no-same-permissions"}, set(started.call_args.args[0]))
        self.assertEqual((self.work / "tree/src/main.c").read_bytes(), b"int main;\n")

    def curl(self, script):
        """Put a curl on PATH that logs its arguments. $out is the file it should write."""
        path = self.write("bin/curl", f"""#!/bin/sh
echo "$@" >> "{self.work}/log"
while [ "$1" != -o ]; do shift; done
out=$2
{script}
""")
        path.chmod(0o755)
        environment = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
        environment["PATH"] = f"{path.parent}{os.pathsep}{environment['PATH']}"
        return environment

    def test_download_falls_back_from_a_refusing_proxy(self):
        environment = self.curl('case "$*" in *--noproxy*) echo data > "$out";; '
                                '*) printf 12345 > "$out"; echo "curl: (22) 403" >&2; exit 22;; esac')
        url, output, budget = inputs.HOST + "demo", self.work / "file", inputs.budgets()[0]
        with patch.dict(os.environ, environment, clear=True), contextlib.redirect_stdout(io.StringIO()) as notice:
            with patch.dict(os.environ, HTTPS_PROXY="http://127.0.0.1:1"):
                inputs.download(url, output, budget)
                inputs.download(url, output, budget)
            # A failed attempt does not count.
            self.assertEqual((output.read_text(), budget.used), ("data\n", 10))
            command = f"-fLsS --proto =https --retry 3 -o {output} {url}"
            self.assertEqual((self.work / "log").read_text().splitlines(), [command, f"{command} --noproxy *"] * 2)
            # Without a proxy a failure is final and carries curl's message.
            with self.assertRaisesRegex(ValueError, f"cannot download {url}\ncurl: .22. 403"):
                inputs.download(url, output, budget)
        self.assertEqual(len((self.work / "log").read_text().splitlines()), 5)
        self.assertEqual(notice.getvalue().count("Retrying without the proxy"), 1)

    def test_endless_download_is_stopped(self):
        environment = self.curl('exec dd if=/dev/zero of="$out" bs=1048576 count=20000 2> /dev/null')
        with patch.dict(os.environ, environment, clear=True), patch("inputs.DOWNLOAD_LIMIT", 2**20), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "passed DOWNLOAD_LIMIT, 0.000976562 GiB for one run"):
                inputs.fetch_tree(self.work / "cache", "external/demo", "0" * 40, "0" * 64, inputs.HOST + "demo")
        self.assertEqual(list((self.work / "cache").rglob("*")), [self.work / "cache/.tmp"])

    def test_limits_cover_a_whole_run(self):
        def download(url, output, budget):
            budget.spend(600)
            Path(output).write_bytes(base64.b64encode(b"tool"))

        pins = {"trees": {}, "files": {f"bin/{name}": (hashlib.sha256(b"tool").hexdigest(), inputs.HOST)
                                       for name in ("one", "two")}}
        with patch("inputs.download", side_effect=download), patch("inputs.DOWNLOAD_LIMIT", 1000), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(ValueError, "DOWNLOAD_LIMIT"):
            inputs.fetch(self.work / "cache", pins)

    def test_archive_bomb_is_stopped_while_unpacking(self):
        with tarfile.open(self.work / "a.tar.gz", "w:gz") as tar:
            info = tarfile.TarInfo("zeros")
            info.size = 64 * 2**20
            tar.addfile(info, io.BytesIO(bytes(info.size)))
        self.assertLess((self.work / "a.tar.gz").stat().st_size, 2**18)
        (self.work / "tree").mkdir()
        with self.assertRaisesRegex(ValueError, "UNPACK_LIMIT"):
            inputs.unpack(self.work / "a.tar.gz", self.work / "tree", inputs.Budget("UNPACK_LIMIT", 4 * 2**20))
        self.assertLess(sum(p.stat().st_size for p in (self.work / "tree").iterdir()), 5 * 2**20)

    @unittest.skipUnless(GNU_TAR, "needs GNU tar to write a sparse archive")
    def test_sparse_file_is_refused_before_hashing(self):
        with open(self.work / "huge", "wb") as f:
            f.truncate(2**40)
        subprocess.run(["tar", "--sparse", "-czf", "a.tar.gz", "huge"], cwd=self.work, check=True)
        (self.work / "tree").mkdir()
        with self.assertRaisesRegex(ValueError, "larger than itself"):
            inputs.unpack(self.work / "a.tar.gz", self.work / "tree", inputs.budgets()[1])

    def test_damaged_archive_is_an_error(self):
        self.archive("", self.work / "a.tar.gz", None)
        data = (self.work / "a.tar.gz").read_bytes()
        for name, broken in (("cut", data[:-20]), ("text", b"<html>"), ("bad", gzip.compress(b"not tar" * 2**20))):
            (self.work / name).write_bytes(broken)
            (self.work / f"{name}-tree").mkdir()
            with self.subTest(name=name), self.assertRaises((ValueError, subprocess.CalledProcessError)), \
                    patch("subprocess.Popen", side_effect=lambda *a, real=subprocess.Popen, **k:
                          real(*a, stderr=subprocess.DEVNULL, **k)):
                inputs.unpack(self.work / name, self.work / f"{name}-tree", inputs.budgets()[1])

    def test_file_is_decoded_checked_and_made_executable(self):
        root = self.work / "cache"
        digest = hashlib.sha256(b"tool").hexdigest()

        def download(url, output, budget):
            Path(output).write_bytes(base64.b64encode(b"tool"))

        with patch("inputs.download", side_effect=download), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                inputs.fetch_file(root, "prebuilts/bin/tool", "0" * 64, inputs.HOST + "tool")
            self.assertFalse((root / "prebuilts/bin/tool").exists())
            inputs.fetch_file(root, "prebuilts/bin/tool", digest, inputs.HOST + "tool")
            inputs.fetch_file(root, "prebuilts/lib64/data", digest, inputs.HOST + "data")
        self.assertTrue((root / "prebuilts/bin/tool").stat().st_mode & stat.S_IXUSR)
        self.assertFalse((root / "prebuilts/lib64/data").stat().st_mode & stat.S_IXUSR)


class Modules(Scratch):
    def tree(self):
        self.write("Android.bp", 'common = ["-DROOT"]\n')
        self.write("lib/Android.bp", """
            flags = common + ["-DLIB"]
            cc_defaults {
                name: "base",
                cflags: ["-DDEFAULT"],
                shared_libs: ["libdrm"],
                target: { android: { shared_libs: ["libcutils", "liblog"] }, host: { cflags: ["-DHOST"] } },
            }
            cc_library_static {
                name: "demo", // comment
                defaults: ["base", "elsewhere"],
                cflags: flags + select(os(), { "android": ["-DANDROID_OS"], default: ["-DOTHER"] }) +
                    select(soong_config_variable("demo", "feature"), { "on": ["-DON"], default: [] }),
                shared_libs: ["libui", "libcutils", "libdrm"],
                arch: { arm64: { srcs: ["arm64.c"] }, x86: { srcs: ["x86.c"] } },
                srcs: ["a.c"] + select(arch(), { "arm64": [":group"], default: [] }),
                export_include_dirs: ["include"],
                whole_static_libs: ["inner"],
                product_variables: { platform_sdk_version: { asflags: ["-DSDK=%d"] } },
            }
            filegroup { name: "group", srcs: ["g.c"] }
            cc_library_static { name: "inner", export_include_dirs: ["."], header_libs: ["absent_headers"],
                                export_header_lib_headers: ["absent_headers"] }
            cc_library { name: "libstub", llndk: { override_export_include_dirs: ["vndk"] },
                         export_include_dirs: ["include"], export_system_include_dirs: ["sys"] }
            ndk_library { name: "libstub", symbol_file: "x.map.txt" }
        """)
        return blueprint.Tree(self.work, absent={"elsewhere"})

    def test_variables_select_defaults_and_variant_blocks(self):
        module = self.tree().module("demo")
        self.assertEqual(module["cflags"], ["-DDEFAULT", "-DROOT", "-DLIB", "-DANDROID_OS"])
        self.assertEqual(module["srcs"], ["a.c", ":group", "arm64.c"])
        self.assertEqual(module["asflags"], ["-DSDK=37"])
        self.assertEqual((module["_type"], module["_dir"]), ("cc_library_static", "lib"))
        # General properties of the defaults and the module come first, then both variant
        # blocks. The stock DT_NEEDED order depends on it.
        self.assertEqual(soong.last_unique(module["shared_libs"]), ["libui", "libdrm", "libcutils", "liblog"])

    def test_exports_and_missing_modules(self):
        tree = self.tree()
        self.assertEqual(tree.exported("demo"), ["lib/include", "lib", ("missing", "absent_headers")])
        self.assertEqual(tree.exported("libstub"), ["lib/vndk", ("system", "lib/sys")])
        with self.assertRaises(KeyError):
            blueprint.Tree(self.work).module("demo")
        for text in ('m { a: $(x) }', 'm { a: select(unknown("x"), { default: [] }) }', "m { a: 1 "):
            with self.subTest(text=text), self.assertRaises((ValueError, KeyError)):
                parser = blueprint.Parser(text, {})
                parser.file()


class Flags(Scratch):
    def build(self):
        self.write("device/generic/demo/Android.bp", 'cc_binary { name: "device_generic_demo", srcs: ["a.c"] }')
        self.write("external/demo/Android.bp", """cc_library_static {
            name: "external_demo",
            cflags: ["-DNAME=\\"a b\\"", "-Xclang -target-feature"],
            lto: { never: true },
        }""")
        self.write("bionic/libc/Android.bp", """
            cc_object { name: "bionic_libc", srcs: ["a.c", "b.cpp", ":gen"] }
            genrule { name: "gen", out: ["src/g.c", "src/g.h"], cmd: "" }
        """)
        return soong.Build(self.work)

    def test_flags_follow_the_module_type_and_path(self):
        build = self.build()
        binary = build.flags(build.bp.module("device_generic_demo"))
        library = build.flags(build.bp.module("external_demo"))
        crt = build.flags(build.bp.module("bionic_libc"))
        self.assertIn("-fPIE", binary[".cpp"])
        self.assertIn("-flto=thin", binary[".cpp"])
        self.assertNotIn("-Werror", binary[".cpp"])
        self.assertIn("-DANDROID_STRICT", binary[".c"])
        self.assertIn("-Idevice/generic/demo", binary[".c"])
        self.assertIn("-std=gnu++23", binary[".cpp"])
        self.assertNotIn("-std=gnu++23", binary[".c"])
        self.assertIn("-mbranch-protection=standard", binary[".c"])
        self.assertNotIn("-mbranch-protection=standard", binary[".S"])
        # Third-party code: -Werror, the extra warning set, no strict define, no LTO on request.
        self.assertIn("-fPIC", library[".c"])
        self.assertIn("-Werror", library[".c"])
        self.assertIn("-fcommon", library[".c"])
        self.assertNotIn("-DANDROID_STRICT", library[".c"])
        self.assertNotIn("-flto=thin", library[".c"])
        self.assertIn('-DNAME="a b"', library[".c"])
        self.assertLess(library[".c"].index("-Xclang"), library[".c"].index("-target-feature"))
        # crt objects are plain ELF. An LTO crtbegin changes the order of GOT entries.
        self.assertIn("-fno-addrsig", crt[".c"])
        self.assertFalse({"-flto=thin", "-fPIC", "-fPIE"} & set(crt[".c"]))
        self.assertEqual(build.sources(build.bp.module("bionic_libc")), [
            ("bionic/libc/a.c", "a.c"), ("bionic/libc/b.cpp", "b.cpp"),
            ("out/gen/genrule/gen/src/g.c", "gen/g.c")])

    def test_commands_do_not_inherit_the_callers_environment(self):
        build = soong.Build(self.work)
        with patch.dict(os.environ, CPATH="/tmp/planted", CCC_OVERRIDE_OPTIONS="+-fno-stack-protector",
                        PYTHONHASHSEED="0", HOME="/home/demo"):
            seen = dict(line.split("=", 1) for line in
                        build.run("env", env={"PYTHONPATH": "pinned"}).stdout.splitlines())
        self.assertEqual({k: seen[k] for k in ("HOME", "PWD", "PYTHONPATH", "PATH")},
                         {"HOME": "/home/demo", "PWD": "/proc/self/cwd", "PYTHONPATH": "pinned",
                          "PATH": os.environ["PATH"]})
        self.assertLessEqual(set(seen), {"HOME", "PATH", "TMPDIR", "PWD", "PYTHONPATH",
                                         "PYTHONDONTWRITEBYTECODE"})

    def test_static_libraries_are_ordered_by_dependency(self):
        dependencies = {"mesa_util": ["blake3", "mesa_util_c11"],
                        "vulkan_util": ["blake3", "mesa_util", "mesa_util_c11"]}
        declared = ["mesa_util", "mesa_util_c11", "vulkan_util", "libaidlcommonsupport", "libyuv_static",
                    "libc++demangle"]
        self.assertEqual(soong.order_static(declared, lambda name: dependencies.get(name, [])), [
            "vulkan_util", "mesa_util", "mesa_util_c11", "libaidlcommonsupport", "libyuv_static",
            "libc++demangle"])
        self.assertEqual(soong.unique_flags(["-Ia", "-isystem", "b", "-Ia", "-isystem", "b", "-Ib"]),
                         ["-Ia", "-isystem", "b", "-Ib"])
        self.assertTrue(soong.third_party("external/mesa3d/src"))
        self.assertFalse(soong.third_party("hardware/interfaces/common"))
        self.assertFalse(soong.third_party("device/generic/goldfish"))

    def test_rust_crates_carry_soong_metadata(self):
        self.write("crates/Android.bp", """
            rust_ffi_static { name: "libffi", crate_name: "ffi", crate_root: "lib.rs", rustlibs: ["liberrno"],
                              proc_macros: ["libderive"], edition: "2021" }
            rust_library { name: "liberrno", crate_name: "errno", aliases: ["libc:libc_errno"], rustlibs: ["liblibc"] }
            rust_library { name: "liblibc", crate_name: "libc", features: ["std"], cfgs: ["freebsd12"] }
            rust_proc_macro { name: "libderive", crate_name: "derive" }
            rust_toolchain_library { name: "libstd", crate_name: "std", no_stdlibs: true,
                                     toolchain_crate_root: "lib/rustlib/src/rust//library/std/src/lib.rs" }
            cc_library_static { name: "outer", whole_static_libs: ["inner"] }
            cc_library_static { name: "inner", static_libs: ["libffi"] }
        """)
        build = soong.Build(self.work)
        commands = {}

        def run(*command, env=None):
            output = command[command.index("-o") + 1]
            commands[Path(output).name] = (" ".join(map(str, command)), env)

        with patch.object(build, "run", side_effect=run):
            self.assertEqual(build.rust_crates("outer"), ["libffi"])
            build.rust_staticlib(["libffi"], "service")
        ffi, environment = commands["libffi.rlib"]
        self.assertIn("-C metadata=libffi -C metadata=rlib-std --crate-type=rlib", ffi)
        self.assertIn("--sysroot=/dev/null", ffi)
        self.assertIn("--extern errno=out/rust/device/liberrno/liberrno.rlib", ffi)
        self.assertIn("--extern std=out/rust/device/libstd/libstd.rlib", ffi)
        self.assertIn("--extern derive=out/rust/host/libderive/libderive.so", ffi)
        self.assertIn("--extern libc_errno=out/rust/device/liblibc/liblibc.rlib", commands["liberrno.rlib"][0])
        self.assertIn('--cfg feature="std"', commands["liblibc.rlib"][0])
        # The standard library is built from the toolchain's sources with one metadata value.
        std, environment = commands["libstd.rlib"]
        self.assertIn("prebuilts/rust-toolchain/linux-x86/1.96.0/lib/rustlib/src/rust/library/std/src/lib.rs", std)
        self.assertIn("-C metadata=libstd --crate-type=rlib", std)
        self.assertNotIn("--extern std=", std)
        self.assertEqual(environment["STD_ENV_ARCH"], "aarch64")
        macro = commands["libderive.so"][0]
        self.assertNotIn("--target=", macro)
        self.assertNotIn("--sysroot", macro)
        self.assertIn("-C metadata=service", commands["librustlibs.a"][0])
        self.assertEqual((self.work / "out/rust/librustlibs.rs").read_text(),
                         "// @Soong generated Source\n#![no_std]\nextern crate ffi;")


MAPPED = (".text", ".note.gnu.build-id", ".rodata")


def elf_file(sections, entry=0):
    """A minimal ELF64 with the given (name, bytes) sections and one program header."""
    names = b"\0" + b"".join(name.encode() + b"\0" for name, _ in sections) + b".shstrtab\0"
    body, headers, offset = b"", [struct.pack("<IIQQQQIIQQ", *[0] * 10)], 64 + 56
    for name, data in [*sections, (".shstrtab", names)]:
        mapped = name in MAPPED
        headers.append(struct.pack("<IIQQQQIIQQ", names.index(name.encode() + b"\0"), 1, elf.ALLOC * mapped,
                                   offset * mapped, offset, len(data), 0, 0, 1, 0))
        body += data
        offset += len(data)
    header = struct.pack("<6s10xHHIQQQIHHHHHH", b"\x7fELF\x02\x01", 3, 183, 1, entry, 64, offset, 0, 64, 56, 1, 64,
                         len(headers), len(headers) - 1)
    return header + struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, 4096, 4096, 4096) + body + b"".join(headers)


class Elf(Scratch):
    def test_only_the_build_id_and_debug_symbols_may_differ(self):
        def file(name, entry=0, **changes):
            sections = {".text": b"code", ".note.gnu.build-id": b"id-a", ".rodata": b"data",
                        ".comment": b"clang", ".gnu_debugdata": b"symbols", **changes}
            path = self.work / name
            path.write_bytes(elf_file(list(sections.items()), entry))
            return path

        stock = file("stock")
        self.assertEqual(elf.differences(stock, file("same")), [])
        self.assertEqual(elf.tolerated_differences(stock, file("same")), [])
        # Longer debug symbols move only the section name table, which is not mapped either.
        other = file("build", **{".note.gnu.build-id": b"id-b", ".gnu_debugdata": b"longer symbols"})
        self.assertEqual(elf.differences(stock, other), [])
        self.assertEqual(elf.tolerated_differences(stock, other), [".gnu_debugdata", ".note.gnu.build-id"])
        self.assertEqual(elf.differences(stock, file("text", **{".text": b"CODE"})), [".text"])
        self.assertEqual(elf.differences(stock, file("comment", **{".comment": b"other"})), [".comment"])
        # A longer build ID moves the mapped sections behind it.
        self.assertEqual(elf.differences(stock, file("moved", **{".note.gnu.build-id": b"longer"})),
                         [".note.gnu.build-id", ".rodata"])
        self.assertEqual(elf.differences(stock, file("entry", entry=64)), ["header"])
        extra = self.work / "extra"
        extra.write_bytes(elf_file([(".text", b"code"), (".note.gnu.build-id", b"id-a"), (".rodata", b"data"),
                                    (".comment", b"clang")]))
        self.assertEqual(elf.differences(stock, extra), [".gnu_debugdata", ".shstrtab", "header"])
        with self.assertRaises(ValueError):
            elf.layout(self.write("text", "not an ELF file"))

    def test_imports_resolve_by_name_and_version(self):
        listing = """
Symbol table '.dynsym' contains 6 entries:
   Num:    Value          Size Type    Bind   Vis       Ndx Name
     0: 0000000000000000     0 NOTYPE  LOCAL  DEFAULT   UND
     1: 0000000000000000     0 FUNC    GLOBAL DEFAULT   UND sync_wait@LIBSYNC
     2: 0000000000000000     0 FUNC    GLOBAL DEFAULT   UND AStatus_isOk@LIBBINDER_NDK
     3: 0000000000000000     0 FUNC    WEAK   DEFAULT   UND __cxa_thread_atexit_impl@LIBC
     4: 0000000000000000     0 FUNC    GLOBAL DEFAULT   UND drmModeFreeConnector
     5: 0000000000069f40   132 FUNC    GLOBAL DEFAULT    15 main
"""
        imports, definitions = elf.symbols(listing)
        self.assertEqual(imports, [
            ("sync_wait", "LIBSYNC", "GLOBAL"), ("AStatus_isOk", "LIBBINDER_NDK", "GLOBAL"),
            ("__cxa_thread_atexit_impl", "LIBC", "WEAK"), ("drmModeFreeConnector", "", "GLOBAL")])
        self.assertEqual(definitions, {"main": {""}})
        # The real libsync.so defines no versions at all. bionic then accepts any version.
        libsync = ({"sync_wait": {""}}, False)
        binder = ({"AStatus_isOk": {"LIBBINDER_NDK"}}, True)
        libdrm = ({"drmModeFreeConnector": {""}}, False)
        self.assertEqual(elf.unresolved(imports, [libsync, binder, libdrm]), [])
        # A library with version definitions must define the version asked for.
        old = ({"AStatus_isOk": {"LIBBINDER_NDK33"}}, True)
        self.assertEqual(elf.unresolved(imports, [libsync, old]),
                         ["AStatus_isOk@LIBBINDER_NDK", "drmModeFreeConnector"])


TOOL_SCRIPT = """#!/usr/bin/env python3
import shutil, sys, zipfile
from pathlib import Path
log = Path(__file__).resolve().parents[1] / "log"
name, args = Path(sys.argv[0]).name, sys.argv[1:]
with log.open("a") as f:
    print(name, *args, file=f)
if name == "deapexer":
    with zipfile.ZipFile(args[-2]) as apex, apex.open("apex_payload.img") as image:
        zipfile.ZipFile(image).extractall(args[-1])
elif name == "apexer":
    with zipfile.ZipFile(args[-1], "w") as image:
        for path in sorted(Path(args[-2]).rglob("*")):
            if path.is_file():
                image.write(path, path.relative_to(args[-2]))
        image.write(args[args.index("--manifest") + 1], "apex_manifest.pb")
elif name == "java":
    shutil.copyfile(args[-2], args[-1])
"""


class Apex(Scratch):
    def setUp(self):
        super().setUp()
        self.otatools = self.work / "ota"
        for name in ("bin/deapexer", "bin/apexer", "bin/avbtool", "path/java"):
            self.write(f"ota/{name}", TOOL_SCRIPT).chmod(0o755)
        self.keys = self.work / "keys/com.android.hardware"
        self.write("keys/com.android.hardware.avbpubkey", "public key")
        payload = io.BytesIO()
        with ZipFile(payload, "w") as image:
            for name, data in ((apex.SERVICE, "stock"), ("lib64/libdrm.so", "library"), ("apex_manifest.pb", "m")):
                image.writestr(name, data)
        self.stock = self.work / apex.NAME
        with ZipFile(self.stock, "w") as container:
            for name, data, method in ((apex.PAYLOAD, payload.getvalue(), ZIP_STORED),
                                       ("AndroidManifest.xml", b"<manifest/>" * 20, ZIP_DEFLATED),
                                       ("apex_build_info.pb", b"info", ZIP_DEFLATED),
                                       ("apex_manifest.pb", b"m", ZIP_DEFLATED),
                                       ("apex_pubkey", b"public key", ZIP_DEFLATED)):
                entry = ZipInfo(name, (2009, 1, 1, 0, 0, 0))
                entry.compress_type = method
                container.writestr(entry, data)
        environment = patch.dict(os.environ, PATH=f"{self.otatools / 'path'}{os.pathsep}{os.environ['PATH']}")
        environment.start()
        self.addCleanup(environment.stop)

    def repack(self, data):
        binary = self.write("service", data)
        output = self.work / "out.apex"
        apex.repack(self.otatools, self.keys, self.stock, binary, output)
        return output, (self.otatools / "log").read_text().splitlines()

    def test_repack_replaces_only_the_service(self):
        output, log = self.repack("patched")
        self.assertEqual([line.split()[0] for line in log],
                         ["deapexer", "apexer", "avbtool", "java", "deapexer"])
        apexer, avbtool, java = log[1], log[2], log[3]
        self.assertIn("--force --payload_only --apexer_tool_path", apexer)
        self.assertRegex(apexer, r"--manifest \S+/apex_manifest.pb --build_info \S+/apex_build_info.pb "
                                 rf"--key {self.keys}.pem ")
        # The stock vbmeta names the key file. The override would name the APEX instead.
        self.assertNotIn("--do_not_check_keyname", apexer)
        self.assertIn("verify_image --image", avbtool)
        self.assertRegex(java, rf"-jar {self.otatools}/framework/signapk.jar --disable-v1 --align-file-size "
                               rf"{self.keys}.x509.pem {self.keys}.pk8 ")
        with ZipFile(self.stock) as old, ZipFile(output) as new:
            self.assertEqual([(e.filename, e.compress_type, e.date_time) for e in new.infolist()],
                             [(e.filename, e.compress_type, e.date_time) for e in old.infolist()])
            for name in old.namelist()[1:]:
                self.assertEqual(new.read(name), old.read(name))
            with ZipFile(new.open(apex.PAYLOAD)) as image:
                self.assertEqual(image.read(apex.SERVICE), b"patched")
                self.assertEqual(image.read("lib64/libdrm.so"), b"library")
                self.assertEqual(image.namelist().count("apex_manifest.pb"), 1)
        self.assertEqual(sorted(p.name for p in self.work.iterdir()), [apex.NAME, "keys", "ota", "out.apex", "service"])

    def test_reject_another_key_or_a_changed_payload(self):
        self.write("keys/com.android.hardware.avbpubkey", "another key")
        with self.assertRaisesRegex(ValueError, "public key"):
            self.repack("patched")
        self.write("keys/com.android.hardware.avbpubkey", "public key")
        # An apexer that drops a library must not go unnoticed.
        script = TOOL_SCRIPT.replace("if path.is_file():", 'if path.is_file() and path.suffix != ".so":')
        self.write("ota/bin/apexer", script)
        with self.assertRaisesRegex(ValueError, "differs from stock in .*lib64/libdrm.so"):
            self.repack("patched")
        self.assertFalse((self.work / "out.apex").exists())


class Cache(Scratch):
    def test_arguments_and_keys(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            build.arguments([str(TOOL / "cache"), "--stock-apex", "a", "--otatools", "b"])
        args = build.arguments([str(self.work), "--stock-apex", "a", "--otatools", "b"])
        self.assertEqual(args.patches, [IMAGE / "goldfish-hwc3.patch"])
        one, two = self.write("one.patch", "1"), self.write("two.patch", "2")
        self.assertNotEqual(build.digest("base", one), build.digest("base", two))
        self.assertNotEqual(build.digest("base", one, two), build.digest("base", two, one))
        self.assertNotEqual(build.digest("ab", "c"), build.digest("a", "bc"))

    def test_results_are_built_once_and_checked_on_reuse(self):
        stock, change = self.write("stock.apex", "stock"), self.write("change.patch", "1")
        pins = {"stock": {"apex": hashlib.sha256(b"stock").hexdigest()}, "patched": {}}
        cache, output, calls = self.work / "cache", self.work / "out.apex", []

        def base(args, pins, aosp, path):
            calls.append("base")
            (path / "out/lib").mkdir(parents=True)
            (path / "out/lib/libyuv_static.a").write_bytes(b"proven")
            (path / "tree-id").write_text(build.base_id(path) + "\n")

        def patched(args, pins, aosp, base, result):
            calls.append("patched")
            result.mkdir(parents=True)
            (result / apex.NAME).write_bytes(b"apex " + args.patches[0].read_bytes())
            (result / build.MODULE).write_bytes(b"service")
            (result / "sha256").write_text("".join(
                f"{inputs.sha256(result / name)}  {name}\n" for name in (apex.NAME, build.MODULE)))

        argv = [str(cache), "--stock-apex", str(stock), "--otatools", str(self.work), "--patch", str(change),
                "--apex", str(output), "--unpinned"]
        with patch("inputs.load", return_value=pins), patch("build.build_base", side_effect=base), \
                patch("inputs.fetch", side_effect=lambda *args: calls.append("check")), \
                patch("build.build_patched", side_effect=patched), contextlib.redirect_stdout(io.StringIO()):
            build.main(argv)
            self.assertEqual(calls, ["check", "base", "patched"])
            self.assertEqual(output.read_bytes(), b"apex 1")
            build.main(argv)
            self.assertEqual(calls, ["check", "base", "patched"])
            # Another patch compiles on the same base, after the inputs are checked again.
            change.write_text("2")
            build.main(argv)
            self.assertEqual(calls, ["check", "base", "patched", "check", "patched"])
            self.assertEqual(output.read_bytes(), b"apex 2")
            self.assertEqual(len(list((cache / "base").iterdir())), 1)
            for result in (cache / "patched").iterdir():
                (result / apex.NAME).write_bytes(b"damaged")
            with self.assertRaisesRegex(ValueError, "damaged"):
                build.main(argv)
            # A list that no longer names the APEX vouches for nothing.
            for result in (cache / "patched").iterdir():
                (result / "sha256").write_text("")
            with self.assertRaisesRegex(ValueError, "damaged"):
                build.main(argv)
            self.assertEqual(output.read_bytes(), b"apex 2")
            stock.write_text("another build")
            with self.assertRaisesRegex(ValueError, "not the composer APEX"):
                build.main(argv)
        self.assertEqual(len(calls), 5)
        self.assertTrue((cache / "lock").is_file())

    def run_cached(self, *options, patched_pins=None):
        """Run main with a stand-in compiler. Returns the calls it made."""
        stock, change = self.write("stock.apex", "stock"), self.work / "change.patch"
        calls = []

        def base(args, pins, aosp, path):
            calls.append("base")
            (path / "out/lib").mkdir(parents=True)
            (path / "out/lib/libyuv_static.a").write_bytes(b"proven")
            (path / "tree-id").write_text(build.base_id(path) + "\n")

        def patched(args, pins, aosp, base, result):
            calls.append("patched")
            result.mkdir(parents=True)
            for name in (apex.NAME, build.MODULE):
                (result / name).write_bytes(b"built " + name.encode())
            (result / "sha256").write_text("".join(
                f"{inputs.sha256(result / name)}  {name}\n" for name in (apex.NAME, build.MODULE)))

        pins = {"stock": {"apex": hashlib.sha256(b"stock").hexdigest()}, "patched": patched_pins or {}}
        options = options if patched_pins is not None else ("--unpinned", *options)
        with patch("inputs.load", return_value=pins), patch("inputs.fetch"), \
                patch("build.build_base", side_effect=base), patch("build.build_patched", side_effect=patched), \
                contextlib.redirect_stdout(io.StringIO()):
            build.main([str(self.work / "cache"), "--stock-apex", str(stock), "--otatools", str(self.work),
                        "--patch", str(change), *options])
        return calls

    def test_changed_base_is_refused(self):
        self.write("change.patch", "1")
        self.assertEqual(self.run_cached(), ["base", "patched"])
        self.write("change.patch", "2")
        self.assertEqual(self.run_cached(), ["patched"])
        base, = (self.work / "cache/base").iterdir()
        library = base / "out/lib/libyuv_static.a"
        self.write("change.patch", "3")
        library.write_bytes(b"planted")
        with self.assertRaisesRegex(ValueError, "cached base differs"):
            self.run_cached()
        library.unlink()
        with self.assertRaisesRegex(ValueError, "cached base differs"):
            self.run_cached()
        library.write_bytes(b"proven")
        self.assertEqual(self.run_cached(), ["patched"])
        self.write("change.patch", "4")
        (base / "tree-id").unlink()
        with self.assertRaisesRegex(ValueError, "cached base differs"):
            self.run_cached()

    def test_result_has_to_be_the_one_the_checkout_expects(self):
        change, output = self.write("change.patch", "1"), self.work / "out.apex"
        built = tuple(hashlib.sha256(b"built " + name.encode()).hexdigest() for name in (apex.NAME, build.MODULE))
        pin = {build.patch_set([change]): built}
        options = ("--apex", str(output))
        self.assertEqual(self.run_cached(*options, patched_pins=pin), ["base", "patched"])
        self.assertTrue(output.exists())
        output.unlink()
        # Someone rewrites the result together with the hash list beside it.
        result, = (self.work / "cache/patched").iterdir()
        for name in (apex.NAME, build.MODULE):
            original = (result / name).read_bytes(), (result / "sha256").read_text()
            (result / name).write_bytes(b"planted")
            (result / "sha256").write_text("".join(
                f"{inputs.sha256(result / n)}  {n}\n" for n in (apex.NAME, build.MODULE)))
            for more in ((), ("--unpinned",)):
                with self.subTest(name=name, more=more), self.assertRaises(ValueError) as caught:
                    self.run_cached(*options, *more, patched_pins=pin)
                self.assertIn("is not the one inputs.ini expects", str(caught.exception))
                self.assertIn(f"do not trust {self.work / 'cache'}", str(caught.exception))
                self.assertIn(hashlib.sha256(b"planted").hexdigest(), str(caught.exception))
            (result / name).write_bytes(original[0])
            (result / "sha256").write_text(original[1])
        self.assertFalse(output.exists())
        # Another patch has no expected result until someone adds the line the error prints.
        change.write_text("2")
        with self.assertRaises(ValueError) as caught:
            self.run_cached(*options, patched_pins=pin)
        self.assertFalse(output.exists())
        self.assertIn("no expected result for change.patch", str(caught.exception))
        self.assertIn("delete base and patched", str(caught.exception))
        patches, _, value = str(caught.exception).splitlines()[-1].partition(" = ")
        self.assertEqual(self.run_cached(*options, patched_pins={patches: tuple(value.split())}), [])
        self.assertTrue(output.exists())
        output.unlink()
        self.assertEqual(self.run_cached(*options, "--unpinned", patched_pins={}), [])
        self.assertTrue(output.exists())

    def test_expected_results_do_not_change_the_base(self):
        change = self.write("change.patch", "1")
        self.assertEqual(self.run_cached(), ["base", "patched"])
        built = tuple(hashlib.sha256(b"built " + name.encode()).hexdigest() for name in (apex.NAME, build.MODULE))
        self.assertEqual(self.run_cached(patched_pins={build.patch_set([change]): built}), [])

    def test_host_tools_are_recorded(self):
        for name in build.HOST_TOOLS:
            self.write(f"bin/{name}", f"#!/bin/sh\necho {name} 1.0 \"$1\"\necho more\n").chmod(0o755)
        self.write("bin/sh", "#!/bin/sh\nexit 2\n")
        (self.work / "bin/java").unlink()
        with patch.dict(os.environ, PATH=str(self.work / "bin")):
            lines = [line.split("\t") for line in build.host_tools().splitlines()]
        self.assertEqual([line[0] for line in lines], ["python3", *build.HOST_TOOLS])
        found = {line[0]: line[1:] for line in lines}
        self.assertEqual(found["python3"][1:], [inputs.sha256(sys.executable), sys.version.split()[0]])
        self.assertEqual(found["git"], [str(self.work / "bin/git"), inputs.sha256(self.work / "bin/git"),
                                        "git 1.0 --version"])
        self.assertEqual(found["openssl"][2], "openssl 1.0 version")
        self.assertEqual(found["sh"][1:], [inputs.sha256(self.work / "bin/sh"), "reports no version"])
        self.assertEqual(found["java"], ["-", "-", "not found"])

    def test_result_checked_against_stubs_is_not_reused_for_an_image(self):
        self.write("change.patch", "1")
        self.assertEqual(self.run_cached(), ["base", "patched"])
        self.assertEqual(self.run_cached("--system-lib64", str(self.work)), ["patched"])
        self.assertEqual(self.run_cached("--system-lib64", str(self.work)), [])

    def test_planted_lock_link_keeps_its_target(self):
        self.write("change.patch", "1")
        target = self.write("precious", "user data")
        (self.work / "cache").mkdir()
        (self.work / "cache/lock").symlink_to(target)
        self.run_cached()
        self.assertEqual(target.read_text(), "user data")

    def test_tree_links_inputs_and_patches_a_copy(self):
        aosp = self.work / "aosp"
        self.write("aosp/device/generic/goldfish/hals/hwc3/Display.cpp", "stock\n")
        self.write("aosp/external/demo/a.c", "")
        change = self.write("change.patch", "--- a/hals/hwc3/Display.cpp\n+++ b/hals/hwc3/Display.cpp\n"
                                            "@@ -1 +1 @@\n-stock\n+patched\n")
        pins = {"trees": {"device/generic/goldfish": (), "external/demo": ()}, "files": {"prebuilts/tool": ()}}
        base = build.tree(self.work / "base", aosp, pins)
        for name in build.SHARED:
            (base / "out" / name).mkdir()
        (base / "out/lib/libyuv_static.a").write_text("shared")
        patched = build.tree(self.work / "patched/tree", aosp, pins, [change], base)
        self.assertEqual((base / "device/generic/goldfish/hals/hwc3/Display.cpp").read_text(), "stock\n")
        self.assertEqual((patched / "device/generic/goldfish/hals/hwc3/Display.cpp").read_text(), "patched\n")
        self.assertEqual((aosp / "device/generic/goldfish/hals/hwc3/Display.cpp").read_text(), "stock\n")
        # Relative links keep a cache usable after it moves.
        self.assertEqual(os.readlink(patched / "external"), "../../aosp/external")
        self.assertEqual(os.readlink(patched / "out/gen"), "../../../base/out/gen")
        self.assertTrue((patched / "out/gen").is_dir())
        self.assertEqual((patched / "out/lib/libyuv_static.a").read_text(), "shared")
        # An archive that only this patch needs stays with the patch.
        (patched / "out/lib/libextra.a").write_text("")
        self.assertEqual([p.name for p in (base / "out/lib").iterdir()], ["libyuv_static.a"])
        with self.assertRaisesRegex(ValueError, "change.patch does not apply"):
            build.tree(self.work / "again", aosp, pins, [change, change])
        with self.assertRaises(ValueError):
            build.tree(self.work / "other", aosp, {"trees": {"device/google/other": ()}, "files": {}})


class ResizePatch(unittest.TestCase):
    """Lock rules of the resize patch. The pinned compiler checks them in every composer build."""

    def patched(self, name):
        """The patched side of one file's hunks."""
        text = (IMAGE / "goldfish-hwc3.patch").read_text()
        section = re.search(rf"(?ms)^diff --git a/hals/hwc3/{re.escape(name)} .*?^\+\+\+ [^\n]*\n(.*?)"
                            r"(?=^diff --git |\Z)", text)[1]
        return "".join(line[1:] + "\n" for line in section.splitlines() if line[:1] in (" ", "+"))

    def test_a_broken_lock_rule_stops_the_build(self):
        # Stock only warns, and a warning fails neither Soong nor the standalone build.
        flags = re.search(r"(?s)cflags: \[(.*?)\]", self.patched("Android.bp"))[1].split()
        self.assertEqual(flags, ['"-Wall",', '"-Werror=conversion",', '"-Werror=thread-safety",'])

    def test_a_composer_client_ends_outside_the_event_lock(self):
        # Composer::createClient holds the service's client lock while the new client registers
        # with the DRM client, which takes the event lock. ~ComposerClient takes the client lock.
        # So no client may end while the event lock is held. That reading is of stock Composer.cpp.
        self.assertNotIn("a/hals/hwc3/Composer.cpp ", (IMAGE / "goldfish-hwc3.patch").read_text())
        header, source = self.patched("DrmClient.h"), self.patched("DrmClient.cpp")
        for declaration in ("void releaseOwner(std::shared_ptr<void>* owner) EXCLUDES(mEventMutex);",
                            "bool reportHotplugs(std::shared_ptr<void>* owner) REQUIRES(mEventMutex);",
                            "bool handleHotplug() EXCLUDES(mEventMutex);",
                            "std::optional<HotplugCallback> mHotplugCallback GUARDED_BY(mEventMutex);",
                            "std::weak_ptr<void> owner;"):
            self.assertIn(declaration, header)
        body = source[source.index("bool DrmClient::handleHotplug() {"):source.index("bool DrmClient::reportHotplugs(")]
        self.assertRegex(body, r"(?s)\n    \{\n        std::lock_guard<std::mutex> eventLock\(mEventMutex\);\n"
                               r"        handled = reportHotplugs\(&owner\);\n    \}\n    releaseOwner\(&owner\);\n")
        self.assertEqual(body.count("mEventMutex"), 1)
        # libc++ annotates lock_guard. The analysis does not see a unique_lock.
        self.assertNotIn("unique_lock<std::mutex> lock(mEventMutex)", source)
        self.assertIn("*owner = mHotplugCallback->owner.lock();", source)
        self.assertIn("const bool delivered = *owner &&", source)
        # The DRM client holds the only reference a report needs. One taken inside the callback
        # would end inside the event lock.
        client = self.patched("ComposerClient.cpp")
        self.assertIn(".owner = ref<ComposerClient>(),", client)
        self.assertNotIn(".lock()", client)
        self.assertNotIn("weak_ptr", client)


if __name__ == "__main__":
    unittest.main()
