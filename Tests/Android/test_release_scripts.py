"""Runs the release scripts on any system, with stand-ins for the macOS tools.

This shows what the scripts do with an answer. It doesn't show that codesign,
spctl and the rest give that answer. Only a Mac can.
"""

import importlib.util
import os
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RELEASE = ROOT / "Tools/Release"
SOURCES = ROOT / "Tools/Engine/renderer.sources"
SPEC = importlib.util.spec_from_file_location("check_licenses", RELEASE / "check-licenses.py")
check_licenses = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_licenses)

LIBRARIES = ("libgfxstream_backend", "libvulkan", "libMoltenVK", "libVkLayer_avo_native_astc")
TOOLS = ("codesign", "ditto", "hdiutil", "lipo", "otool", "plutil", "spctl", "stat", "uname", "xattr", "xcrun", "xmllint", "xxd")
# Answers come from files in $STUBS.
STUB = r"""#!/bin/sh
for last; do :; done
file=${last##*/}
case ${0##*/} in
    xxd) od -An -tx1 | tr -d ' \n' ;;
    stat) echo 600 ;;
    uname) echo Darwin arm64 ;;
    ditto) cp -R "$1" "$2" ;;
    hdiutil)
        if [ "$1" = create ]; then echo image > "$last"; fi
        if [ "$1" = verify ] && [ -e "$STUBS/race" ]; then echo other > "$(cat "$STUBS/race")"; fi ;;
    spctl)
        if [ "$1" = --status ]; then cat "$STUBS/gatekeeper"; exit; fi
        cat "$STUBS/verdict" >&2
        grep -q accepted "$STUBS/verdict" ;;
    xcrun) test -e "$STUBS/stapled" ;;
    codesign)
        if [ -e "$STUBS/$file.unsigned" ]; then echo 'code object is not signed at all' >&2; exit 1; fi
        case "$*" in
            *--entitlements*) if [ -e "$STUBS/$file.entitlements" ]; then cat "$STUBS/$file.entitlements"; fi ;;
            -dvv*) echo "Identifier=$file" >&2; cat "$STUBS/signature" >&2 ;;
        esac ;;
    otool)
        case $1 in
            -arch) if [ ! -e "$STUBS/$file.old" ]; then printf 'cmd LC_BUILD_VERSION\n minos 15.0\n'; fi ;;
            -l) while read -r path; do printf 'cmd LC_RPATH\n path %s (offset 12)\n' "$path"; done < "$STUBS/rpaths" ;;
            -D) printf '%s:\n@rpath/%s\n' "$last" "$file" ;;
            -L) while read -r path; do printf '\t%s (compatibility version 1.0.0)\n' "$path"; done < "$STUBS/libraries" ;;
        esac ;;
    plutil)
        # plutil reports a missing key on standard output.
        python3 -I -c '
import plistlib, sys
value = plistlib.load(open(sys.argv[2], "rb")).get(sys.argv[1])
if value is None: sys.exit(print("Could not extract value, error: No value at that key path") or 1)
print(str(value).lower() if isinstance(value, bool) else value)' "$2" "$last" ;;
esac
"""


def write(path, data="text"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data if isinstance(data, bytes) else data.encode())


def write_engine(path, answer="avo-vmm 0.1.0 release"):
    """Starts like a Mach-O file. The system can't load it, so the shell runs the rest."""
    write(path, bytes.fromhex("cffaedfe") + b"\necho $0 >> \"$STUBS/ran\"\n[ \"$1\" = --version ] && echo " + answer.encode())
    path.chmod(0o755)


def make_licences(folder):
    for name in ("LICENSE", "NOTICE", "LICENSE-BSD-3-Clause", "README.md"):
        write(folder / "Engine/avo" / name)
    write(folder / "Engine/crates/libc-0.2.1/LICENSE-MIT")
    write(folder / "Engine/rust/COPYRIGHT.html")
    write(folder / "Engine/rust/vendor/addr2line-0.1.0/LICENSE-MIT")
    write(folder / "Engine/INDEX.txt", "\n".join([
        "crates/ covers the Cargo dependencies", "libc-0.2.1    MIT    crates.io", "",
        "These notices cover installed target libraries", "COPYRIGHT.html", "addr2line-0.1.0", ""]))
    index = ["Licence directory and source revision"]
    for line in SOURCES.read_text().splitlines():
        directory, repository, revision = line.split()[:3]
        index.append("%s/  %s@%s" % (directory, repository, revision))
        write(folder / "Renderer" / directory / "LICENSE")
    for name in getattr(check_licenses, "BORROWED", ()):
        write(folder / "Renderer" / name)
    for name in ("INDEX.txt", "loader/cJSON-LICENSE", "source-notices.txt", "copyright-holders.txt", "avo/NOTICE"):
        write(folder / "Renderer" / name, "\n".join(index) + "\n")


