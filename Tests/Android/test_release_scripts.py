"""Runs the release scripts on any system, with stand-ins for the macOS tools.

This shows what the scripts do with an answer. It doesn't show that codesign,
spctl and the rest give that answer. Only a Mac can.
"""

import base64
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
RELEASE = ROOT / "Tools/Release"
SOURCES = ROOT / "Tools/Engine/renderer.sources"
INVENTORY = SOURCES.with_name("renderer-licenses.sha256")
RENDERER_TEXTS = {name: digest for digest, name in
                  (line.split() for line in INVENTORY.read_text().splitlines()[1:])}
GFXSTREAM_PATCHES = sorted((SOURCES.parent / "renderer-patches").glob("[!.]*.patch"))
MVK_PATCHES = sorted((SOURCES.parent / "moltenvk-patches").glob("[!.]*.patch"))
GFXSTREAM_ID = hashlib.sha256(b"".join(p.read_bytes() for p in GFXSTREAM_PATCHES)).hexdigest()[:12]
MVK_ID = hashlib.sha256(b"".join(p.read_bytes() for p in MVK_PATCHES)).hexdigest()[:12]
PROPERTIES = "Pkg.BuildId=gfxstream-test.moltenvk-patches-%s.patches-%s\n" % (MVK_ID, GFXSTREAM_ID)
SPEC = importlib.util.spec_from_file_location("check_licenses", RELEASE / "check-licenses.py")
check_licenses = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_licenses)
SPEC = importlib.util.spec_from_file_location("extract_layer", RELEASE / "extract-layer.py")
extract_layer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(extract_layer)
SPEC = importlib.util.spec_from_file_location("avb_key", RELEASE / "avb-key.py")
avb_key = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(avb_key)
SPEC = importlib.util.spec_from_file_location("image_package", RELEASE / "image-package.py")
image_package = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(image_package)
sys.path.insert(0, str(ROOT / "Tests/Fixtures"))
import image_fixture

LIBRARIES = ("libgfxstream_backend", "libvulkan", "libMoltenVK", "libVkLayer_avo_native_astc")
LAYER = (RELEASE / "VkLayer_avo_native_astc.json").read_bytes().strip()
DRIVER = json.dumps({"file_format_version": "1.0.0", "ICD": {
    "library_path": "./libMoltenVK.dylib", "api_version": "1.4.0", "is_portability_driver": True}})
TOOLS = (
    "codesign", "ditto", "hdiutil", "install_name_tool", "lipo", "otool", "plutil", "spctl", "stat", "strip", "uname",
    "xattr", "xcrun", "xmllint", "xxd")
# Answers come from files in $STUBS.
STUB = r"""#!/bin/sh
for last; do :; done
file=${last##*/}
case ${0##*/} in
    xxd) od -An -tx1 | tr -d ' \n' ;;
    stat) echo 600 ;;
    uname) echo Darwin arm64 ;;
    ditto)
        while [ $# -gt 2 ]; do shift; done
        cp -R "$1" "$2" ;;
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
            --force*.app) python3 -I "$STUBS/seal.py" "$last" ;;
            --force*) ;;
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
        if [ "$1" = -replace ]; then
            python3 -I -c '
import plistlib, sys
key, kind, value, path = sys.argv[1:]
info = plistlib.load(open(path, "rb"))
info[key] = {"-bool": lambda v: v == "true", "-integer": int}.get(kind, str)(value)
plistlib.dump(info, open(path, "wb"))' "$2" "$3" "$4" "$last"
            exit
        fi
        if [ "$1" = -lint ]; then exit; fi
        # plutil reports a missing key on standard output.
        python3 -I -c '
import plistlib, sys
value = plistlib.load(open(sys.argv[2], "rb")).get(sys.argv[1])
if value is None: sys.exit(print("Could not extract value, error: No value at that key path") or 1)
print(str(value).lower() if isinstance(value, bool) else value)' "$2" "$last" ;;
esac
"""


# codesign lists every file that is there when it signs an app.
SEAL = """
import hashlib, pathlib, plistlib, sys
contents = pathlib.Path(sys.argv[1], "Contents")
files = {str(p.relative_to(contents)): {"hash2": hashlib.sha256(p.read_bytes()).digest()}
         for p in contents.rglob("*") if p.is_file() and not p.is_symlink() and "_CodeSignature" not in p.parts}
target = contents / "_CodeSignature/CodeResources"
target.parent.mkdir(exist_ok=True)
target.write_bytes(plistlib.dumps({"files2": files}))
"""


def make_key(bits=4096):
    return image_fixture.android_key(bits=bits)


KEY = make_key()
DIGEST = hashlib.sha256(KEY).hexdigest()
SEQUENCE, INDEX = 12, 1796428801
FLOORS = ("--min-image-sequence", SEQUENCE, "--min-rollback-index", INDEX)
RELEASE_FEATURES = "verified-boot min-rollback local-network-guard instance-state updates-in-place"


def write(path, data="text"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data if isinstance(data, bytes) else data.encode())


def write_engine(path, answer="avo-vmm 0.1.0 release", features="stats " + RELEASE_FEATURES, data=LAYER):
    """Starts like a Mach-O file. The system can't load it, so the shell runs the rest."""
    script = '\necho $0 >> "$STUBS/ran"\ncase $1 in --version) echo %s ;; --features) echo %s ;; esac\nexit\n' % (answer, features)
    write(path, bytes.fromhex("cffaedfe") + script.encode() + data)
    path.chmod(0o755)


def pin_digest(public):
    return hashlib.sha256(base64.b64decode("".join(public.read_text().splitlines()[1:-1]))).hexdigest()


def write_manifest(path, signing_key, sequence=SEQUENCE, index=INDEX, key=DIGEST, app="0.1.0"):
    """The manifest of an image release, with nine images of one zero byte."""
    names = ["boot.img", "init_boot.img", "super.img", "userdata.img", "vbmeta.img", "vbmeta_system.img",
             "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img", "vendor_boot.img"]
    digest = hashlib.sha256(b"\0").hexdigest()
    write(path, json.dumps({
        "format": 1, "kind": "emulatte-android-image", "version": "test", "sequence": sequence,
        "minimumReplaceableSequence": 1, "architecture": "arm64", "minimumAppVersion": app, "compression": "xz",
        "identity": hashlib.sha256("".join("%s\0%s\n" % (n, digest) for n in names).encode()).hexdigest(),
        "chunkSize": 1024,
        "files": [{"name": n, "size": 1, "sha256": digest, "chunks": [{"size": 1, "zero": True}]} for n in names],
        "android": {
            "avbKeySha256": key, "fingerprint": "a/b/c:17/T/1:user/release-keys", "rollbackIndex": index,
            "securityPatch": dict.fromkeys(("system", "vendor", "boot"), "2026-12-05")},
    }))
    image_package.sign(path, path.with_suffix(".json.sig"), signing_key)


def write_download(folder, signing_key, key):
    """A small, non-bootable package for the mounted app to unpack on the CI Mac."""
    images = folder / "test-images"
    images.mkdir()
    public_key = key.read_bytes()
    for name in image_package.IMAGE_NAMES:
        if name in image_fixture.VBMETA:
            data = image_fixture.vbmeta(public_key, INDEX)
        elif name == "userdata.img":
            data = bytes(1024)
        else:
            data = name.encode()
        (images / name).write_bytes(data)
    facts = folder / "test.facts.json"
    image_fixture.write_facts(images, facts, public_key, INDEX)
    image_package.build(images, folder / "download", signing_key, "test", SEQUENCE, "0.1.0",
                        facts, replaces_from=1, avb_key=key)


