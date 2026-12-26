"""Check the unsigned guest APK and optionally build the signed test apps and lab update."""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from xml.etree import ElementTree as ET
from zipfile import ZipFile

import packages
import payload
import remix

# SYSTEM/framework/framework-res.apk in build 17174557. Cache this file instead
# of the 2.65 GB target-files archive. Check both hashes on a cache miss.
FRAMEWORK_SHA256 = "55a1901ac6f50620359c15d85b9e5739532690474a4f59230107ae6a904f72c6"


def framework(cache, target, pin):
    cached = cache / "framework-res.apk"
    if cached.exists():
        if cached.is_symlink() or remix.sha256(cached) != FRAMEWORK_SHA256:
            raise ValueError(f"invalid cached framework: {cached}")
        Path("framework-res.apk").symlink_to(cached)
    else:
        archive = Path.cwd() / target
        remix.fetch(archive, *pin)
        remix.extract_framework(archive)
        if remix.sha256(Path("framework-res.apk")) != FRAMEWORK_SHA256:
            raise ValueError(f"check the framework pin for {target}")
        os.link("framework-res.apk", cached)


def check_default(app):
    apk = packages.build_unsigned(app)
    packages.check_alignment(apk)
    manifest = ET.parse(app["source"] / packages.MANIFEST)
    names = {p.get("{http://schemas.android.com/apk/res/android}name")
             for p in manifest.findall("uses-permission")}
    report = subprocess.check_output(["aapt2", "dump", "badging", apk], text=True)
    if set(re.findall(r"uses-permission: name='([^']+)'", report)) != names:
        raise ValueError("the default APK permissions differ from the base manifest")
    libraries = {"lib/arm64-v8a/" + packages.LIBRARY} if app["name"] == packages.GUEST else set()
    with ZipFile(apk) as z:
        if {n for n in z.namelist() if n.endswith(".so")} != libraries:
            raise ValueError("unexpected native libraries in the default APK")


def build_probe(output):
    source = remix.ROOT / "Tests/Probe"
    app = {"name": "EmulatteProbe", "source": source}
    apk = packages.build_unsigned(app, jni=("libprobe.so", "jni/probe.c", ["-lvulkan"]))
    classes = apk.parent / "classes"
    subprocess.run(["javac", "--release", "17", "-cp", f"{classes}:android.jar", "-d", "tests",
                    source / "ReportTest.java"], check=True)
    subprocess.run(["java", "-ea", "-cp", f"tests:{classes}:android.jar",
                    "org.local.emulatte.probe.ReportTest"], check=True)
    sign_fixture(apk, output, "probe")


def sign_fixture(apk, output, name):
    # Each standalone test app gets a fresh key that stays in the temporary build directory.
    key = name + ".p12"
    subprocess.run(["keytool", "-genkeypair", "-keystore", key, "-alias", name,
                    "-keyalg", "RSA", "-dname", f"CN=Emulatte {name.title()}",
                    "-storepass", "throwaway"], check=True)
    subprocess.run(["apksigner", "sign", "--ks", key, "--ks-pass", "pass:throwaway",
                    "--v4-signing-enabled", "false", "--out", output, apk], check=True)
    packages.check_alignment(output)
    packages.certificate(output)


def build_mirror(output):
    source = remix.ROOT / "Tests/VdmRedaction"
    fixture = {"name": "Sensitive", "source": source / "Sensitive"}
    sign_fixture(packages.build_unsigned(fixture), output / "Sensitive.apk", "sensitive")

    # Only this test instrumentation needs the development platform signature.
    Path("packages").mkdir(exist_ok=True)
    helper = {"name": "Mirror", "source": source / "Mirror"}
    packages.build_one(helper, packages.certificate("framework-res.apk"))
    classes = "Mirror/classes:android.jar"
    subprocess.run(["javac", "--release", "17", "-cp", classes, "-d", "tests",
                    source / "Mirror/ShadeTest.java"], check=True)
    subprocess.run(["java", "-ea", "-cp", f"tests:{classes}",
                    "org.local.emulatte.mirror.ShadeTest"], check=True)
    apk = Path("packages/Mirror.apk")
    report = subprocess.check_output(["aapt2", "dump", "badging", apk], text=True)
    if re.findall(r"uses-permission: name='([^']+)'", report) != ["android.permission.CAPTURE_VIDEO_OUTPUT"]:
        raise ValueError("unexpected mirror permissions")
    apk.replace(output / apk.name)


