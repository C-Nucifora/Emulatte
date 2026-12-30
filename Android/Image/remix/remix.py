#!/usr/bin/env -S python3 -B
"""Build development images or just the persistent guest app on x86-64 Linux."""

import argparse
import base64
import configparser
import hashlib
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path
from xml.etree.ElementTree import ParseError
from zipfile import ZipFile

if __name__ == "__main__":
    sys.dont_write_bytecode = True

import composer
import images
import packages
import payload

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
DEFAULT_BUILD = "17174557"
DEFAULT_TARGET = "aosp_cf_arm64_only_phone-userdebug"


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="private work directory outside the checkout")
    parser.add_argument("--build", default=DEFAULT_BUILD, help="Android CI build ID")
    parser.add_argument("--target", default=DEFAULT_TARGET, help="Android CI target including variant")
    parser.add_argument("--guest-only", action="store_true", help="print adb commands for an APK update")
    parser.add_argument("--vdm", action="store_true", help="include virtual windows for lab images")
    args = parser.parse_args(argv)
    args.work = args.work.resolve()
    if args.work.is_relative_to(ROOT):
        parser.error("choose a work directory outside the repository")
    if not re.fullmatch("[0-9]+", args.build) or not re.fullmatch("[a-zA-Z0-9_]+-userdebug", args.target):
        parser.error("expected a numeric build ID and a userdebug CI target")
    return args


def pins(args, path=HERE / "inputs.ini"):
    config = configparser.ConfigParser(interpolation=None)
    config.optionxform = str
    with path.open() as f:
        config.read_file(f)
    section = f"{args.build} {args.target}"
    if "tools" not in config or section not in config:
        raise ValueError(f"no pins for {section} in {path}")
    product = args.target.removesuffix("-userdebug")
    images = f"{product}-img-{args.build}.zip"
    target = f"{product}-target_files-{args.build}.zip"
    names = ["jdk.tar.gz", "sdk37.zip", "ndk.zip", "android.jar",
             "keys/platform.pk8.b64", "keys/platform.x509.pem.b64", target]
    if getattr(args, "vdm", False):
        names += ["headers/gralloc_cb_bp.h.b64", "headers/cutils/native_handle.h.b64"]
    if not args.guest_only:
        names += ["keys/rsa4096.pem.b64", "otatools.zip", images]
    inputs = {}
    for name in names:
        ci = name in (images, target, "otatools.zip")
        pin = config[section if ci else "tools"].get(name, "").split()
        if len(pin) != 2 or not re.fullmatch("[0-9a-f]{64}", pin[0]) or not pin[1].startswith("https://"):
            raise ValueError(f"missing or invalid pin for {name} in {path}")
        if ci and not pin[1].endswith(f"/{args.build}/{args.target}/1/raw/{name}"):
            raise ValueError(f"wrong CI URL for {name}")
        inputs[name] = pin
    return inputs, images, target


