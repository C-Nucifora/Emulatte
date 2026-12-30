"""Notice coverage in a tiny unpacked image. All names and texts are test data."""

import gzip
import hashlib
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Android/Image/release"))
import notices

CREDITS = b"WebView credits\r\n\xff"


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

    def webview_report(self, *args):
        folder = self.fs / "images"
        for name in notices.kernel.IMAGES:
            put(folder / name, b"image")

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
            with path.open("xb") as stream:
                stream.write(CREDITS)
            return {"entries": 3, "apk": str(apk), "output": str(path), "htmlBytes": len(CREDITS),
                    "htmlSha256": hashlib.sha256(CREDITS).hexdigest()}

        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.fs)
        original = Path.cwd()
        stdout = io.StringIO()
        with patch.dict(os.environ), redirect_stdout(stdout), patch.object(notices.compare, "tools") as tools, \
                patch.object(notices.compare, "verified_boot") as verify, \
                patch.object(notices.compare, "out", side_effect=unpack), \
                patch.object(notices.webview_credits, "inspect", side_effect=extract):
            env = dict(os.environ)
            try:
                notices.main([str(folder), *args])
            finally:
                self.assertEqual(Path.cwd(), original)
                for key in ("HOME", "TMPDIR", "TZ", "JAVA_HOME", "PATH"):
                    self.assertEqual(os.environ.get(key), env.get(key), key)
        verify.assert_called_once()
        self.assertTrue(tools.call_args.kwargs["offline"])
        report = json.loads(stdout.getvalue())
        self.assertEqual(report["webviewCredits"]["apk"], "/product/app/webview/webview.apk")
        self.assertEqual(report["webviewCredits"]["entries"], 3)
        self.assertNotIn("sdkPayload", report)
        return report

    def test_webview_credits_use_the_verified_product_and_original_output_path(self):
        output = self.fs.resolve() / "credits.bin"
        report = self.webview_report("--webview-credits", output.name)
        self.assertEqual(report["webviewCredits"]["output"], str(output))
        self.assertEqual(output.read_bytes(), CREDITS)
        self.assertNotIn("supplementalNotices", report)

    def test_supplemental_notices_match_the_image_and_only_the_named_files(self):
        output = self.fs.resolve() / "review"
        report = self.webview_report("--supplemental-notices", output.name)
        self.assertEqual(report["supplementalNotices"], str(output / "manifest.json"))
        self.assertEqual(report["webviewCredits"]["output"], str(output / "webview-credits.bin"))
        manifest = json.loads((output / "manifest.json").read_bytes())
        self.assertEqual(manifest["identity"], notices.compare.identity(self.fs / "images"))
        self.assertEqual(manifest["identity"], report["identity"])
        self.assertEqual(manifest["webviewCredits"], report["webviewCredits"] | {"output": "webview-credits.bin"})
        self.assertIn("review only", manifest["scope"])
        expected = {name: (ROOT / name).read_bytes() for name in (
            "Android/GuestService/LICENSE", "Android/GuestService/NOTICE",
            "ThirdParty/Android/Protobuf/LICENSE",
            "ThirdParty/Android/Protobuf/LICENSE-APACHE", "ThirdParty/Android/Protobuf/NOTICE",
            "ThirdParty/Android/libfuse/LICENSE", "ThirdParty/Android/libfuse/LGPL2.txt",
            "ThirdParty/Android/libfuse/NOTICE", "ThirdParty/Android/Composer/NOTICE", "ThirdParty/Android/FEC/NOTICE",
            "ThirdParty/Android/Fonts/NOTICE", "ThirdParty/Android/Fonts/Roboto-OFL.txt",
            "ThirdParty/Android/Boot.md",
            "ThirdParty/Android/Kernel/COPYING", "ThirdParty/Android/Kernel/NOTICE",
            "ThirdParty/Android/Kernel/LICENSES/preferred/GPL-2.0",
            "ThirdParty/Android/Kernel/LICENSES/exceptions/Linux-syscall-note",
            "ThirdParty/Android/Kernel/Microdroid/GPL-2.0", "ThirdParty/Android/Kernel/virtio-media/LICENSE",
            "ThirdParty/Android/Microdroid/LLVM/NOTICE",
            "ThirdParty/Android/Microdroid/strace/COPYING",
            "ThirdParty/Android/Microdroid/strace/CREDITS",
            "ThirdParty/Android/Microdroid/strace/NOTICE",
            "ThirdParty/Android/Microdroid/e2fsprogs/CREDITS",
            "ThirdParty/Android/Microdroid/e2fsprogs/ERROR-TABLES",
            "ThirdParty/Android/Microdroid/e2fsprogs/NOTICE",
            "ThirdParty/Android/Microdroid/e2fsprogs/lib/et/com_right.NOTICE",
            "ThirdParty/Android/Microdroid/e2fsprogs/lib/uuid/COPYING",
            "ThirdParty/Android/Microdroid/FUSE/NOTICE",
            "ThirdParty/Android/Microdroid/Rust/protobuf/NOTICE",
            "ThirdParty/Android/Microdroid/Rust/shared_child/NOTICE",
            "ThirdParty/Android/Microdroid/Rust/zip/NOTICE",
            "ThirdParty/Android/WebView/NOTICE",
            "ThirdParty/Android/WebView/Rust/better_any/LICENCE-Apache",
            "ThirdParty/Android/WebView/Rust/better_any/NOTICE",
            "ThirdParty/Android/WebView/V8/NOTICE",
            "ThirdParty/Android/WebView/V8/glibc/LICENSE",
            "ThirdParty/Android/WebView/V8/utf8-decoder/LICENSE",
            "ThirdParty/Android/Terminal/NOTICE", "ThirdParty/Android/Terminal/AVF/NOTICE",
            "ThirdParty/Android/Terminal/Frameworks/NOTICE",
            "ThirdParty/Android/Terminal/LLVM/NOTICE", "ThirdParty/Android/Terminal/Native/NOTICE",
            "ThirdParty/Android/Terminal/Rust/COPYRIGHT-library.html",
            "ThirdParty/Android/Terminal/Rust/NOTICE",
            "ThirdParty/Android/Terminal/Rust/Unicode-3.0.txt",
            "ThirdParty/Android/Terminal/Rust/compiler-builtins/LICENSE.txt",
            "ThirdParty/Android/Terminal/Rust/compiler-builtins/libm/LICENSE.txt",
            "ThirdParty/Android/Terminal/Rust/crates/NOTICE",
            "ThirdParty/Android/Terminal/Weston/COPYING", "ThirdParty/Android/Terminal/musl/COPYRIGHT",
            "ThirdParty/Android/Terminal/musl/NOTICE",
            "ThirdParty/Android/U-Boot/LICENSE", "ThirdParty/Android/U-Boot/Licenses/README",
            "ThirdParty/Android/U-Boot/Licenses/Exceptions", "ThirdParty/Android/U-Boot/Licenses/gpl-2.0.txt",
            "ThirdParty/Android/U-Boot/Licenses/bsd-2-clause.txt", "ThirdParty/Android/U-Boot/Licenses/bsd-3-clause.txt",
            "ThirdParty/Android/U-Boot/Licenses/lgpl-2.1.txt", "ThirdParty/Android/U-Boot/Licenses/mit.txt",
            "ThirdParty/Android/U-Boot/dtc/BSD-2-Clause", "ThirdParty/Android/U-Boot/dtc/README.license",
            "ThirdParty/Android/U-Boot/libxbc/COPYING", "ThirdParty/Android/U-Boot/NOTICE")}
        expected["webview-credits.bin"] = CREDITS
        self.assertEqual({p.relative_to(output).as_posix() for p in output.rglob("*") if p.is_file()},
                         expected.keys() | {"manifest.json"})
        self.assertIn("17174557", manifest["scope"])
        self.assertEqual(manifest["files"], {name: {"sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)}
                                             for name, data in expected.items()})
        for name, data in expected.items():
            self.assertEqual((output / name).read_bytes(), data)
        android = output / "ThirdParty/Android"
        for name in ("libfuse/LGPL2.txt", "U-Boot/Licenses/lgpl-2.1.txt"):
            self.assertEqual((android / name).read_bytes().count(b"\f"), 9)
        for name in ("Kernel/LICENSES/preferred/GPL-2.0", "Kernel/Microdroid/GPL-2.0"):
            self.assertEqual((android / name).read_bytes().count(b"\f"), 5)
        for name in ("Kernel/LICENSES/exceptions/Linux-syscall-note", "U-Boot/Licenses/Exceptions"):
            self.assertTrue((android / name).read_bytes().endswith(b"\n\n"))

    def test_guest_credit_in_soong_inputs_and_supplemental_export(self):
        self.webview_report("--supplemental-notices", "review")
        guest = self.fs / "review/Android/GuestService"
        self.assertEqual((guest / "LICENSE").read_bytes(), (ROOT / "LICENSE").read_bytes())
        self.assertTrue((guest / "NOTICE").is_file(), guest / "NOTICE")
        notice = (guest / "NOTICE").read_bytes()
        self.assertEqual(notice.partition(b"\n\n")[0], (ROOT / "NOTICE").read_bytes().partition(b"\n\n")[0])
        for name in (b"EmulatteGuestService.apk", b"EmulatteLogReader.apk", b"libplayerguest_jni.so"):
            self.assertIn(name, notice)
        bp = (ROOT / "Android/GuestService/Android.bp").read_text()
        self.assertIn('default_applicable_licenses: ["player_guest_service_license"]', bp)
        self.assertRegex(bp, r'license_text:\s*\[\s*"LICENSE",\s*"NOTICE",?\s*\]')

    def test_webview_supplements_preserve_missing_text_and_placeholders(self):
        self.webview_report("--supplemental-notices", "review")
        webview = self.fs / "review/ThirdParty/Android/WebView"
        credit = (webview / "NOTICE").read_text(encoding="utf-8")
        self.assertIn("Copyright © 2004-2025 Unicode, Inc.", credit)
        self.assertIn("copyright © <year> The FreeType", credit)
        self.assertNotIn("\ufffd", credit)
        crate = webview / "Rust/better_any"
        notice = (crate / "NOTICE").read_text(encoding="utf-8")
        licence = (crate / "LICENCE-Apache").read_bytes()
        self.assertIn("better_any 0.2.1", notice)
        self.assertIn(hashlib.sha256(licence).hexdigest(), notice)
        self.assertIn(b"Copyright [yyyy] [name of copyright owner]", licence)

    def test_font_credits_match_the_installed_faces_and_roboto_licence(self):
        fonts = ROOT / "ThirdParty/Android/Fonts"
        blocks = (fonts / "NOTICE").read_text(encoding="utf-8").strip().split("\n\n")
        # Each regular file in build 17174557 has one copyright statement
        # across all its faces. The two DroidSans names are links.
        rows = {}
        family = None
        for block in blocks:
            credit, *names = block.splitlines()
            if credit in ("Apache License, Version 2.0", "SIL Open Font License, Version 1.1"):
                family = "Apache" if credit.startswith("Apache") else "OFL"
            elif family:
                for name in names:
                    name = name.strip()
                    self.assertNotIn(name, rows)
                    rows[name] = f"{family}\t{name}\t{credit}\n"
        self.assertEqual(len(rows), 206)
        data = "".join(sorted(rows.values())).encode()
        self.assertEqual(hashlib.sha256(data).hexdigest(),
                         "14901b620dbf16ae576d8aa883ef4d3678f011fd490f81a287ba998a62976d64")
        licence = (fonts / "Roboto-OFL.txt").read_bytes()
        roboto = licence.splitlines()[0].decode()
        self.assertEqual(rows["Roboto-Regular.ttf"], f"OFL\tRoboto-Regular.ttf\t{roboto}\n")
        self.assertIn(b"SIL OPEN FONT LICENSE Version 1.1", licence)

    def test_composer_notice_preserves_the_source_credits_and_terms(self):
        data = (ROOT / "ThirdParty/Android/Composer/NOTICE").read_bytes()
        # Each group lists the paths that share the next header. Hash each
        # path, a newline and its original header in source path order.
        blocks = data.split(b"\n\n")
        for prefix, count, digest in (
            (b"src/", 37, "8fd680e93f23975ede8f5db3e9d4fa75cae3de1de9d788ade9517c5bf1edb990"),
            (b"source/", 6, "d4f1b3242e2dc3e3b6da547810abebcb4a9f6cb141818b121e07d62a1b2b76d3"),
            (b"external/", 6, "0b6206fd28f8ce85e9a885ac9804b39425a83c3235cb4110b98cf7322934c196"),
        ):
            with self.subTest(prefix=prefix):
                rows = []
                for paths, header in zip(blocks, blocks[1:]):
                    if paths.startswith(prefix):
                        rows.extend(path + b"\n" + header + b"\n" for path in paths.splitlines())
                self.assertEqual(len(rows), count)
                self.assertEqual(hashlib.sha256(b"".join(sorted(rows))).hexdigest(), digest)

        for source, size, digest in (
            (b"LICENSE (MIT text)", 1083, "57c213850a25463f3e103225e89e02ff59d07b83741cfeff9fd238b043187278"),
            (b"vk_dispatch_table.c", 1152, "a7027d48c41bf381cea654ceb16d7db5575644cc385237ae07562b83e0de38ae"),
            (b"LICENSE", 1506, "2b2cc1180c7e6988328ad2033b04b80117419db9c4c584918bbb3cfec7e9364f"),
        ):
            with self.subTest(source=source):
                text = data.split(b"\n" + source + b"\n\n", 1)[1][:size]
                self.assertEqual(hashlib.sha256(text).hexdigest(), digest)

    def test_fec_notice_preserves_the_source_credits_and_terms(self):
        data = (ROOT / "ThirdParty/Android/FEC/NOTICE").read_bytes()
        for source, size, digest in (
            (b"libfec/NOTICE", 513, "eeef1932dd77b2559b94564e5e5fdaf06aca879e61f2f9df89d95c2406797b0f"),
            (b"README", 205, "437482f60d6cf3fc63f0cee84023d9ed82c059b27b496829662311ea867df780"),
            (b"encode_rs_char.c", 142, "bc9a648f4493ad38c3d4b35f4cb9c0a56b9cd591ed06e7c141ca125d261a8fa6"),
            (b"decode_rs_char.c", 183, "ed5cd5a15c53a6a8c36bee280146bb91d21556b6064efdbfabe1609eb117407e"),
            (b"rs-common.h", 180, "8a1d93db501983b6cdab74d5cb9d90ef8d870d463bfa420f8d09119d57e82aab"),
            (b"libavb/libavb.h", 1142, "7bae87a9884f66138b93a07ad17e85575f475a86f6b63cb08bedc511298db60a"),
            (b"libavb/avb_version.h", 1142, "f619f7b3943de86b5dc58f97110746fddf6b6a995be29e6dc727adc1084612c2"),
            (b"libavb/boringssl/sha.c", 1142, "f463198a05f8a7f61b3248134e546ed61ba3f28481f5d3f734a45b5b055d472b"),
            (b"libavb/boringssl/mldsa.c", 1142, "09c4ff7eb4c9c07485e4d2ab3238ef13730737ec651a8c111f70dd9dffd5949e"),
            (b"external/avb/LICENSE", 1415, "aca297b8fd3a43e3bb200f1e2e043c0db6c897325f5ff7f23f7530302a6bf713"),
        ):
            with self.subTest(source=source):
                header = data.split(b"\n" + source + b"\n\n", 1)[1][:size]
                self.assertEqual(hashlib.sha256(header).hexdigest(), digest)

    def test_terminal_notice_preserves_the_guest_path_unit_header(self):
        data = (ROOT / "ThirdParty/Android/Terminal/NOTICE").read_bytes()
        header = b"root_files/etc/systemd/system/ttyd_vsock_bridge.path\n"
        start = data.index(header) + len(header)
        notice = data[start:data.index(b"\n\n", start) + 1]
        self.assertEqual(hashlib.sha256(notice).hexdigest(),
                         "8489e404c9870601301717f2423d430304ae6025a191a58c46709c6c512c845a")

    def test_terminal_notices_preserve_native_source_headers(self):
        root = ROOT / "ThirdParty/Android/Terminal"
        native = (root / "Native/NOTICE").read_bytes()
        llvm = (root / "LLVM/NOTICE").read_bytes()
        for data, source, size, digest in (
            (native, b"system/core/libcutils/sockets.cpp", 1398,
             "94bfaa113c0abdbcc9c5a3e84d0899514cf4d48228d603da40eb83a43ebcfc8e"),
            (native, b"bionic/libc/bionic/execinfo.cpp", 1398,
             "e62a242304a0b3a78227d9ebac5625cf611cb68136a7181ed2109b274dd47d82"),
            (native, b"bionic/libc/upstream-openbsd/lib/libc/net/base64.c", 2274,
             "fdffb353ff69bcd719b5a5e4ada064610ba285c4bcefc8c70a6b6743b36ff24f"),
            (native, b"bionic/libc/private/ScopedFd.h", 1398,
             "ced653068eb97c4fab8d4553bdda17fe6220a9e1deae0d7ba3fcd52f1f216884"),
            (native, b"external/musl/android/relinterp.c", 1398,
             "981e7f9ccad23d2ab272322c8167967a43dbcb7e1bb0dd75420a48aee61d42bc"),
            (native, b"frameworks/native/libs/binder/ndk/NOTICE", 10689,
             "3c892bf5c5ea4bc860eee7aff856e6716d27c6841732e08fec4a88c4b276978d"),
            (llvm, b"libcxx/src/ryu/d2s.cpp", 1958,
             "63d2aed9d127212bf9e83c20da1a54f7829ae3ab239a3aa9eca0e3e9e43c603e"),
        ):
            with self.subTest(source=source):
                header = data.split(source + b"\n\n", 1)[1][:size]
                self.assertEqual(hashlib.sha256(header).hexdigest(), digest)

    def test_microdroid_runtime_credits_match_llvm_and_the_ndk(self):
        android = ROOT / "ThirdParty/Android"
        data = (android / "Microdroid/LLVM/NOTICE").read_bytes()
        for name in (b"libc++.so", b"libclang_rt.hwasan-aarch64-android.so", b"Android/GuestService/LICENSE",
                     b"ThirdParty/Android/Terminal/LLVM/NOTICE", b"ThirdParty/Android/Terminal/Native/NOTICE"):
            self.assertIn(name, data)

        # Rebuild the NDK's 2013 and 2015 BSD notices with the shared 2012 terms.
        native = (android / "Terminal/Native/NOTICE").read_bytes()
        header = native.split(b"bionic/libc/bionic/execinfo.cpp\n\n/*\n", 1)[1].split(b" */\n", 1)[0]
        terms = b"\n".join(line[3:] for line in header.split(b"\n")[2:])
        for source, size, suffix, digest in (
            (b"libunwind/src/dwarf2.h", 184, b"",
             "fafb5b06875ff03507f57a82f96a38215af9e37a8e828bdf7bbe9500b26a87fc"),
            (b"crtend_so.S", 72, terms,
             "ad5c1daaf01a1c7cc4304af52354f32a3a90f6b0a47caf4c782e930a1850fed3"),
            (b"crtbrand.S", 72, terms,
             "92e9caff08eb254f5bc310008487e53d569a49752c633f0ee5d726d15f4caf87"),
            (b"pthread_atfork.h", 577, b"",
             "48498518edab7c8c1d85427b75fee05df56a8287f8eb573a46c4ce0289f2c1b0"),
            (b"bionic_asm_arm64.h", 1583, b"",
             "930ba474337c498c475678847f5a15f8862cbe53c6b06ada3465cca80d70c91f"),
        ):
            with self.subTest(source=source):
                credit = data.split(source + b"\n\n", 1)[1][:size]
                self.assertEqual(hashlib.sha256(credit + suffix).hexdigest(), digest)

    def test_terminal_musl_notices_preserve_the_original_source_terms(self):
        data = (ROOT / "ThirdParty/Android/Terminal/musl/NOTICE").read_bytes()
        # The copyright summary omits the full terms, including a second
        # notice partway through the source for crypt_md5.
        for source, size, digest in (
            (b"android/strtol_l.c", 1398, "ee74dfcc5ad84b6c197d61582232902982a83c43350c36cafd7c3decfbd1fb37"),
            (b"src/crypt/crypt_des.c", 1929, "3e4472829fbc6c659692faf5df7082a846c3df38ecae54f50b6f89c4f8607a6a"),
            (b"src/crypt/crypt_md5.c", 1359, "ec76f896119830b6adebcc34e3b0cddb819342280a28187389e0fe2c5096c491"),
            (b"src/regex/regcomp.c", 1445, "a86da02f4ef9eb42e9062ef35d89802c23ac8efb392440085763810cd9320fb1"),
            (b"src/math/__cos.c", 381, "16cd38a2d4dd0bf4b8a51ab4bd8779856a38d7ac96d4f8a3b092d8c707b0a021"),
        ):
            with self.subTest(source=source):
                header = data.split(source + b"\n\n", 1)[1][:size]
                self.assertEqual(hashlib.sha256(header).hexdigest(), digest)
        self.assertIn(b"Copyright (c) 2012-2020, Arm Limited.", data)

    def test_guest_credits_preserve_separate_licences_and_attributions(self):
        root = ROOT / "ThirdParty/Android/Terminal/Rust"
        runtime = (root / "NOTICE").read_bytes()
        self.assertIn(b"Copyright 2015 Andrew Gallant, bluss and Nicolas Koch", runtime)
        self.assertIn(b"Copyright (c) 2016 Amanieu d'Antras", runtime)
        self.assertIn(b"Copyright (c) 2014 Alex Crichton", runtime)
        self.assertIn(b"LLVM-exception", (root / "compiler-builtins/LICENSE.txt").read_bytes())
        crates = (root / "crates/NOTICE").read_bytes()
        queue = crates.split(b"crates/futures-channel/LICENSE-BSD-2-Clause\n\n", 1)[1]
        queue = queue.split(b"\ncrates/zerocopy/LICENSE-BSD\n", 1)[0]
        self.assertEqual(hashlib.sha256(queue).hexdigest(),
                         "644159c9763b40492e346c18657888b31050e903ea6d663dd8ca8a0f33f64387")
        for year in (2018, 2022, 2023, 2024, 2025):
            self.assertIn(f"Copyright {year} The Fuchsia Authors".encode(), crates)
        for year in ("2014", "2015", "2014-2015"):
            self.assertIn(f"Copyright {year} The Rust Project Developers. See the COPYRIGHT".encode(), crates)
        self.assertIn(b"Copyright 2019 fsyncd, Berlin, Germany.\n"
                      b"Additional material Copyright the Rust project and it's contributors.", crates)
        self.assertIn(b"Copyright (c) 2020 Gilad Naaman, Ralf Jung", crates)
        self.assertIn(b"Copyright 2020, Ashish Myles (maintainer) and contributors.", crates)
        self.assertEqual(crates.count(b"Copyright (c) Hanno Braun and contributors"), 2)

    def test_bootloader_notices_preserve_the_sparse_image_licence_verbatim(self):
        data = (ROOT / "ThirdParty/Android/U-Boot/NOTICE").read_bytes()
        # lib/image-sparse.c in U-Boot 9d63f7b17f69 explicitly forbids editing this notice.
        header = b"\nlib/image-sparse.c\n\n"
        start = data.index(header) + len(header)
        notice = data[start:data.index(b"*/\n", start) + 3]
        self.assertEqual(hashlib.sha256(notice).hexdigest(),
                         "66513d79868f01529373e08e424efcdb5936426a03919ec42c607f167107264c")

    def test_bootloader_credits_cover_the_linked_libraries(self):
        root = ROOT / "ThirdParty/Android/U-Boot"
        data = (root / "NOTICE").read_bytes()
        self.assertIn(b"boot/android_bootloader.c\ncmd/boot_android.c\n", data)
        self.assertIn(b"lib/lz4_wrapper.c\n\n// SPDX-License-Identifier: GPL 2.0+ OR BSD-3-Clause\n"
                      b"/*\n * Copyright 2015 Google Inc.", data)
        self.assertIn(b"Copyright (C) 1995-1998 Mark Adler", data.split(b"\nlib/crc32.c\n")[1])
        dtc = data.split(b"\nplatform/external/dtc at ")[1]
        self.assertIn(b"Copyright 2012 Kim Phillips, Freescale Semiconductor.", dtc)
        self.assertIn(b"dtc/BSD-2-Clause", dtc)
        self.assertIn(b"COPYRIGHT HOLDER", (root / "dtc/BSD-2-Clause").read_bytes())

    def test_supplemental_notices_require_a_new_directory_outside_the_image_and_checkout(self):
        images = self.fs / "images"
        images.mkdir()
        alias = self.fs / "alias"
        alias.symlink_to(images, target_is_directory=True)
        existing = self.fs / "existing"
        existing.mkdir()
        link = self.fs / "link"
        link.symlink_to(self.fs / "missing")
        for output in (images / "review", alias / "review", ROOT / "review", existing, link):
            with self.subTest(output=output), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                notices.main([str(images), "--supplemental-notices", str(output)])
            self.assertEqual(error.exception.code, 2)
        self.assertTrue(link.is_symlink())
        self.assertEqual(list(existing.iterdir()), [])

    def test_changed_licence_leaves_no_partial_review_or_staging_directory(self):
        for name in ("Android/GuestService/NOTICE",
                     "ThirdParty/Android/Protobuf/NOTICE", "ThirdParty/Android/libfuse/NOTICE",
                     "ThirdParty/Android/Composer/NOTICE", "ThirdParty/Android/FEC/NOTICE",
                     "ThirdParty/Android/Fonts/NOTICE", "ThirdParty/Android/Fonts/Roboto-OFL.txt",
                     "ThirdParty/Android/Kernel/NOTICE", "ThirdParty/Android/U-Boot/Licenses/gpl-2.0.txt",
                     "ThirdParty/Android/Terminal/NOTICE", "ThirdParty/Android/Terminal/AVF/NOTICE",
                     "ThirdParty/Android/Terminal/Weston/COPYING", "ThirdParty/Android/Terminal/musl/COPYRIGHT",
                     "ThirdParty/Android/Terminal/musl/NOTICE",
                     "ThirdParty/Android/Terminal/Frameworks/NOTICE", "ThirdParty/Android/Terminal/Rust/NOTICE",
                     "ThirdParty/Android/Terminal/LLVM/NOTICE", "ThirdParty/Android/Terminal/Native/NOTICE",
                     "ThirdParty/Android/Microdroid/LLVM/NOTICE",
                     "ThirdParty/Android/Microdroid/strace/COPYING",
                     "ThirdParty/Android/Microdroid/strace/CREDITS",
                     "ThirdParty/Android/Microdroid/strace/NOTICE",
                     "ThirdParty/Android/Microdroid/e2fsprogs/CREDITS",
                     "ThirdParty/Android/Microdroid/e2fsprogs/ERROR-TABLES",
                     "ThirdParty/Android/Microdroid/e2fsprogs/NOTICE",
                     "ThirdParty/Android/Microdroid/e2fsprogs/lib/et/com_right.NOTICE",
                     "ThirdParty/Android/Microdroid/e2fsprogs/lib/uuid/COPYING",
                     "ThirdParty/Android/Microdroid/FUSE/NOTICE",
                     "ThirdParty/Android/Microdroid/Rust/protobuf/NOTICE",
                     "ThirdParty/Android/Microdroid/Rust/shared_child/NOTICE",
                     "ThirdParty/Android/Microdroid/Rust/zip/NOTICE",
                     "ThirdParty/Android/WebView/NOTICE",
                     "ThirdParty/Android/WebView/Rust/better_any/LICENCE-Apache",
                     "ThirdParty/Android/WebView/Rust/better_any/NOTICE",
                     "ThirdParty/Android/WebView/V8/NOTICE",
                     "ThirdParty/Android/WebView/V8/glibc/LICENSE",
                     "ThirdParty/Android/WebView/V8/utf8-decoder/LICENSE",
                     "ThirdParty/Android/Terminal/Rust/crates/NOTICE",
                     "ThirdParty/Android/Terminal/Rust/compiler-builtins/LICENSE.txt",
                     "ThirdParty/Android/U-Boot/dtc/BSD-2-Clause", "ThirdParty/Android/U-Boot/dtc/README.license",
                     "ThirdParty/Android/U-Boot/NOTICE", "ThirdParty/Android/U-Boot/libxbc/COPYING"):
            self.assertIn(name, notices.SUPPLEMENTS)
            with self.subTest(name=name), patch.dict(notices.SUPPLEMENTS, {name: "0" * 64}):
                with self.assertRaisesRegex(ValueError, name):
                    self.webview_report("--supplemental-notices", "review")
                self.assertFalse((self.fs / "review").exists())
                self.assertEqual(list(self.fs.glob(".notices-*")), [])

    def test_missing_supplement_stops_the_export(self):
        checkout = self.fs.resolve() / "checkout"
        for name in notices.SUPPLEMENTS:
            put(checkout / name, (ROOT / name).read_bytes())
        for name in ("ThirdParty/Android/Composer/NOTICE",
                     "ThirdParty/Android/Kernel/LICENSES/exceptions/Linux-syscall-note"):
            with self.subTest(name=name), patch.object(notices, "CHECKOUT", checkout):
                (checkout / name).unlink()
                with self.assertRaisesRegex(FileNotFoundError, name):
                    self.webview_report("--supplemental-notices", "review")
                self.assertFalse((self.fs / "review").exists())
                self.assertEqual(list(self.fs.glob(".notices-*")), [])
                put(checkout / name, (ROOT / name).read_bytes())

    def test_linked_licence_directory_is_rejected_even_if_the_bytes_match(self):
        checkout = self.fs / "checkout"
        checkout.mkdir()
        (checkout / "Android").symlink_to(ROOT / "Android", target_is_directory=True)
        with patch.object(notices, "CHECKOUT", checkout), self.assertRaisesRegex(ValueError, "GuestService/LICENSE"):
            self.webview_report("--supplemental-notices", "review")
        self.assertFalse((self.fs / "review").exists())

    def test_a_directory_created_during_the_scan_is_not_replaced(self):
        output = self.fs / "review"

        def identify(folder):
            output.mkdir(exist_ok=True)
            return "same"

        with patch.object(notices.compare, "identity", side_effect=identify), self.assertRaises(FileExistsError):
            self.webview_report("--supplemental-notices", "review")
        self.assertEqual(list(output.iterdir()), [])
        self.assertEqual(list(self.fs.glob(".notices-*")), [])

    def test_changed_images_stop_the_export(self):
        with patch.object(notices.compare, "identity", side_effect=["original", "changed"]), \
                self.assertRaisesRegex(ValueError, "release images changed"):
            self.webview_report("--supplemental-notices", "review")
        self.assertFalse((self.fs / "review").exists())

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
