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
import compare
import composer
import fsverity
import images
import keys
import ota_certs
import packages
import payload
import remix
import services
import system_other
import target

PAYLOAD = HERE.parent / "remix/payload.json"
# The signer takes these by option. target.set_misc_info names the rest.
AVB_OPTIONS = ("vbmeta", "boot", "init_boot", "vbmeta_system", "system_other")


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="private work directory outside the checkout")
    parser.add_argument("--keys", type=Path, required=True, help="private key folder, see keys.py")
    parser.add_argument("--version", type=int, required=True, help="release number, raised for every release")
    parser.add_argument("--rollback", type=int, metavar="RELEASE",
                        help="release whose rollback index this one carries, by default its own. Leave the default")
    parser.add_argument("--earlier", type=Path, action="append", default=[], metavar="FILE",
                        help="facts file or package manifest of an earlier release, whose number is taken. Repeat it")
    parser.add_argument("--lab-only-keep-log-stream", dest="keep", action="store_const", const=("seriallogging",),
                        default=(), help="send all Android logs to the Mac without consent. Never ship this image")
    parser.add_argument("--without-system-other", dest="other", action="store_false",
                        help="leave out the compiled app code that Android copies on its first boot")
    parser.add_argument("--composer", type=Path, help="replacement Ranchu composer APEX")
    parser.add_argument("--stock-composer", action="store_true",
                        help="keep Google's composer, which cannot resize a display")
    parser.add_argument("--build", default=remix.DEFAULT_BUILD, help="Android CI build ID")
    parser.add_argument("--target", default=remix.DEFAULT_TARGET, help="Android CI target including variant")
    args = parser.parse_args(argv)
    args.work = args.work.resolve()
    args.guest_only = False
    if args.work.is_relative_to(keys.ROOT):
        parser.error("choose a work directory outside the repository")
    if args.version < 1:
        parser.error("the release number starts at 1")
    if args.rollback is None:
        args.rollback = args.version
    if not 1 <= args.rollback <= args.version:
        parser.error("--rollback names this release or an earlier one")
    if args.composer:
        args.composer = args.composer.resolve(strict=True)
    if args.composer and args.stock_composer:
        parser.error("choose --composer or --stock-composer")
    return args


def sign_command(source, output, directory, plan, certificates, payloads, other=True):
    """Name every key. The signer's -d option skips APEX, NFC and Bluetooth keys."""
    command = ["sign_target_files_apks", "-p", ".", "-o"]
    for old, new in certificates.items():
        command += ["-k", f"{old}={keys.SIGNING_ALIAS / new}"]
    for apex, (certificate, key) in plan.items():
        command += ["-e", f"{apex}={directory / certificates[certificate]}",
                    "--extra_apex_payload_key", f"{apex}={directory / payloads[key]}.pem"]
    for name in AVB_OPTIONS if other else AVB_OPTIONS[:-1]:
        command += [f"--avb_{name}_key", str(directory / keys.AVB),
                    f"--avb_{name}_algorithm", "SHA256_RSA4096"]
    return command + [str(source), str(output)]


def apex_name(path):
    return json.loads(subprocess.check_output(["deapexer", "info", path], text=True))["name"]


def choose_composer(args, manifest):
    """Decide which composer the release carries. By default it is the development image's."""
    if args.stock_composer:
        manifest["composer"] = None
        print("Composer: stock, as --stock-composer asks. It cannot resize a display.")
    elif args.composer:
        manifest["composer"] = {"apex": args.composer}
        print(f"Composer: {args.composer}, as --composer asks. Nothing here checks how it was built.")
    elif manifest["composer"]:
        patches = ", ".join(p.name for p in manifest["composer"]["patches"])
        print(f"Composer: built here from the pinned source with {patches}, as in the development image.")
    else:
        print("Composer: stock. The payload names no composer patch.")


def obtain_composer(manifest, cache):
    """Leave the APEX to install in the composer option, as the repacker does, and stamp it.

    Run inside target.image_layout. The repacker's build reads the stock APEX, the system
    libraries and the OTA tools from there, and applies the same checks.
    """
    option = manifest["composer"]
    if option and "patches" in option:
        with remix.step("Build the composer"):
            option["apex"] = composer.build(option, cache)
    elif option and apex_name(option["apex"]) != apex_name(Path("fs") / composer.APEX):
        raise ValueError("the replacement composer has another APEX name")
    # The stamp names the APEX before signing changes it, which is the file the pins name.
    remix.stamp_composer(manifest, option and option["apex"])


def verify_composer(option):
    """Signing gives the composer APEX our keys. Its files must be the ones that went in.

    Run after audit.verify, which unpacks every signed APEX.
    """
    if not option:
        return
    unsigned, signed = Path("audit/composer"), Path("audit/apex") / (composer.APEX + "!")
    images.call("deapexer", "--debugfs_path", "ota/bin/debugfs_static",
                "--fsckerofs_path", "ota/bin/fsck.erofs", "extract", option["apex"], unsigned)
    expected = audit.payload_files(unsigned)
    if composer.SERVICE not in expected or audit.payload_files(signed) != expected:
        raise ValueError(f"the image does not carry the files of {option['apex']}")
    print(f"The composer in the image has the files of {option['apex']}")