class ScriptCase(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name).resolve()
        self.stubs, self.bin = self.folder / "stubs", self.folder / "bin"
        self.home = self.folder / "home"
        self.home.mkdir()
        self.app = self.folder / "Emulatte.app"
        write(self.bin / "tool", STUB)
        (self.bin / "tool").chmod(0o755)
        for name in TOOLS:
            (self.bin / name).symlink_to("tool")
        self.answer("signature", "CodeDirectory v=20500 flags=0x10002(adhoc,runtime)\nSignature=adhoc\n")
        self.answer("verdict", "rejected\n")
        self.answer("gatekeeper", "assessments enabled\n")
        self.answer("rpaths", "/usr/lib/swift\n@loader_path\n@executable_path/../Frameworks\n")
        self.answer("libraries", "/usr/lib/libSystem.B.dylib\n")

    def answer(self, name, text):
        write(self.stubs / name, text)

    def run_script(self, name, *arguments):
        environment = {
            "PATH": "%s:%s" % (self.bin, os.environ["PATH"]), "HOME": str(self.home), "STUBS": str(self.stubs)}
        return subprocess.run(
            ["bash", str(RELEASE / name), *map(str, arguments)], env=environment, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)

    def info(self, **changes):
        path = self.app / "Contents/Info.plist"
        info = plistlib.loads(path.read_bytes())
        info.update(changes)
        path.write_bytes(plistlib.dumps({key: value for key, value in info.items() if value is not None}))

    def make_app(self):
        contents = self.app / "Contents"
        info = plistlib.loads((ROOT / "macOS/Bundle/Info.plist").read_bytes())
        write(contents / "Info.plist", plistlib.dumps(info))
        write(contents / "MacOS/Emulatte", bytes.fromhex("cffaedfe") + b"VK_ADD_LAYER_PATH")
        write_engine(contents / "Helpers/avo-vmm")
        for name in LIBRARIES:
            write(contents / "Frameworks" / (name + ".dylib"), bytes.fromhex("cffaedfe"))
        view = contents / "Resources/Renderer"
        for name in ("source.properties", "lib64/vulkan/MoltenVK_icd.json", "avo-layer/VkLayer_avo_native_astc.json"):
            write(view / name)
        for folder, name in zip(("lib64", "lib64/vulkan", "lib64/vulkan", "avo-layer"), LIBRARIES):
            up = "../" * (3 + folder.count("/"))
            (view / folder / (name + ".dylib")).symlink_to("%sFrameworks/%s.dylib" % (up, name))
        for name in ("LICENSE", "NOTICE", "AvoPackages/LICENSE", "AvoPackages/NOTICE", "AvoPackages/README.md"):
            write(contents / "Resources" / name)
        make_licences(contents / "Resources/Licenses")
        self.answer("Emulatte.entitlements", (RELEASE / "app.entitlements").read_text())
        self.answer("avo-vmm.entitlements", (RELEASE / "adhoc-engine.entitlements").read_text())

    def make_notarized(self):
        self.answer("signature", "\n".join([
            "CodeDirectory v=20500 flags=0x10000(runtime)", "Authority=Developer ID Application: Example (TEAM)",
            "Timestamp=1 Jan 2026", "TeamIdentifier=TEAM", ""]))
        self.answer("avo-vmm.entitlements", (RELEASE / "engine.entitlements").read_text())
        self.answer("verdict", "accepted\nsource=Notarized Developer ID\n")
        self.answer("stapled", "")


