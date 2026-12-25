"""Check the unsigned guest APK and optionally sign a standalone probe with a disposable key."""

import argparse
import hashlib
import os
import subprocess
import tempfile
from pathlib import Path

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


def build_probe(output):
    source = remix.ROOT / "Tests/Probe"
    app = {"name": "EmulatteProbe", "source": source}
    apk = packages.build_unsigned(app, jni=("libprobe.so", "jni/probe.c", ["-lvulkan"]))
    classes = apk.parent / "classes"
    subprocess.run(["javac", "--release", "17", "-cp", f"{classes}:android.jar", "-d", "tests",
                    source / "ReportTest.java"], check=True)
    subprocess.run(["java", "-ea", "-cp", f"tests:{classes}:android.jar",
                    "org.local.emulatte.probe.ReportTest"], check=True)
    # Only the signed probe leaves the temporary build directory.
    subprocess.run(["keytool", "-genkeypair", "-keystore", "probe.p12", "-alias", "probe",
                    "-keyalg", "RSA", "-dname", "CN=Emulatte Probe", "-storepass", "throwaway"], check=True)
    subprocess.run(["apksigner", "sign", "--ks", "probe.p12", "--ks-pass", "pass:throwaway",
                    "--v4-signing-enabled", "false", "--out", output, apk], check=True)
    packages.check_alignment(output)
    packages.certificate(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", help="private work directory outside the checkout")
    parser.add_argument("--cache-key", action="store_true")
    parser.add_argument("--probe", action="store_true", help="also test and sign the standalone probe")
    args = parser.parse_args()
    guest = remix.arguments(["--guest-only", args.work])
    inputs, _, target = remix.pins(guest)
    inputs = {name: pin for name, pin in inputs.items() if not name.startswith("keys/")}
    if args.cache_key:
        hashes = [digest for digest, _ in inputs.values()]
        print(hashlib.sha256("".join([*hashes, FRAMEWORK_SHA256]).encode()).hexdigest())
        return

    apps = payload.load(remix.HERE / "payload.json")["apps"]
    cache = guest.work / "cache"
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=guest.work) as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with remix.step("Check inputs and unpack tools"):
            framework(cache, target, inputs.pop(target))
            for name, pin in inputs.items():
                remix.fetch(cache / name, *pin)
            remix.unpack_tools(cache, inputs)
        for app in apps:
            with remix.step("Build unsigned " + app["name"]):
                packages.check_alignment(packages.build_unsigned(app))
        if args.probe:
            with remix.step("Build and test the probe"):
                build_probe(guest.work / "EmulatteProbe.apk")


if __name__ == "__main__":
    main()