def prepare_download(folder, *, https=False):
    """Give the hosted Mac either a fresh local fixture or the one at the tested commit."""
    key = folder / "test.avbpubkey"
    public = folder / "download.pub"
    if https:
        fixture = Path("Tests/Fixtures/https-setup")
        key.write_bytes(image_fixture.android_key(seed=b"https-setup", bits=4096))
        shutil.copytree(ROOT / fixture, folder / "download")
        shutil.copyfile(ROOT / fixture / "download.pub", public)
        image_package.verify(folder / "download", public, avb_key=key,
                             minimum_sequence=SEQUENCE, minimum_rollback_index=INDEX)
        repo, sha = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
        return f"https://raw.githubusercontent.com/{repo}/{sha}/{fixture}/manifest.json"

    key.write_bytes(image_fixture.android_key(seed=os.urandom(32), bits=4096))
    private = folder / "download.pem"
    image_package.keygen(private, public)
    try:
        write_download(folder, private, key)
    finally:
        private.unlink()
    return "https://images.example.invalid/manifest.json"


def renderer_text(name):
    # Use the real texts we keep locally. Stand in for the other archives.
    if name.startswith("avo/"):
        return (ROOT / "ThirdParty/AvoEngine" / Path(name).name).read_bytes()
    return ("test text for " + name).encode()


def make_renderer_sources(folder):
    sources = folder / "Tools/Engine/renderer.sources"
    write(sources, SOURCES.read_bytes())
    lines = [INVENTORY.read_text().splitlines()[0]]
    for name in RENDERER_TEXTS:
        lines.append("%s  %s" % (hashlib.sha256(renderer_text(name)).hexdigest(), name))
    write(sources.with_name(INVENTORY.name), "\n".join(lines) + "\n")
    return sources


def make_licences(folder):
    for name in ("LICENSE", "NOTICE", "LICENSE-BSD-3-Clause", "README.md"):
        write(folder / "Engine/avo" / name, (ROOT / "ThirdParty/AvoEngine" / name).read_bytes())
    write(folder / "Engine/crates/libc-0.2.1/LICENSE-MIT")
    write(folder / "Engine/rust/rustc.txt", "rustc 1.90.0\nhost: aarch64-apple-darwin\nrelease: 1.90.0\n")
    write(folder / "Engine/rust/COPYRIGHT.html")
    write(folder / "Engine/rust/vendor/addr2line-0.1.0/LICENSE-MIT")
    write(folder / "Engine/INDEX.txt", "\n".join([
        "crates/ covers the Cargo dependencies", "libc-0.2.1    MIT    crates.io", "",
        "These notices cover installed target libraries", "COPYRIGHT.html", "addr2line-0.1.0", ""]))
    holders = b"gfxstream/common/\nCopyright 2026 Example\n"
    write(folder / "Renderer/copyright-holders.txt", holders)
    index = ["copyright-holders.txt SHA-256 " + hashlib.sha256(holders).hexdigest(), "",
             "Licence directory and source revision"]
    for line in SOURCES.read_text().splitlines():
        directory, repository, revision = line.split()[:3]
        index.append("%s/  %s@%s" % (directory, repository, revision))
    for name in RENDERER_TEXTS:
        write(folder / "Renderer" / name, renderer_text(name))
    for name in ("LICENSE", "NOTICE"):
        write(folder / "Renderer/angle" / name, (ROOT / "ThirdParty/ANGLE" / name).read_bytes())
    for name, patches in (("gfxstream", GFXSTREAM_PATCHES), ("MoltenVK", MVK_PATCHES)):
        index.extend(["", name + " patches in the order applied, each with the files it changes"])
        for patch in patches:
            text = patch.read_text()
            subject = re.search(r"^Subject: \[PATCH\] (.+)", text, re.MULTILINE)[1]
            index.append("%s %s" % (patch.name.split("-")[0], subject))
            index.extend("  " + path for path in re.findall(r"^diff --git a/(\S+)", text, re.MULTILINE))
    write(folder / "Renderer/INDEX.txt", "\n".join(index) + "\n")