def prepare_tree(archive, args, manifest, directory):
    tree = Path("tree")
    subprocess.run(["unzip", "-q", archive, "-x", "IMAGES/*", "-d", tree], check=True)
    patterns = audit.published(Path("ota"), tree)
    with target.image_layout(tree) as fs:
        target.enforce_su(fs)
        obtain_composer(manifest, args.work / "cache/composer")
        payload.install(manifest)
        target.precompile(fs, "policy")
    removed = target.removed()
    target.remove(tree, removed)
    services.remove(tree, args.keep)
    system_other.require_check(tree)
    target.set_properties(tree, args.build, args.version, manifest)
    index = target.set_misc_info(tree / "META/misc_info.txt", directory / keys.AVB,
                                 args.build, args.version, args.rollback)
    if not args.other:
        system_other.leave_out(tree, target.property_files(tree))
    target.register(tree / "META/apkcerts.txt", manifest)
    certificates, payloads = keys.table()
    plan = target.signing_plan(tree, certificates, payloads)
    names = {p.stem + ".apex": apex_name(p) for p in target.packages(tree) if p.suffix != ".apk"}
    target.same_name_same_key(plan, names)
    metadata = fsverity.prepare(tree, directory / certificates[target.PLATFORM])
    subprocess.run(["zip", "-q", "-1", "-y", "-r", "../unsigned.zip", "."], cwd=tree, check=True)
    shutil.rmtree(tree)
    return plan, patterns, removed, index, metadata


def sign(directory, plan, log, other):
    certificates, payloads = keys.table()
    command = sign_command(Path("unsigned.zip").absolute(), Path("signed.zip").absolute(),
                           directory, plan, certificates, payloads, other)
    # mac_permissions.xml keeps a test certificate if the signer cannot find
    # the published one. otatools holds them, so run from there.
    # AOSP uses each mapped path as a member name inside otacerts.zip.
    # Give it a stable relative name without copying the private keys.
    alias = Path("ota") / keys.SIGNING_ALIAS
    alias.symlink_to(directory, target_is_directory=True)
    try:
        with log.open("w") as out:
            result = subprocess.run(command, cwd="ota", stdout=out, stderr=subprocess.STDOUT)
    finally:
        alias.unlink()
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
    compare.refuse_used(args.version, [*args.earlier, *sorted(args.work.glob("*.facts.json"))])
    inputs, _, stock = remix.pins(args)
    inputs.pop(next(n for n in inputs if "-img-" in n))
    manifest = payload.load(PAYLOAD)
    choose_composer(args, manifest)
    # A given composer that the checkout does not pin marks the revision. One built here is pinned.
    remix.stamp(manifest, args.build, PAYLOAD, args.composer)
    variant = args.target.rsplit("-", 1)[1]
    props = manifest["properties"]["system_ext"]
    props["ro.emulatte.stock_variant"] = variant
    if args.keep:
        props["ro.emulatte.features"] += " " + services.LAB_LOG_STREAM
        print("Lab only. Android will send all logs to the Mac without consent.")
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
            plan, patterns, removed, index, metadata = prepare_tree(cache / stock, args, manifest, directory)
        with remix.step("Sign everything"):
            log = args.work / "sign.log"
            with ZipFile("unsigned.zip") as archive:
                info = compare.parse_props(archive.read("META/misc_info.txt").decode())
                expected = ota_certs.plan(archive, info)
            sign(directory, plan, log, args.other)
            with ZipFile("signed.zip") as archive:
                verified = ota_certs.verify_signed(archive, expected, directory)
                fsverity.verify_signed(archive, metadata)
        with remix.step("Assemble images"):
            assemble(cache / stock)
        with remix.step("Read the images back"):
            signed = audit.verify("signed.zip", directory, manifest, patterns, removed, index, args.other,
                                  lab_log_stream="seriallogging" in args.keep)
            compare.unpack_boot(Path("result"), Path("audit"))
            ota_certs.verify_images(verified, Path("audit/fs"), compare.ramdisk_files(Path("audit"), strict=True))
            print("System and vendor boot carry the expected public update certificates.")
            fsverity.verify_images(Path("audit/fs"), metadata)
            sums = [f"{remix.sha256(p)}  {p.name}" for p in sorted(Path("result").glob("*.img"))]
            print("\n".join(sums))
            verify_composer(manifest["composer"])
        name = re.sub(r"[^\w.-]", "", f"player-{args.build}.{args.version}-{Path(tmp).name[8:]}")
        output = args.work / name
        Path("result").rename(output)
        # Beside the folder. An image must not bring the key that vouches for it.
        shutil.copyfile("release.avbpubkey", args.work / f"{name}.avbpubkey")
        with remix.step("Read the facts for the packaging step"):
            compare.write_facts(output, args.work / f"{name}.facts.json", args.version, index, args.keep)
        (args.work / f"{name}.signers.json").write_text(json.dumps(signed, indent=1, sort_keys=True) + "\n")
        print(f"Images in {output}")
        print(f"Key for the engine's --avb-key in {output}.avbpubkey")
        if args.keep:
            print("Lab only. Never ship this image.")
        else:
            print("Nothing booted. Check the image on a Mac before release.")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"release: {error}")