def sha256(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for data in iter(lambda: f.read(1024 * 1024), b""):
            h.update(data)
    return h.hexdigest()


def fetch(path, expected, url, *, offline=False):
    if path.resolve() != path.absolute():
        raise ValueError(f"Use an input cache path without symlinks or '..': {path}")
    if offline or path.exists():
        actual = sha256(path)
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        print(f"Downloading {url}", flush=True)
        with tempfile.NamedTemporaryFile(dir=path.parent) as f:
            command = ["curl", "-fLsS", "--proto", "=https", "--retry", "3", "-o", f.name, url]
            try:
                subprocess.run(command, check=True)
            except subprocess.CalledProcessError:
                if not any(k.lower() in ("https_proxy", "all_proxy") for k in os.environ):
                    raise
                print("Download failed. Retrying without the proxy.", flush=True)
                subprocess.run([*command, "--noproxy", "*"], check=True)
            actual = sha256(Path(f.name))
            if actual == expected:
                os.link(f.name, path)
    if actual != expected:
        raise ValueError(f"SHA-256 mismatch for {path}\nexpected {expected}\nreceived {actual}")


@contextmanager
def step(label):
    start = time.monotonic()
    print(f"\n{label}", flush=True)
    yield
    print(f"{label} took {time.monotonic() - start:.1f}s", flush=True)


def prepare(cache, inputs, target):
    for name, (digest, url) in inputs.items():
        fetch(cache / name, digest, url)
    decode_inputs(cache, inputs)
    extract_framework(cache / target)
    unpack_tools(cache, inputs)


def decode_inputs(cache, inputs):
    for name in inputs:
        if name.endswith(".b64"):
            Path(name).parent.mkdir(parents=True, exist_ok=True)
            Path(name).with_suffix("").write_bytes(base64.b64decode((cache / name).read_bytes()))


def extract_framework(archive):
    with ZipFile(archive) as z:
        z.extract("SYSTEM/framework/framework-res.apk")
    Path("SYSTEM/framework/framework-res.apk").rename("framework-res.apk")


def unpack_tools(cache, inputs):
    Path("jdk").mkdir()
    subprocess.run(["tar", "-xf", cache / "jdk.tar.gz", "--strip-components=1", "-C", "jdk"], check=True)
    subprocess.run(["unzip", "-q", cache / "sdk37.zip", "-d", "sdk"], check=True)
    subprocess.run(["unzip", "-q", cache / "ndk.zip",
                    "android-ndk-r27d/toolchains/llvm/prebuilt/linux-x86_64/*"], check=True)
    if "otatools.zip" in inputs:
        subprocess.run(["unzip", "-q", cache / "otatools.zip", "-d", "ota"], check=True)
    Path("android.jar").symlink_to(cache / "android.jar")
    home = Path.cwd()
    os.environ["JAVA_HOME"] = str(home / "jdk")
    tools = [str(home / d) for d in ("jdk/bin", "sdk/android-37.0", "ota/bin")]
    os.environ["PATH"] = os.pathsep.join([*tools, os.environ["PATH"]])


def image_features(files, properties):
    installed = {entry["destination"]: entry["source"] for entry in files}
    words = []
    if "vendor/etc/external_camera_config.xml" in installed:
        words.append("external-camera")
    if ("product/etc/display_settings.xml" in installed and
            "system_ext/etc/sysconfig/emulatte-keyboard.xml" in installed):
        words.append("keyboard")
    init = installed.get("vendor/etc/init/init.emulatte.rc")
    if init and re.search(r"^\s*exec_background .* -- /system/bin/modprobe -d "
                          r"/system/lib/modules virtio_balloon\.ko\s*$", init.read_text(), re.M):
        words.append("virtio-balloon")
    if "vendor/etc/init/init.emulatte-milestones.rc" in installed:
        words.append("milestones")
    if properties.get("product", {}).get("ro.surface_flinger.enable_frame_rate_override") == "false":
        words.append("quiet-display-events")
    if "system_ext/etc/permissions/privapp-permissions-org.local.emulatte.guest-vdm.xml" in installed:
        words.append("vdm")
    return " ".join(words)


def set_stamp(manifest, values):
    props = manifest["properties"].setdefault("system_ext", {})
    for key, value in values.items():
        if any(key in section for section in manifest["properties"].values()):
            raise ValueError(f"reserved image property: {key}")
        props[key] = value
        print(f"{key}={value}")


def stamp_composer(manifest, apex):
    """Name the composer APEX that goes into the image. A release then signs it again."""
    set_stamp(manifest, {"ro.emulatte.composer_sha256": sha256(apex) if apex else "stock"})


def stamp(manifest, build, path, apex=None):
    """Record the checkout. A composer it does not pin makes the image as untraceable as an edit."""
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()

    if git("rev-parse", "--show-prefix"):
        raise ValueError("build from an Emulatte Git checkout to stamp the revision")
    revision = git("rev-parse", "HEAD")
    if git("status", "--porcelain", "--untracked-files=normal") or apex and not composer.pinned(apex):
        revision += "-dirty"
    set_stamp(manifest, {"ro.emulatte.revision": revision,
                         "ro.emulatte.payload_sha256": sha256(path),
                         "ro.emulatte.stock_build": build,
                         "ro.emulatte.features": image_features(manifest["files"], manifest["properties"])})


def main(argv):
    args = arguments(argv)
    inputs, archive, target = pins(args)
    path = HERE / "payload.json"
    manifest = payload.load(path, args.guest_only, vdm=args.vdm)
    if not args.guest_only:
        stamp(manifest, args.build, path)
    print(f"Development only. {args.target} build {args.build} uses public keys and starts adb.")
    os.umask(0o077)
    args.work.mkdir(parents=True, exist_ok=True)
    cache = args.work / "cache" / f"{args.build}-{args.target}"
    with tempfile.TemporaryDirectory(dir=args.work, prefix="build-") as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with step("Check inputs and unpack tools"):
            prepare(cache, inputs, target)
        with step("Build APKs"):
            packages.build(manifest)
        if args.guest_only:
            apk = args.work / "EmulatteGuestService.apk"
            Path("packages", apk.name).replace(apk)
            print("On the connected development guest, install the update and restart Android:")
            print(f"adb install -r --allow-persistent {shlex.quote(str(apk))} && adb reboot")
            print("This requires the matching preinstalled app and policy. Repack for partition changes.")
            return
        with step("Unpack stock"):
            images.unpack(cache / archive, cache / target)
        if manifest["composer"]:
            with step("Build the composer"):
                manifest["composer"]["apex"] = composer.build(manifest["composer"],
                                                              args.work / "cache/composer")
        stamp_composer(manifest, manifest["composer"] and manifest["composer"]["apex"])
        with step("Install payload and compile policy"):
            changed = payload.install(manifest)
        with step("Rebuild partitions and sign images"):
            images.pack(changed)
        with step("Verify images from disk"):
            images.verify(cache / target, manifest)
            for path in sorted(Path("result").glob("*.img")):
                print(f"{sha256(path)}  {path.name}")
        output = args.work / Path(tmp).name.replace("build-", f"images-{args.build}-")
        Path("result").rename(output)
        print(f"Development images in {output}")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, ParseError, configparser.Error, subprocess.CalledProcessError) as error:
        sys.exit(f"remix: {error}")