def build_lab_guest(output):
    """Instrument a temporary copy. Never modify the guest sources or image input APKs."""
    app, = payload.load(remix.HERE / "payload.json", guest_only=True)["apps"]
    lab = Path.cwd() / "lab-source"
    shutil.copytree(app["source"], lab)
    app["source"] = lab
    tests = remix.ROOT / "Tests/Acceptance"
    shutil.copyfile(remix.ROOT / "Tests/Lab/SwipeLock.java",
                    lab / "src/org/local/emulatte/guest/SwipeLock.java")
    for patch in (tests / "lab-trace.patch", tests / "lab-marks.patch", tests / "lab-labels.patch"):
        subprocess.run(["git", "apply", "--no-index", "-p3", patch], cwd=lab, check=True)
    Path(packages.GUEST).rename("previous-guest")
    Path("packages").mkdir(exist_ok=True)
    packages.build_one(app, packages.certificate("framework-res.apk"))
    Path("packages/EmulatteGuestService.apk").replace(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", help="private work directory outside the checkout")
    parser.add_argument("--cache-key", action="store_true")
    parser.add_argument("--probe", action="store_true", help="also test and sign the standalone probe")
    parser.add_argument("--redaction", action="store_true", help="also build the Gate 2 colour fixture")
    parser.add_argument("--mirror", action="store_true", help="build the development mirror lab APKs")
    parser.add_argument("--vdm", action="store_true", help="also sign the development virtual window APK")
    parser.add_argument("--lab", action="store_true", help="also sign a separate timing guest")
    args = parser.parse_args()
    guest = remix.arguments(["--guest-only", args.work])
    guest.vdm = args.vdm
    inputs, _, target = remix.pins(guest)
    if not args.vdm and not args.mirror:
        inputs = {name: pin for name, pin in inputs.items() if not name.startswith("keys/")}
    if args.cache_key:
        hashes = [digest for digest, _ in inputs.values()]
        print(hashlib.sha256("".join([*hashes, FRAMEWORK_SHA256]).encode()).hexdigest())
        return

    apps = payload.load(remix.HERE / "payload.json")["apps"]
    # Match the file modes stored in the development image APK.
    os.umask(0o077)
    cache = guest.work / "cache"
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=guest.work) as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with remix.step("Check inputs and unpack tools"):
            framework(cache, target, inputs.pop(target))
            for name, pin in inputs.items():
                remix.fetch(cache / name, *pin)
            remix.decode_inputs(cache, inputs)
            remix.unpack_tools(cache, inputs)
        for app in apps:
            with remix.step("Build unsigned " + app["name"]):
                check_default(app)
        if args.vdm:
            with remix.step("Build and verify the development gate APK"):
                Path(packages.GUEST).rename("default-guest")
                manifest = payload.load(remix.HERE / "payload.json", guest_only=True, vdm=True)
                packages.build(manifest)
                output = guest.work / "gate"
                output.mkdir(exist_ok=True)
                Path("packages/EmulatteGuestService.apk").replace(output / "EmulatteGuestService-vdm.apk")
                lab, = manifest["apps"]
                subprocess.run(["bash", lab["source"] / "vdm/check-apk.sh", output], check=True)
        if args.lab:
            with remix.step("Build the instrumented accessibility lab update"):
                build_lab_guest(guest.work / "EmulatteGuestService-lab.apk")
        if args.probe:
            with remix.step("Build and test the probe"):
                build_probe(guest.work / "EmulatteProbe.apk")
        if args.redaction or args.mirror:
            with remix.step("Build the virtual display redaction fixture"):
                app = {"name": "VdmRedaction", "source": remix.ROOT / "Tests/VdmRedaction"}
                sign_fixture(packages.build_unsigned(app), guest.work / "VdmRedaction.apk", "redaction")
        if args.mirror:
            with remix.step("Build the mirror lab helper and sensitive windows"):
                build_mirror(guest.work)


if __name__ == "__main__":
    main()
