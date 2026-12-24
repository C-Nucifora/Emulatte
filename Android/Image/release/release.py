#!/usr/bin/env -S python3 -B
"""Re-sign Google's CI build as a player image with private keys on x86-64 Linux."""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import ZipFile

if __name__ == "__main__":
    sys.dont_write_bytecode = True

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "remix")]

import audit
import images
import keys
import packages
import payload
import remix
import target

PAYLOAD = HERE.parent / "remix/payload.json"
COMPOSER = "com.android.hardware.graphics.composer.ranchu.apex"
# The signer takes these by option. target.set_misc_info names the rest.
AVB_OPTIONS = ("vbmeta", "boot", "init_boot", "vbmeta_system", "system_other")


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="private work directory outside the checkout")
    parser.add_argument("--keys", type=Path, required=True, help="private key folder, see keys.py")
    parser.add_argument("--version", type=int, required=True, help="release number, raised for every release")
    parser.add_argument("--composer", type=Path, help="replacement Ranchu composer APEX")
    parser.add_argument("--build", default=remix.DEFAULT_BUILD, help="Android CI build ID")
    parser.add_argument("--target", default=remix.DEFAULT_TARGET, help="Android CI target including variant")
    args = parser.parse_args(argv)
    args.work = args.work.resolve()
    args.guest_only = False
    if args.work.is_relative_to(keys.ROOT):
        parser.error("choose a work directory outside the repository")
    if args.version < 1:
        parser.error("the release number starts at 1")
    if args.composer:
        args.composer = args.composer.resolve(strict=True)
    return args


def sign_command(source, output, directory, plan, certificates, payloads):
    """Name every key. The signer's -d option skips APEX, NFC and Bluetooth keys."""
    command = ["sign_target_files_apks", "-p", ".", "-o"]
    for old, new in certificates.items():
        command += ["-k", f"{old}={directory / new}"]
    for apex, (certificate, key) in plan.items():
        command += ["-e", f"{apex}={directory / certificates[certificate]}",
                    "--extra_apex_payload_key", f"{apex}={directory / payloads[key]}.pem"]
    for name in AVB_OPTIONS:
        command += [f"--avb_{name}_key", str(directory / keys.AVB),
                    f"--avb_{name}_algorithm", "SHA256_RSA4096"]
    return command + [str(source), str(output)]


def apex_name(path):
    return json.loads(subprocess.check_output(["deapexer", "info", path], text=True))["name"]


def replace_composer(tree, apex):
    place = tree / "VENDOR/apex" / COMPOSER
    if apex_name(apex) != apex_name(place):
        raise ValueError("the replacement composer has another APEX name")
    shutil.copyfile(apex, place)


def prepare_tree(archive, args, manifest, directory):
    tree = Path("tree")
    subprocess.run(["unzip", "-q", archive, "-x", "IMAGES/*", "-d", tree], check=True)
    patterns = audit.published(Path("ota"), tree)
    if args.composer:
        replace_composer(tree, args.composer)
    with target.image_layout(tree) as fs:
        target.enforce_su(fs)
        payload.install(manifest)
        target.precompile(fs, "policy")
    removed = target.removed()
    target.remove(tree, removed)
    target.set_properties(tree, args.build, args.version, manifest)
    target.set_misc_info(tree / "META/misc_info.txt", directory / keys.AVB, args.build, args.version)
    target.register(tree / "META/apkcerts.txt", manifest)
    certificates, payloads = keys.table()
    plan = target.signing_plan(tree, certificates, payloads)
    names = {p.stem + ".apex": apex_name(p) for p in target.packages(tree) if p.suffix != ".apk"}
    target.same_name_same_key(plan, names)
    subprocess.run(["zip", "-q", "-1", "-y", "-r", "../unsigned.zip", "."], cwd=tree, check=True)
    shutil.rmtree(tree)
    return plan, patterns, removed


def sign(directory, plan, log):
    certificates, payloads = keys.table()
    command = sign_command(Path("unsigned.zip").absolute(), Path("signed.zip").absolute(),
                           directory, plan, certificates, payloads)
    # mac_permissions.xml keeps a test certificate if the signer cannot find
    # the published one. otatools holds them, so run from there.
    with log.open("w") as out:
        result = subprocess.run(command, cwd="ota", stdout=out, stderr=subprocess.STDOUT)
    if result.returncode:
        raise ValueError(f"signing failed. The log names key files but holds no keys: {log}")
    Path("unsigned.zip").unlink()


def assemble(stock):
    subprocess.run(["img_from_target_files", "signed.zip", "img.zip"], check=True)
    Path("result").mkdir()
    names = [*images.CHAINS, "vendor_boot", "super", "vbmeta"]
    with ZipFile("img.zip") as z:
        for name in names:
            z.extract(name + ".img", "result")
    # The signer never builds userdata. The stock template is empty.
    with ZipFile(stock) as z, z.open("IMAGES/userdata.img") as source:
        with Path("result/userdata.img").open("wb") as out:
            shutil.copyfileobj(source, out)


def main(argv):
    args = arguments(argv)
    directory = keys.check(args.keys)
    inputs, _, stock = remix.pins(args)
    inputs.pop(next(n for n in inputs if "-img-" in n))
    manifest = payload.load(PAYLOAD)
    # replace_composer installs --composer before signing. The repacker's option names patches to
    # build, and payload.install would look for an APEX that nothing here builds.
    manifest["composer"] = None
    print(f"Composer: {args.composer or 'stock, without the resize patch. See --composer.'}")
    remix.stamp(manifest, args.build, PAYLOAD, args.composer)
    remix.stamp_composer(manifest, args.composer)
    variant = args.target.rsplit("-", 1)[1]
    manifest["properties"]["system_ext"]["ro.emulatte.stock_variant"] = variant
    print(f"Release {args.version} of stock {args.target} build {args.build}. Compiled code stays {variant}.")
    os.umask(0o022)
    args.work.mkdir(parents=True, exist_ok=True)
    cache = args.work / "cache" / f"{args.build}-{args.target}"
    with tempfile.TemporaryDirectory(dir=args.work, prefix="release-") as tmp:
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with remix.step("Check inputs and unpack tools"):
            remix.prepare(cache, inputs, stock)
        with remix.step("Build APKs"):
            packages.build(manifest)
        with remix.step("Edit target files"):
            plan, patterns, removed = prepare_tree(cache / stock, args, manifest, directory)
        with remix.step("Sign everything"):
            log = args.work / "sign.log"
            sign(directory, plan, log)
        with remix.step("Assemble images"):
            assemble(cache / stock)
        with remix.step("Read the images back"):
            signed = audit.verify("signed.zip", directory, manifest, patterns, removed)
            sums = [f"{remix.sha256(p)}  {p.name}" for p in sorted(Path("result").glob("*.img"))]
            print("\n".join(sums))
        name = re.sub(r"[^\w.-]", "", f"player-{args.build}.{args.version}-{Path(tmp).name[8:]}")
        output = args.work / name
        Path("result").rename(output)
        (args.work / f"{name}.signers.json").write_text(json.dumps(signed, indent=1, sort_keys=True) + "\n")
        print(f"Images in {output}")
        print("Nothing booted. Check the image on a Mac before release.")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"release: {error}")