class VerifyTests(ScriptCase):
    def setUp(self):
        super().setUp()
        self.make_app()

    def fails(self, pattern, *arguments):
        result = self.run_script("verify.sh", *arguments, self.app)
        self.assertRegex(result.stdout, pattern)
        self.assertRegex(result.stdout, r"\d+ check\(s\) failed")
        self.assertEqual(result.returncode, 1)

    def test_good_apps_pass(self):
        result = self.run_script("verify.sh", self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.make_notarized()
        result = self.run_script("verify.sh", "--notarized", self.app)
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_entitlements_are_these_and_no_more(self):
        security = "com.apple.security."
        app = {security + "device.audio-input", security + "device.camera", security + "personal-information.location"}
        engine = {security + "device.audio-input", security + "hypervisor"}
        unsafe = {security + "cs.disable-library-validation"}
        for name, wanted in {
            "app": app, "engine": engine, "adhoc-app": app | unsafe, "adhoc-engine": engine | unsafe,
        }.items():
            with self.subTest(name):
                found = plistlib.loads((RELEASE / (name + ".entitlements")).read_bytes())
                self.assertEqual(found, dict.fromkeys(wanted, True))
        self.answer("Emulatte.entitlements", (RELEASE / "engine.entitlements").read_text())
        self.fails("MacOS/Emulatte: entitlements .*expected .*device.camera .*personal-information.location")

    def test_each_claim_fails_when_it_is_wrong(self):
        extra = (RELEASE / "adhoc-app.entitlements").read_text()
        cases = {
            "entitlements .*expected": lambda contents: self.answer("Emulatte.entitlements", extra),
            "no hardened runtime": lambda contents: self.answer("signature", "CodeDirectory flags=0x2(adhoc)\nSignature=adhoc\n"),
            "unexpected Mach-O": lambda contents: write(contents / "Resources/tool", bytes.fromhex("cffaedfe")),
            "links /opt/lib/a.dylib": lambda contents: self.answer("libraries", "/opt/lib/a.dylib\n"),
            "search path /opt": lambda contents: self.answer("rpaths", "/opt/lib\n"),
            "not a relative link": lambda contents: (contents / "Resources/link").symlink_to("/etc/hosts"),
            "LSFileQuarantineEnabled": lambda contents: self.info(LSFileQuarantineEnabled=True),
            "no licence text": lambda contents: (contents / "Resources/Licenses/Engine/crates/libc-0.2.1/LICENSE-MIT").unlink(),
        }
        for pattern, change in cases.items():
            with self.subTest(pattern):
                self.doCleanups()
                self.setUp()
                change(self.app / "Contents")
                self.fails(pattern)

    def test_paths_that_climb_out_of_the_bundle_fail(self):
        self.answer("rpaths", "@executable_path/../../../evil\n")
        self.fails("search path @executable_path/../../../evil is outside")
        self.answer("rpaths", "/usr/lib/swift\n")
        self.answer("libraries", "/usr/lib/../local/lib/a.dylib\n")
        self.fails("links /usr/lib/../local/lib/a.dylib")
        self.answer("libraries", "@executable_path/../Frameworks/libvulkan.dylib\n")
        self.answer("rpaths", "@executable_path/../Frameworks\n")
        result = self.run_script("verify.sh", self.app)
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_notarized_needs_a_ticket_and_gatekeeper(self):
        self.make_notarized()
        self.answer("gatekeeper", "assessments disabled\n")
        self.fails("Gatekeeper assessments are off", "--notarized")
        (self.stubs / "stapled").unlink()
        self.fails("no stapled ticket", "--notarized")

    def test_finds_the_home_folder_in_any_file(self):
        write(self.app / "Contents/Resources/Renderer/source.properties", "from %s/src" % self.home)
        self.fails("source.properties: contains a path into this user")
        write(self.app / "Contents/Resources/Renderer/source.properties")
        write(self.app / "Contents/Helpers/avo-vmm", bytes.fromhex("cffaedfe") + str(self.home).encode() + b"/src")
        self.fails("avo-vmm: contains a path into this user")

    def test_only_a_release_engine_passes(self):
        engine = self.app / "Contents/Helpers/avo-vmm"
        for answer in ("avo-vmm 0.1.0 developer", "", "avo-vmm 0.1.0 release developer"):
            with self.subTest(answer):
                write_engine(engine, answer)
                self.fails("avo-vmm is not a release engine")
        write_engine(engine)
        (self.stubs / "ran").unlink()
        self.answer("avo-vmm.unsigned", "")
        self.fails("so it was not run")
        self.assertFalse((self.stubs / "ran").exists())

    def test_package_refuses_a_developer_engine(self):
        write(self.app / "Contents/MacOS/Emulatte")
        (self.app / "Contents/MacOS/Emulatte").chmod(0o755)
        engine = self.folder / "Engine"
        write(engine / "licenses/INDEX.txt")
        for answer, pattern in (
            ("avo-vmm 0.1.0 developer", "is not a release engine"), ("avo-vmm 0.1.0 release", "The renderer is missing"),
        ):
            with self.subTest(answer):
                write_engine(engine / "avo-vmm", answer)
                result = self.run_script(
                    "package.sh", "--app", self.app, "--engine", engine, "--renderer", self.folder / "none",
                    "--output", self.folder / "out/Emulatte.app")
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(pattern, result.stdout)

    def test_a_missing_usage_text_fails(self):
        for key in (
            "NSMicrophoneUsageDescription", "NSCameraUsageDescription", "NSLocationUsageDescription",
            "NSLocalNetworkUsageDescription",
        ):
            with self.subTest(key):
                self.info(**{key: None})
                self.fails("Info.plist has no " + key)

    def test_a_bad_file_does_not_cut_the_report_short(self):
        self.answer("libvulkan.dylib.unsigned", "")
        self.fails("libvulkan.dylib: signature does not verify[^$]*Gatekeeper")
        (self.stubs / "libvulkan.dylib.unsigned").unlink()
        self.answer("libvulkan.dylib.old", "")
        self.fails("libvulkan.dylib: does not say which macOS it needs")
        (self.stubs / "libvulkan.dylib.old").unlink()
        self.info(LSMinimumSystemVersion=None)
        self.fails("Info.plist has no LSMinimumSystemVersion[^$]*Gatekeeper")

    def test_an_update_feed_needs_its_key(self):
        result = self.run_script("package.sh", "--sparkle", "x", "--feed-url", "https://updates.example/appcast.xml")
        self.assertEqual(result.returncode, 1)
        self.assertIn("--feed-url needs --update-public-key", result.stdout)
        safe = {
            "SUFeedURL": "https://updates.example/appcast.xml", "SUPublicEDKey": "key",
            "SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True}
        self.info(**safe)
        result = self.run_script("verify.sh", self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        for key, value, pattern in (
            ("SUFeedURL", "http://updates.example/appcast.xml", "does not use https"),
            ("SUPublicEDKey", None, "no SUPublicEDKey"), ("SURequireSignedFeed", None, "SURequireSignedFeed is not on"),
        ):
            with self.subTest(key):
                self.info(**{**safe, key: value})
                self.fails(pattern)


class LicenceTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        make_licences(self.folder)

    def test_a_missing_text_is_found(self):
        self.assertEqual(check_licenses.check(self.folder, SOURCES)[0], [])
        for name in (
            # Each of these holds other projects, whose licences must not count for it.
            "Renderer/mvk/LICENSE", "Renderer/gfxstream/LICENSE", "Renderer/mvk/External/SPIRV-Tools/LICENSE",
            "Renderer/gfxstream/third_party/astc-encoder/LICENSE", "Engine/rust/vendor/addr2line-0.1.0/LICENSE-MIT",
        ):
            with self.subTest(name):
                (self.folder / name).unlink(missing_ok=True)
                problems = check_licenses.check(self.folder, SOURCES)[0]
                self.assertEqual(len(problems), 1, problems)
                self.assertIn(name.rpartition("/")[0], problems[0])
                write(self.folder / name)

    def test_borrowed_code_matches_the_renderer_build(self):
        script = (ROOT / "Tools/Engine/build-renderer.sh").read_text()
        items = script.split("for item in ", 1)[1].split("; do", 1)[0].replace("\\\n", " ")
        copied = subprocess.check_output(["bash", "-c", "printf '%s\\n' " + items], text=True).split()
        sources = {line.split()[0] for line in SOURCES.read_text().splitlines()}
        nested = {item for item in copied if item.rpartition("/")[0] not in sources}
        self.assertEqual(nested, set(check_licenses.BORROWED))


class PublishTests(ScriptCase):
    def make_feed(self, text):
        write(self.folder / "releases/Emulatte-0.1.0.dmg")
        write(self.folder / "key")
        write(self.folder / "sparkle/generate_appcast", "#!/bin/sh\nfor last; do :; done\ncat > \"$last/appcast.xml\" <<'E'\n%s\nE\n" % text)
        (self.folder / "sparkle/generate_appcast").chmod(0o755)
        return self.run_script(
            "appcast.sh", "--sparkle-bin", self.folder / "sparkle", "--key-file", self.folder / "key",
            "--url-prefix", "https://updates.example/", self.folder / "releases")

    def test_the_feed_and_every_download_must_be_signed(self):
        download = '<enclosure url="a" sparkle:edSignature="b"/>'
        block = "\n<!-- sparkle-signatures:\nedSignature: c\nlength: 1\n-->"
        result = self.make_feed(download + block)
        self.assertEqual(result.returncode, 0, result.stdout)
        for text, pattern in ((download, "itself is not signed"), ('<enclosure url="a"/>' + block, "0 of 1 downloads")):
            with self.subTest(pattern):
                result = self.make_feed(text)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(pattern, result.stdout)

    def test_a_disk_image_that_was_not_moved_is_an_error(self):
        self.make_app()
        output = self.folder / "Emulatte-0.0.0.dmg"
        self.answer("race", str(output))
        result = self.run_script("dmg.sh", "--adhoc", self.app)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("Could not move the disk image", result.stdout)
        self.assertEqual(output.read_text(), "other\n")
        output.unlink()
        (self.stubs / "race").unlink()
        result = self.run_script("dmg.sh", "--adhoc", self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(output.read_text(), "image\n")


if __name__ == "__main__":
    unittest.main()