class ScriptCase(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name).resolve()
        make_renderer_sources(self.folder)
        self.release = self.folder / "Tools/Release"
        self.release.symlink_to(RELEASE, target_is_directory=True)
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
        self.answer("seal.py", SEAL)

    def answer(self, name, text):
        write(self.stubs / name, text)

    def run_script(self, name, *arguments):
        environment = {
            "PATH": "%s:%s" % (self.bin, os.environ["PATH"]), "HOME": str(self.home), "STUBS": str(self.stubs)}
        return subprocess.run(
            ["bash", str(self.release / name), *map(str, arguments)], env=environment, stdin=subprocess.DEVNULL,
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
        write(view / "source.properties", PROPERTIES)
        write(view / "lib64/vulkan/MoltenVK_icd.json", DRIVER)
        write(view / "avo-layer/VkLayer_avo_native_astc.json", LAYER)
        for folder, name in zip(("lib64", "lib64/vulkan", "lib64/vulkan", "avo-layer"), LIBRARIES):
            up = "../" * (3 + folder.count("/"))
            (view / folder / (name + ".dylib")).symlink_to("%sFrameworks/%s.dylib" % (up, name))
        for name in ("LICENSE", "NOTICE", "AvoPackages/LICENSE", "AvoPackages/NOTICE", "AvoPackages/README.md"):
            source = ROOT / "ThirdParty" / name if name.startswith("AvoPackages/") else ROOT / name
            write(contents / "Resources" / name, source.read_bytes())
        make_licences(contents / "Resources/Licenses")
        write(contents / avb_key.BUNDLED, KEY)
        self.seal()
        self.answer("Emulatte.entitlements", (RELEASE / "app.entitlements").read_text())
        self.answer("avo-vmm.entitlements", (RELEASE / "adhoc-engine.entitlements").read_text())

    def seal(self):
        subprocess.run([sys.executable, "-I", "-c", SEAL, str(self.app)], check=True)

    def make_notarized(self):
        self.answer("signature", "\n".join([
            "CodeDirectory v=20500 flags=0x10000(runtime)", "Authority=Developer ID Application: Example (TEAM)",
            "Timestamp=1 Jan 2026", "TeamIdentifier=TEAM", ""]))
        self.answer("avo-vmm.entitlements", (RELEASE / "engine.entitlements").read_text())
        self.answer("verdict", "accepted\nsource=Notarized Developer ID\n")
        self.answer("stapled", "")
        self.info(EmulatteMinimumImageSequence=SEQUENCE, EmulatteMinimumRollbackIndex=INDEX)


class VerifyTests(ScriptCase):
    def setUp(self):
        super().setUp()
        self.make_app()

    def fails(self, pattern, *arguments):
        result = self.run_script("verify.sh", *arguments, self.app)
        self.assertRegex(result.stdout, pattern)
        self.assertRegex(result.stdout, r"\d+ check\(s\) failed")
        self.assertEqual(result.returncode, 1)

    def test_verify_rejects_a_changed_engine_notice(self):
        write(self.app / "Contents/Resources/Licenses/Engine/avo/NOTICE", "another notice")
        self.seal()
        self.fails("Engine/avo/NOTICE differs")

    def test_good_apps_pass(self):
        result = self.run_script("verify.sh", self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("WARN  No Android download settings", result.stdout)
        self.make_notarized()
        checks = ("--notarized", "--avb-digest", DIGEST, *FLOORS)
        self.fails("needs --newest-release", *checks)
        private, public = self.folder / "download.pem", self.folder / "download.pub"
        image_package.keygen(private, public)
        newest = self.folder / "manifest.json"
        write_manifest(newest, private)
        url = "https://images.example.org/manifest.json"
        self.info(CFBundleShortVersionString="0.1.0", EmulatteImagePublicKeys=[public.read_text()],
                  EmulatteImageManifestURL=url)
        checks += ("--newest-release", newest)
        self.fails("--expected-manifest-url", *checks)
        record = ("--expected-manifest-url", url, "--public-key-digest", pin_digest(public))
        result = self.run_script("verify.sh", *checks, *record, self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn(url, result.stdout)
        self.assertIn(pin_digest(public), result.stdout)
        self.fails("differ from the release record", *checks, *record, "--public-key-digest", "0" * 64)
        self.info(EmulatteImageManifestURL="https://wrong.example.org/manifest.json")
        self.fails("differ from the release record", *checks, *record)
        other = self.folder / "other.pub"
        image_package.keygen(self.folder / "other.pem", other)
        self.info(EmulatteImageManifestURL=url, EmulatteImagePublicKeys=[other.read_text(), public.read_text()])
        self.fails("differ from the release record", *checks, *record)
        result = self.run_script("verify.sh", *checks, *record, "--public-key-digest", pin_digest(other), self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn(pin_digest(other), result.stdout)

    def test_verify_checks_the_driver_and_layer_even_in_a_signed_app(self):
        view = self.app / "Contents/Resources/Renderer"
        for name, document in (
            ("lib64/vulkan/MoltenVK_icd.json", DRIVER.replace("./libMoltenVK.dylib", "./libvulkan.dylib")),
            ("avo-layer/VkLayer_avo_native_astc.json", LAYER.replace(b"GLOBAL", b"INSTANCE")),
        ):
            path = view / name
            original = path.read_bytes()
            with self.subTest(name=name):
                write(path, document)
                self.seal()
                self.fails(re.escape(path.name))
            write(path, original)

    def test_a_link_to_another_signed_library_fails(self):
        link = self.app / "Contents/Resources/Renderer/lib64/vulkan/libvulkan.dylib"
        link.unlink()
        link.symlink_to("../../../../Frameworks/libMoltenVK.dylib")
        self.fails(r"libvulkan\.dylib must link to Frameworks/libvulkan\.dylib")

    def test_renderer_matches_the_engine_and_each_library(self):
        contents = self.app / "Contents"
        for link in (contents / "Resources/Renderer").rglob("*.dylib"):
            with self.subTest(link=link.name):
                target = link.readlink()
                link.unlink()
                write(link, (contents / "Frameworks" / link.name).read_bytes())
                with self.assertRaisesRegex(ValueError, re.escape(link.name)):
                    extract_layer.verify_renderer(contents)
                link.unlink()
                link.symlink_to(target)
        extract_layer.verify_renderer(contents)
        write_engine(contents / "Helpers/avo-vmm", data=LAYER.replace(b"1.4.0", b"1.3.0"))
        with self.assertRaisesRegex(ValueError, "bundled engine"):
            extract_layer.verify_renderer(contents)

    def test_vulkan_json_keeps_the_pinned_fields_and_types(self):
        contents = self.app / "Contents"
        view = contents / "Resources/Renderer"
        for path, document, changes in (
            (view / "lib64/vulkan/MoltenVK_icd.json", DRIVER, (
                ("true", "1"), ("true", "false"), ("1.4.0", "1.3.0"), ("1.0.0", "1.0.1"),
                ('"ICD":', '"ICD": {}, "ICD":'))),
            (view / "avo-layer/VkLayer_avo_native_astc.json", LAYER.decode(), (
                ("./libVkLayer", "../libVkLayer"), ("VK_LAYER_AVO", "VK_LAYER_OTHER"),
                ("VK_EXT_provoking_vertex", "VK_OTHER"), ('"type":', '"type": "INSTANCE", "type":'))),
        ):
            write(path, json.dumps(json.loads(document), indent=4, sort_keys=True))
            extract_layer.verify_renderer(contents)
            for before, after in changes:
                with self.subTest(path=path.name, change=after):
                    write(path, document.replace(before, after))
                    with self.assertRaisesRegex(ValueError, re.escape(path.name)):
                        extract_layer.verify_renderer(contents)
            write(path, document)

    def test_renderer_patch_id_must_match_the_checkout(self):
        properties = self.app / "Contents/Resources/Renderer/source.properties"
        for data in ("Pkg.BuildId=gfxstream-test\n", PROPERTIES * 2,
                     PROPERTIES.replace(GFXSTREAM_ID, "000000000000"), PROPERTIES.replace(MVK_ID, "000000000000")):
            with self.subTest(data):
                write(properties, data)
                self.fails(r"Pkg\.BuildId.*moltenvk-patches-%s\.patches-%s" % (MVK_ID, GFXSTREAM_ID))

    def test_renderer_index_must_match_even_with_the_right_build_id(self):
        index = self.app / "Contents/Resources/Licenses/Renderer/INDEX.txt"
        current = index.read_text()
        for name in ("gfxstream", "MoltenVK"):
            section = next(part for part in current.rstrip().split("\n\n") if part.startswith(name + " patches"))
            lines = section.splitlines()
            lines[-2], lines[-1] = lines[-1], lines[-2]
            for replacement in ("", "\n".join(lines), section + "\n\n" + section):
                with self.subTest(name=name, replacement=replacement):
                    write(index, current.replace(section, replacement))
                    self.fails(r"Renderer/INDEX\.txt.*%s patches" % name)
        write(index, current.replace("@", "@stale", 1))
        self.fails(r"don't match renderer\.sources")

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
        write(self.app / "Contents/Resources/Renderer/source.properties", PROPERTIES)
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

    def test_verify_requires_instance_startup_and_updates(self):
        engine = self.app / "Contents/Helpers/avo-vmm"
        for word in ("instance-state", "updates-in-place"):
            with self.subTest(word):
                write_engine(engine, features=RELEASE_FEATURES.replace(word, "no-" + word))
                self.fails("does not list " + word)

    def test_package_requires_a_compatible_release_engine(self):
        write(self.app / "Contents/MacOS/Emulatte")
        (self.app / "Contents/MacOS/Emulatte").chmod(0o755)
        engine = self.folder / "Engine"
        write(engine / "licenses/INDEX.txt")
        write(self.folder / "key.avbpubkey", KEY)
        for answer, features, pattern in (
            ("avo-vmm 0.1.0 developer", "stats", "is not a release engine"),
            ("avo-vmm 0.1.0 release", "stats unverified-boot min-rollback", "does not list verified-boot"),
            ("avo-vmm 0.1.0 release", "verified-boot", "does not list min-rollback"),
            ("avo-vmm 0.1.0 release", "min-rollback verified-boot", "does not list local-network-guard"),
            ("avo-vmm 0.1.0 release", "min-rollback verified-boot no-local-network-guard", "does not list local-network-guard"),
            ("avo-vmm 0.1.0 release", RELEASE_FEATURES.replace("instance-state", ""), "does not list instance-state"),
            ("avo-vmm 0.1.0 release", RELEASE_FEATURES.replace("updates-in-place", ""), "does not list updates-in-place"),
            ("avo-vmm 0.1.0 release", RELEASE_FEATURES, "The renderer is missing"),
        ):
            with self.subTest(answer=answer, features=features):
                write_engine(engine / "avo-vmm", answer, features)
                result = self.run_script(
                    "package.sh", "--avb-key", self.folder / "key.avbpubkey", "--app", self.app, "--engine", engine, "--renderer", self.folder / "none",
                    "--output", self.folder / "out/Emulatte.app")
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(pattern, result.stdout)

    def test_the_android_key_must_be_the_one_on_record(self):
        result = self.run_script("verify.sh", "--avb-digest", DIGEST, self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("Android public key %s, covered" % DIGEST, result.stdout)
        self.assertIn("nobody said which Android public key", self.run_script("verify.sh", self.app).stdout)
        self.fails("public key has SHA-256 %s, expected %s" % (DIGEST, "0" * 64), "--avb-digest", "0" * 64)
        for wrong in ("", "abc", DIGEST.upper()):
            result = self.run_script("verify.sh", "--avb-digest", wrong, self.app)
            self.assertEqual(result.returncode, 1)
            self.assertIn("needs the SHA-256", result.stdout)
        self.make_notarized()
        self.fails("a release needs --avb-digest")

    def test_the_oldest_android_must_be_there_and_expected(self):
        keys = ("EmulatteMinimumImageSequence", "EmulatteMinimumRollbackIndex")
        self.assertIn("so this build takes any", self.run_script("verify.sh", self.app).stdout)
        self.fails("needs EmulatteMinimumImageSequence .missing.", *FLOORS)
        self.info(**{keys[0]: SEQUENCE})
        self.fails(r"EmulatteMinimumRollbackIndex .missing.")
        self.info(**{keys[1]: INDEX})
        result = self.run_script("verify.sh", *FLOORS, self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("oldest Android: image sequence 12, rollback index 1796428801", result.stdout)
        self.fails("expected 13 and", "--min-image-sequence", 13, "--min-rollback-index", INDEX)
        for sequence, index in ((str(SEQUENCE), INDEX), (True, INDEX), (0, INDEX), (INDEX, SEQUENCE), (2**53 + 1, 2**53)):
            with self.subTest((sequence, index)):
                self.info(**dict(zip(keys, (sequence, index))))
                self.fails("the oldest Android in Info.plist makes no sense")
        self.make_notarized()
        self.fails("a release needs --min-image-sequence", "--avb-digest", DIGEST)
        self.info(**dict.fromkeys(keys))
        self.fails("needs EmulatteMinimumImageSequence", "--avb-digest", DIGEST)

    def test_app_version_must_be_text(self):
        self.info(CFBundleShortVersionString=1)
        self.fails("CFBundleShortVersionString must be text")
        newest = self.folder / "manifest.json"
        private, public = self.folder / "download.pem", self.folder / "download.pub"
        image_package.keygen(private, public)
        write_manifest(newest, private)
        self.info(EmulatteImagePublicKeys=[public.read_text()],
                  EmulatteImageManifestURL="https://images.example.org/manifest.json")
        self.fails("CFBundleShortVersionString must be text", "--newest-release", newest)
        self.info(CFBundleShortVersionString="0.1.0")
        result = self.run_script("verify.sh", self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("No Android download settings", result.stdout)

    def test_the_newest_release_must_fit_the_bundle(self):
        newest = self.folder / "manifest.json"
        private, public = self.folder / "download.pem", self.folder / "download.pub"
        image_package.keygen(private, public)
        self.info(CFBundleShortVersionString="0.1.0", EmulatteImagePublicKeys=[public.read_text()],
                  EmulatteImageManifestURL="https://images.example.org/manifest.json")
        # A build without limits still has a key.
        write_manifest(newest, private, sequence=1, index=1)
        result = self.run_script("verify.sh", "--newest-release", newest, self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        write_manifest(newest, private, key="0" * 64)
        self.fails("refuse its own newest image release", "--newest-release", newest)
        self.info(EmulatteMinimumImageSequence=SEQUENCE, EmulatteMinimumRollbackIndex=INDEX)
        write_manifest(newest, private, sequence=SEQUENCE + 1, index=INDEX + 1)
        result = self.run_script("verify.sh", "--newest-release", newest, self.app)
        self.assertEqual(result.returncode, 0, result.stdout)
        for change in ({"sequence": SEQUENCE - 1}, {"index": INDEX - 1}):
            with self.subTest(change):
                write_manifest(newest, private, **change)
                self.fails("refuse its own newest image release", "--newest-release", newest)
        newest.unlink()
        self.fails("Cannot read manifest.json", "--newest-release", newest)
        self.assertIn("Usage", self.run_script("verify.sh", "--newest-release", self.app).stdout)

    def test_the_android_key_must_be_there_and_signed(self):
        key = self.app / "Contents" / avb_key.BUNDLED
        resources = self.app / "Contents/_CodeSignature/CodeResources"
        sealed = plistlib.loads(resources.read_bytes())
        entry = sealed["files2"].pop(avb_key.BUNDLED)
        for name, change in {
            "not listed": {}, "optional": {avb_key.BUNDLED: {**entry, "optional": True}},
            "another file": {avb_key.BUNDLED: {"hash2": bytes(32)}},
        }.items():
            with self.subTest(name):
                resources.write_bytes(plistlib.dumps({"files2": {**sealed["files2"], **change}}))
                self.fails("signature does not cover Contents/Resources/Emulatte.avbpubkey", "--avb-digest", DIGEST)
        resources.unlink()
        self.fails("Cannot read the list of files", "--avb-digest", DIGEST)
        self.seal()
        key.write_bytes(KEY[:-1] + bytes([KEY[-1] ^ 1]))
        self.fails("is damaged", "--avb-digest", DIGEST)
        key.unlink()
        self.fails("has no Android public key", "--avb-digest", DIGEST)
        self.fails("has no Android public key")
        self.make_notarized()
        self.fails("has no Android public key", "--notarized", "--avb-digest", DIGEST)
        self.fails("has no Android public key", "--notarized")
        write(self.folder / "elsewhere", KEY)
        key.symlink_to(self.folder / "elsewhere")
        self.fails("Cannot read Contents/Resources/Emulatte.avbpubkey", "--avb-digest", DIGEST)

    def test_a_release_carries_one_engine(self):
        contents = self.app / "Contents"
        for name, data, pattern in (
            ("Helpers/avo-vmm-dev", b"text", "Helpers/avo-vmm-dev: a release must not carry the developer engine"),
            ("Resources/Avo-VMM-dev.xz", b"text", "Avo-VMM-dev.xz: a release must not carry"),
            ("Frameworks/Sparkle.framework/Versions/B/helper", b"usage: avo-vmm cuttlefish <image dir>", "helper: a second engine"),
        ):
            with self.subTest(name):
                write(contents / name, data)
                self.fails(pattern)
                (contents / name).unlink()
                shutil.rmtree(contents / "Frameworks/Sparkle.framework", ignore_errors=True)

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


class PackagedSetupTests(unittest.TestCase):
    """Exercise packaged setup without a Mac or a signing key."""

    def setUp(self):
        with patch.object(sys, "path", [str(ROOT / "Tests/UISmoke"), *sys.path]):
            import packaged_setup

        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.support = root / "support"
        self.source = root / "download/manifest.json"
        chunks = self.source.parent / "chunks"
        chunks.mkdir(parents=True)
        files = [{"name": name, "chunks": [image_package.store_chunk(name.encode(), chunks)]}
                 for name in ("boot.img", "init_boot.img")]
        self.source.write_text(json.dumps({"files": files}))
        self.boot, self.init_boot = (chunks / (entry["chunks"][0]["compressedSha256"] + ".xz")
                                    for entry in files)
        self.cached = self.support / "TestImageStore/Chunks" / self.boot.name
        self.interrupt = packaged_setup.interrupt_download
        self.choose_storage = packaged_setup.choose_storage

    storage = {"pane": [0, 0, 400, 400], "picker": [300, 20, 390, 40],
               "growth": [10, 50, 300, 66], "available": [10, 70, 250, 86]}

    def check_choice(self, *layouts):
        actions, sizes = [], []
        rows = iter(layouts)

        def read(gb):
            sizes.append(gb)
            return next(rows)

        def wait(description, sample):
            for _ in layouts:
                result = sample()
                if result:
                    return result
            raise TimeoutError(description)

        try:
            self.choose_storage(wait, lambda *args: actions.append(args), 42, read)
        finally:
            self.assertEqual(actions, [("storage128", 42)])
            self.assertEqual(sizes, [128] * len(layouts))

    def test_storage_press_waits_in_place_for_picker_and_notes(self):
        # The probe omits the picker until the enabled menu reads 128 GB.
        old = {k: v for k, v in self.storage.items() if k != "picker"}
        clipped = dict(self.storage, available=[10, 390, 250, 406])
        self.check_choice(old, clipped, self.storage)

    def test_storage_press_cannot_succeed_on_an_unchanged_or_saved_instance(self):
        with self.assertRaisesRegex(TimeoutError, "128 GB"):
            self.check_choice({k: v for k, v in self.storage.items() if k != "picker"})
        with self.assertRaisesRegex(RuntimeError, "saved data"):
            self.check_choice(dict(self.storage, data=[10, 100, 200, 116]))

    def test_retry_needs_the_first_cached_chunk(self):
        boot, init_boot = self.boot.read_bytes(), self.init_boot.read_bytes()
        with self.interrupt(self.support, self.source):
            self.assertEqual(self.boot.read_bytes(), boot)
            self.assertFalse(self.init_boot.exists())
            write(self.cached, boot)
        self.assertFalse(self.boot.exists())
        self.assertEqual(self.cached.read_bytes(), boot)
        self.assertEqual(self.init_boot.read_bytes(), init_boot)

    def test_damaged_cache_cannot_prove_reuse(self):
        with self.assertRaisesRegex(RuntimeError, "cached chunk"):
            with self.interrupt(self.support, self.source):
                write(self.cached, b"damaged")
        self.assertTrue(self.boot.exists())
        self.assertTrue(self.init_boot.exists())

    def test_retry_rejects_partial_installs_or_a_guest_start(self):
        for path, error in (("TestImageStore/Staging/boot.img", "staging"),
                            ("TestImageStore/Images/boot.img", "install"),
                            ("Instances/new/Instance.lock", "instance"), ("Session.json", "session")):
            with self.subTest(path), self.assertRaisesRegex(RuntimeError, error):
                with self.interrupt(self.support, self.source):
                    write(self.cached, self.boot.read_bytes())
                    write(self.support / path)
            shutil.rmtree(self.support)


class PackageTests(ScriptCase):
    """The whole of package.sh, which ends with verify.sh."""

    def setUp(self):
        super().setUp()
        self.make_app()
        contents = self.app / "Contents"
        for name in ("Helpers", "Frameworks", "Resources/Renderer", "Resources/Licenses", "_CodeSignature"):
            shutil.rmtree(contents / name)
        (contents / avb_key.BUNDLED).unlink()
        (contents / "MacOS/Emulatte").chmod(0o755)
        self.engine, self.renderer = self.folder / "Engine", self.folder / "Renderer"
        licences = self.folder / "licences"
        make_licences(licences)
        (licences / "Engine").rename(self.folder / "engine-licences")
        write_engine(self.engine / "avo-vmm", data=self.layer())
        (self.folder / "engine-licences").rename(self.engine / "licenses")
        for name in LIBRARIES[:3]:
            folder = "lib64" if name == "libgfxstream_backend" else "lib64/vulkan"
            write(self.renderer / folder / (name + ".dylib"), bytes.fromhex("cffaedfe"))
        write(self.renderer / "lib64/vulkan/MoltenVK_icd.json", DRIVER)
        write(self.renderer / "source.properties", PROPERTIES)
        (licences / "Renderer").rename(self.renderer / "licenses")
        self.key = self.folder / "player.avbpubkey"
        write(self.key, KEY)
        self.output = self.folder / "out/Emulatte.app"

    @staticmethod
    def layer():
        """The least that extract-layer.py takes for the engine's embedded library."""
        name = b"libVkLayer_avo_native_astc.dylib".ljust(40, b"\0")
        commands = struct.pack("<IIIIII", 0xD, 24 + len(name), 24, 0, 0, 0) + name
        size = 32 + len(commands) + 72
        commands += struct.pack("<II16sQQQQIIII", 0x19, 72, b"__TEXT", 0, size, 0, size, 0, 0, 0, 0)
        header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, 2, len(commands), 0, 0)
        # Rust formats the layer and library names into three literal fragments.
        fragments = LAYER.replace(b"VK_LAYER_AVO_native_astc", b"\xc0").replace(name.rstrip(b"\0"), b"\xc0")
        return header + commands + b"VK_LAYER_AVO_native_astc\0" + fragments

    def test_extraction_checks_the_whole_library_name(self):
        name = b"libVkLayer_avo_native_astc.dylib"
        for prefix in (b"@rpath/", b"other"):
            with self.subTest(prefix=prefix):
                layer = self.layer().replace(name.ljust(40, b"\0"), (prefix + name).ljust(40, b"\0"))
                self.assertEqual(len(extract_layer.find(b"engine" + layer)), int(prefix == b"@rpath/"))

    def test_extraction_checks_the_manifest_before_the_api_version(self):
        for old, new in ((b"1.1.2", b"1.1.3"), (b"GLOBAL", b"INSTANCE"),
                         (b"VK_LAYER_AVO", b"VK_LAYER_OTHER"), (b'"./', b'"../')):
            with self.subTest(old=old):
                engine = self.engine / "avo-vmm"
                data = self.layer().replace(old, new)
                self.assertNotEqual(data, self.layer())
                write_engine(engine, data=data)
                output = self.folder / "layer.dylib"
                result = subprocess.run([sys.executable, "-I", RELEASE / "extract-layer.py", engine, output],
                                        text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("manifest", result.stderr)
                self.assertFalse(output.exists())

    def package(self, *arguments):
        return self.run_script(
            "package.sh", "--app", self.app, "--engine", self.engine, "--renderer", self.renderer,
            "--output", self.output, *arguments)

    def test_mounted_app_fixture_has_compressed_and_zero_chunks(self):
        self.assertEqual(prepare_download(self.folder), "https://images.example.invalid/manifest.json")
        self.assertFalse((self.folder / "download.pem").exists())
        public = self.folder / "download.pub"
        package, unpacked = self.folder / "download", self.folder / "unpacked"
        release = image_package.verify(package, public, extract=unpacked, avb_key=self.folder / "test.avbpubkey",
                                       minimum_sequence=SEQUENCE, minimum_rollback_index=INDEX)
        chunks = [chunk for entry in release["files"] for chunk in entry["chunks"]]
        self.assertTrue(any("compressedSha256" in chunk for chunk in chunks))
        self.assertTrue(any(chunk.get("zero") for chunk in chunks))
        for name in image_package.IMAGE_NAMES:
            self.assertEqual((unpacked / name).read_bytes(), (self.folder / "test-images" / name).read_bytes())
        manifest = package / "manifest.json"
        manifest.write_bytes(manifest.read_bytes() + b" ")
        with self.assertRaisesRegex(image_package.PackageError, "signature"):
            image_package.verify(package, public)

    def test_https_fixture_uses_this_commit_and_only_synthetic_files(self):
        sha = "a1" * 20
        with patch.dict(os.environ, GITHUB_REPOSITORY="owner/project", GITHUB_SHA=sha):
            url = prepare_download(self.folder, https=True)
        self.assertEqual(url, f"https://raw.githubusercontent.com/owner/project/{sha}/"
                              "Tests/Fixtures/https-setup/manifest.json")
        unpacked = self.folder / "unpacked"
        key = (self.folder / "test.avbpubkey").read_bytes()
        image_package.verify(self.folder / "download", self.folder / "download.pub", extract=unpacked)
        for name in image_package.IMAGE_NAMES:
            if name in image_fixture.VBMETA:
                expected = image_fixture.vbmeta(key, INDEX)
            else:
                expected = bytes(1024) if name == "userdata.img" else name.encode()
            self.assertEqual((unpacked / name).read_bytes(), expected)

    def test_package_refuses_a_renderer_without_patch_metadata(self):
        write(self.renderer / "source.properties", "Pkg.Desc=Emulatte local Metal renderer\n")
        result = self.package("--avb-key", self.key)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("Pkg.BuildId", result.stdout)
        self.assertFalse(self.output.exists())

    def test_package_refuses_the_old_gfxstream_only_build_id(self):
        write(self.renderer / "source.properties", "Pkg.BuildId=gfxstream-test.patches-%s\n" % GFXSTREAM_ID)
        result = self.package("--avb-key", self.key)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("moltenvk-patches-" + MVK_ID, result.stdout)
        self.assertFalse(self.output.exists())

    def test_package_rejects_an_outdated_engine_readme(self):
        write(self.engine / "licenses/avo/README.md", "previous engine changes")
        result = self.package("--avb-key", self.key)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("Engine/avo/README.md differs", result.stdout)
        self.assertFalse(self.output.exists())

    def test_package_requires_the_angle_shader_attribution(self):
        angle = self.renderer / "licenses/angle"
        for name in ("LICENSE", "NOTICE"):
            path = angle / name
            original = path.read_bytes()
            for replacement in (None, b"other text"):
                with self.subTest(name=name, replacement=replacement):
                    if replacement is None:
                        path.unlink()
                    else:
                        path.write_bytes(replacement)
                    result = self.package("--avb-key", self.key)
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn("Renderer/angle/" + name, result.stdout)
                    self.assertFalse(self.output.exists())
                    path.write_bytes(original)

    def test_package_rejects_truncated_renderer_notices(self):
        for name in ("headers/LICENSES/MIT.txt", "source-notices.txt", "copyright-holders.txt"):
            with self.subTest(name=name):
                path = self.renderer / "licenses" / name
                original = path.read_bytes()
                path.write_bytes(original[:-1])
                result = self.package("--avb-key", self.key)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn("Renderer/" + name, result.stdout)
                self.assertFalse(self.output.exists())
                path.write_bytes(original)

    def test_the_key_is_in_place_before_signing(self):
        # A link here must not send the key to another file.
        write(self.folder / "victim")
        (self.app / "Contents" / avb_key.BUNDLED).symlink_to(self.folder / "victim")
        result = self.package("--avb-key", self.key)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("Android public key SHA-256 " + DIGEST, result.stdout)
        self.assertEqual((self.output / "Contents" / avb_key.BUNDLED).read_bytes(), KEY)
        self.assertEqual((self.folder / "victim").read_text(), "text")
        self.assertEqual(avb_key.app_digest(self.output), DIGEST)

    def test_a_release_names_the_oldest_android_it_takes(self):
        self.make_notarized()
        self.info(EmulatteMinimumImageSequence=None, EmulatteMinimumRollbackIndex=None)
        self.answer("verdict", "rejected\nsource=Unnotarized Developer ID\n")
        release = ("--avb-key", self.key, "--identity", "Developer ID Application: Example (TEAM)")
        for values, pattern in (
            ((), "Pass both"), (FLOORS[:2], "Pass both"), (FLOORS[2:], "Pass both"),
            (("--min-image-sequence", INDEX, "--min-rollback-index", SEQUENCE), "look swapped"),
            (("--min-image-sequence", 1, "--min-rollback-index", 1), "look swapped"),
            (("--min-image-sequence", "012", "--min-rollback-index", INDEX), "not a whole number"),
            (("--min-image-sequence", SEQUENCE, "--min-rollback-index", 2**53 + 1), "not a whole number"),
            (("--min-image-sequence", "a[$(touch x)]", "--min-rollback-index", INDEX), "not a whole number"),
        ):
            with self.subTest(values):
                result = self.package(*release, *values)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(pattern, result.stdout)
                self.assertFalse(self.output.exists())
        self.assertIn("--newest-release is missing", self.package(*release, *FLOORS).stdout)
        newest = self.folder / "manifest.json"
        private, public = self.folder / "download.pem", self.folder / "download.pub"
        image_package.keygen(private, public)
        url = "https://images.example.org/manifest.json"
        release += ("--manifest-url", url, "--public-key", public)
        write_manifest(newest, private)
        self.assertIn("--expected-manifest-url", self.package(*release, *FLOORS, "--newest-release", newest).stdout)
        release += ("--expected-manifest-url", url, "--public-key-digest", pin_digest(public))
        other = self.folder / "other.pub"
        image_package.keygen(self.folder / "other.pem", other)
        result = self.package(*release, *FLOORS, "--newest-release", newest, "--public-key", other)
        self.assertIn("differ from the release record", result.stdout)
        self.assertIn(pin_digest(other), result.stdout)
        self.assertFalse(self.output.exists())
        for change, pattern in (
            ({"sequence": SEQUENCE - 1}, "takes 12 or later"), ({"index": INDEX - 1}, "would start only 1796428801"),
            ({"key": "0" * 64}, "signed with the Android key"), ({"app": "0.1.1"}, "need app version 0.1.1"),
            ({"index": "x"}, "Bad manifest"),
        ):
            with self.subTest(change):
                write_manifest(newest, private, **change)
                result = self.package(*release, *FLOORS, "--newest-release", newest)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn("The app would refuse its own newest image release", result.stdout)
                self.assertIn(pattern, result.stdout)
                self.assertFalse(self.output.exists())
        write_manifest(newest, private)
        result = self.package(*release, *FLOORS, "--newest-release", newest)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("ok    the app takes image sequence 12", result.stdout)
        info = plistlib.loads((self.output / "Contents/Info.plist").read_bytes())
        self.assertEqual((info["EmulatteMinimumImageSequence"], info["EmulatteMinimumRollbackIndex"]), (SEQUENCE, INDEX))

    def test_packaging_removes_trailing_der_bytes(self):
        newest = self.folder / "manifest.json"
        private, public = self.folder / "download.pem", self.folder / "download.pub"
        image_package.keygen(private, public)
        write_manifest(newest, private)
        clean = public.read_text()
        der = base64.b64decode("".join(clean.splitlines()[1:-1]))
        dirty = "-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n" % textwrap.fill(
            base64.b64encode(der + b"extra").decode(), 64)
        public.write_text(dirty)
        result = self.package("--avb-key", self.key, "--newest-release", newest,
                              "--manifest-url", "https://images.example.org/manifest.json", "--public-key", public)
        self.assertEqual(result.returncode, 0, result.stdout)
        plist = self.output / "Contents/Info.plist"
        info = plistlib.loads(plist.read_bytes())
        self.assertEqual(info["EmulatteImagePublicKeys"], [clean])
        info["EmulatteImagePublicKeys"] = [dirty]
        plist.write_bytes(plistlib.dumps(info))
        result = self.run_script("verify.sh", "--newest-release", newest, self.output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("noncanonical public key", result.stdout)

    def test_only_trusted_downloads_reach_the_bundle(self):
        newest = self.folder / "manifest.json"
        private, public = self.folder / "download.pem", self.folder / "download.pub"
        other = self.folder / "other.pub"
        image_package.keygen(private, public)
        image_package.keygen(self.folder / "other.pem", other)
        write_manifest(newest, private)
        url = "https://images.example.org/manifest.json"
        base = ("--avb-key", self.key, *FLOORS, "--newest-release", newest)
        self.assertIn("together", self.package(*base, "--manifest-url", url).stdout)
        self.assertIn("together", self.package(*base, "--public-key", public).stdout)
        arguments = (*base, "--manifest-url", url, "--public-key", public)
        bad_hosts = ("<h>", "a%", "h|x", "x_y", "user@host", "[::1]x", "[v1.example]", "a:65536", "h:")
        for bad_url in ("http://example.org/manifest.json", url + "?query", url + "#fragment", url + "/other",
                        *("https://%s/manifest.json" % host for host in bad_hosts)):
            result = self.package(*base, "--manifest-url", bad_url, "--public-key", public)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("HTTPS --manifest-url", result.stdout)
        for host in ("a-b.example:443", "127.0.0.1", "[2001:db8::1]:8443", "[::ffff:192.0.2.1]"):
            image_package.check_manifest_url("https://%s/releases/manifest.json" % host)
        signature = newest.with_suffix(".json.sig")
        signature.unlink()
        self.assertIn("Cannot read manifest.json.sig", self.package(*arguments).stdout)
        image_package.sign(newest, signature, self.folder / "other.pem")
        self.assertIn("signature does not match", self.package(*arguments).stdout)
        self.assertFalse(self.output.exists())
        result = self.package(*arguments, "--public-key", other)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("ok    the app takes image sequence 12", result.stdout)
        info = plistlib.loads((self.output / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["EmulatteImageManifestURL"], url)
        self.assertEqual(info["EmulatteImagePublicKeys"], [public.read_text(), other.read_text()])
        self.assertEqual(plistlib.loads((self.app / "Contents/Info.plist").read_bytes())["EmulatteImagePublicKeys"], [])
        write(signature, b"bad")
        result = self.run_script("verify.sh", "--newest-release", newest, self.output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("signature does not match", result.stdout)

    def test_an_ad_hoc_build_may_leave_the_oldest_android_out(self):
        result = self.package("--avb-key", self.key)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn(b"EmulatteMinimum", (self.output / "Contents/Info.plist").read_bytes())
        self.assertIn("Pass both", self.package("--avb-key", self.key, *FLOORS[:2]).stdout)
        result = self.package("--avb-key", self.key, *FLOORS)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("Oldest Android: image sequence 12", result.stdout)

    def test_there_is_no_package_without_a_good_key(self):
        pem = self.folder / "avb.pem"
        write(pem, "-----BEGIN PRIVATE KEY-----\n")
        short = self.folder / "short"
        write(short, KEY[:-1])
        for arguments, pattern in (
            ((), "--avb-key is missing"), (("--avb-key", self.folder / "none"), "No such file"),
            (("--avb-key", pem), "should not be on this Mac"), (("--avb-key", short), "is not a public key"),
        ):
            with self.subTest(pattern):
                result = self.package(*arguments)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(pattern, result.stdout)
                self.assertFalse(self.output.exists())


class KeyTests(unittest.TestCase):
    def test_the_sizes_the_engine_takes(self):
        for bits in (2048, 4096, 8192):
            data = make_key(bits)
            self.assertEqual(avb_key.digest(data, "key"), hashlib.sha256(data).hexdigest())
        for data in (b"", KEY[:8], KEY[:-1], KEY + b"\0", make_key(1024), make_key(3072)):
            with self.subTest(len(data)), self.assertRaisesRegex(avb_key.KeyProblem, "2048, 4096 or 8192 bits"):
                avb_key.digest(data, "key")

    def test_a_changed_byte_is_found(self):
        for at in (4, 8, 100, 519, 520, len(KEY) - 1):
            data = bytearray(KEY)
            data[at] ^= 1
            with self.subTest(at), self.assertRaisesRegex(avb_key.KeyProblem, "damaged"):
                avb_key.digest(bytes(data), "key")

    def test_a_key_that_openssl_made(self):
        # Checks the arithmetic above against a real RSA key.
        text = subprocess.run(
            ["openssl", "genrsa", "2048"], capture_output=True, check=True).stdout
        text = subprocess.run(
            ["openssl", "rsa", "-noout", "-modulus"], input=text, capture_output=True, check=True).stdout
        modulus = int(text.decode().strip().partition("=")[2], 16)
        data = b"".join([
            struct.pack(">II", 2048, (1 << 32) - pow(modulus, -1, 1 << 32)), modulus.to_bytes(256, "big"),
            pow(2, 4096, modulus).to_bytes(256, "big")])
        avb_key.digest(data, "key")

    def test_the_app_reads_the_key_where_it_is_put(self):
        source = (ROOT / "Shared/PlayerCore/BundledRuntime.swift").read_text()
        self.assertEqual(re.search(r'"Contents/([^"]+\.avbpubkey)"', source)[1], avb_key.BUNDLED)


class LicenceTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.sources = make_renderer_sources(self.folder)
        make_licences(self.folder)

    def test_engine_requires_the_complete_avo_texts(self):
        self.assertEqual(check_licenses.check(self.folder, self.sources)[0], [])
        for name in ("LICENSE", "NOTICE", "LICENSE-BSD-3-Clause", "README.md"):
            path = self.folder / "Engine/avo" / name
            original = path.read_bytes()
            for change, contents in (("missing", None), ("empty", b""), ("truncated", original[:-1]),
                                     ("replaced", bytes([original[0] ^ 1]) + original[1:])):
                with self.subTest(name=name, change=change):
                    if contents is None:
                        path.unlink()
                    else:
                        write(path, contents)
                    problems = check_licenses.check(self.folder, self.sources)[0]
                    self.assertEqual(len(problems), 1, problems)
                    self.assertIn("Engine/avo/" + name, problems[0])
            write(path, original)

    def test_rust_compiler_record_must_be_present_and_nonempty(self):
        record = self.folder / "Engine/rust/rustc.txt"
        for contents in (None, ""):
            with self.subTest(contents=contents):
                if contents is None:
                    record.unlink()
                else:
                    write(record, contents)
                problems = check_licenses.check(self.folder, self.sources)[0]
                self.assertEqual(len(problems), 1, problems)
                self.assertIn("Engine/rust/rustc.txt", problems[0])

    def test_angle_texts_match_the_shader_and_licence_at_836cc5e2ce69(self):
        angle = ROOT / "ThirdParty/ANGLE"
        self.assertEqual(hashlib.sha256((angle / "LICENSE").read_bytes()).hexdigest(),
                         "bf4da21bd20bcfb5b60b7ecc67fa864a79be049e21d6178076887f178dd6c71a")
        self.assertIn("Copyright 2019 The ANGLE Project Authors. All rights reserved.",
                      (angle / "NOTICE").read_text().splitlines())

    def test_missing_rust_notice(self):
        (self.folder / "Engine/rust/vendor/addr2line-0.1.0/LICENSE-MIT").unlink()
        problems = check_licenses.check(self.folder, self.sources)[0]
        self.assertEqual(problems, ["Engine/rust/vendor/addr2line-0.1.0 has no licence text"])

    def test_renderer_requires_each_complete_text_but_allows_extras(self):
        renderer = self.folder / "Renderer"
        write(renderer / "headers/LICENSES/extra.txt")
        write(renderer / "loader/NOTICE")
        self.assertEqual(check_licenses.check(self.folder, self.sources)[0], [])
        for name in (*RENDERER_TEXTS, "copyright-holders.txt", "angle/LICENSE", "angle/NOTICE"):
            path = renderer / name
            original = path.read_bytes()
            for replacement in (None, original[:-1]):
                with self.subTest(name=name, missing=replacement is None):
                    if replacement is None:
                        path.unlink()
                    else:
                        write(path, replacement)
                    problems = check_licenses.check(self.folder, self.sources)[0]
                    self.assertEqual(len(problems), 1, problems)
                    self.assertIn("Renderer/" + name, problems[0])
            write(path, original)

    def test_renderer_inventory_must_follow_the_source_pins(self):
        lines = self.sources.read_text().splitlines()
        lines[0] = lines[0].rsplit(" ", 1)[0] + " " + "0" * 64
        write(self.sources, "\n".join(lines) + "\n")
        problems = check_licenses.check(self.folder, self.sources)[0]
        self.assertIn("renderer-licenses.sha256 doesn't match renderer.sources", problems[0])

    def test_renderer_marks_changes_to_upstream_files(self):
        # A later patch marks the file that Avo's unchanged ASTC patch edits.
        for patches in (GFXSTREAM_PATCHES, MVK_PATCHES):
            added = set()
            changed = set()
            marked = []
            for patch in patches:
                for diff in patch.read_text().split("\ndiff --git a/")[1:]:
                    path = diff.split()[0]
                    if "\n--- /dev/null\n" in diff:
                        added.add(path)
                    if path not in added:
                        changed.add(path)
                    prefix = "+# " if path.endswith("CMakeLists.txt") else "+// "
                    marked.extend(path for line in diff.splitlines()
                                  if line.startswith(prefix + "Modified by Emulatte "))
            self.assertTrue(changed)
            self.assertCountEqual(marked, changed)

    def test_renderer_marks_the_revision_script_and_keeps_the_pin(self):
        build = (ROOT / "Tools/Engine/build-renderer.sh").read_text()
        start = build.index("    revision_script=")
        edit = build[start:build.index("    settings=", start)]
        revision = next(line.split()[2] for line in SOURCES.read_text().splitlines() if line.startswith("mvk "))
        script = self.folder / "Scripts/gen_moltenvk_rev_hdr.sh"
        write(script, '#!/bin/bash\nMVK_GIT_REV=unknown\necho "$MVK_GIT_REV"\n')
        subprocess.run(["bash", "-eu", "-c", edit], cwd=self.folder, check=True,
                       env={**os.environ, "mvk_revision": revision})
        self.assertIn("# Modified by Emulatte ", script.read_text())
        self.assertEqual(subprocess.check_output(["bash", script], text=True), revision + "\n")

    def test_renderer_keeps_the_assembly_and_modification_credits_verbatim(self):
        script = (ROOT / "Tools/Engine/build-renderer.sh").read_text()
        start = script.index("source_notice() {")
        function = script[start:script.index("\n}", start) + 2]
        # First lines from the pinned files, including the bare // and line break.
        for name, credit in (
            ("loader/loader/unknown_ext_chain_gas_aarch.S",
             "//\n// Copyright (c) 2021 NVIDIA CORPORATION & AFFILIATES. All rights reserved.\n"
             "// Copyright (c) 2024 Valve Corporation\n// Copyright (c) 2024 LunarG, Inc.\n//\n"),
            ("$spirv/source/disassemble.cpp",
             "// Copyright (c) 2015-2020 The Khronos Group Inc.\n"
             "// Modifications Copyright (C) 2020 Advanced Micro Devices, Inc. All rights\n// reserved.\n//\n"),
        ):
            with self.subTest(source=name):
                self.assertIn(name, script)
                result = subprocess.run(["bash", "-c", function + "\nsource_notice /dev/stdin"],
                                        input=credit + "\n", text=True, capture_output=True, check=True)
                self.assertEqual(result.stdout, credit)

    def test_pinned_renderer_inventory_matches_the_build(self):
        self.assertEqual(INVENTORY.read_text().splitlines()[0],
                         "# renderer.sources " + hashlib.sha256(SOURCES.read_bytes()).hexdigest())
        for name in ("avo/LICENSE", "avo/NOTICE"):
            self.assertEqual(RENDERER_TEXTS[name], hashlib.sha256(renderer_text(name)).hexdigest())
        script = (ROOT / "Tools/Engine/build-renderer.sh").read_text()
        items = script.split("for item in ", 1)[1].split("; do", 1)[0].replace("\\\n", " ")
        copied = subprocess.check_output(["bash", "-c", "printf '%s\\n' " + items], text=True).split()
        nested = {
            "headers/LICENSES": ("Apache-2.0", "MIT"),
            "loader/LICENSES": ("Apache-2.0", "CC-BY-4.0", "HPND-Kevlin-Henney", "MIT-Khronos-old", "MIT"),
            "mvk/External/SPIRV-Cross/LICENSES": ("Apache-2.0", "CC-BY-4.0", "LicenseRef-KhronosFreeUse", "MIT"),
            "mvk/External/Vulkan-Headers/LICENSES": ("Apache-2.0", "MIT"),
        }
        expected = {"loader/cJSON-LICENSE", "source-notices.txt"}
        for item in copied:
            if item.endswith("/LICENSES"):
                expected.update("%s/%s.txt" % (item, name) for name in nested[item])
            else:
                expected.add(item)
        self.assertEqual(set(RENDERER_TEXTS), expected)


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
