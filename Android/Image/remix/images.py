"""Rebuild the modified EROFS partitions and verify the assembled images."""

import re
import uuid
from pathlib import Path
from shlex import split
from subprocess import check_output, run
from zipfile import ZipFile

import composer
import packages
import policy
import product
import raw_super

VERIFY = Path(__file__).resolve().parents[1] / "verify-images.sh"
KEY = "keys/rsa4096.pem"
CHAINS = {"boot": 2, "init_boot": 3, "vbmeta_system": 1,
          "vbmeta_system_dlkm": 5, "vbmeta_vendor_dlkm": 4}
UNCHANGED = ("boot.img", "init_boot.img", "vendor_boot.img", "userdata.img")


def call(*args):
    run(args, check=True)


def extract(super_image, directory, *, keep_raw=False):
    lp = directory / "lp"
    lp.mkdir(parents=True)
    raw = directory / "super.raw"
    call("simg2img", super_image, raw)
    call("lpunpack", raw, lp)
    if not keep_raw:
        raw.unlink()
    (directory / "fs").mkdir()
    for name in ("system", "system_ext", "vendor", "product", "odm"):
        call("fsck.erofs", f"--extract={directory}/fs/{name}", lp / f"{name}_a.img")


def unpack(archive, target):
    call("unzip", "-q", archive, *UNCHANGED, "super.img", "-d", "result")
    call("unzip", "-q", target, "META/file_contexts.bin", "META/misc_info.txt",
         "META/*_filesystem_config.txt", "META/*_erofs_compress_hints.txt")
    extract("result/super.img", Path("."))
    Path("result/super.img").unlink()


def rebuild(name, meta):
    old = Path(f"lp/{name}_a.img")
    new = Path(f"{name}.img")
    with old.open("rb") as f:
        f.seek(1024)
        if f.read(4) != bytes.fromhex("e2e1f5e0"):
            raise ValueError(f"expected EROFS in {old}")
        f.seek(1024 + 48)
        fsid = uuid.UUID(bytes=f.read(16))
    call("mkfs.erofs", "-z", meta[name + "_erofs_compressor"], "-b", "4096",
         "--compress-hints", f"META/{name}_erofs_compress_hints.txt",
         "--mount-point", name, "--fs-config-file", f"META/{name}_filesystem_config.txt",
         "--file-contexts", "META/file_contexts.bin", "-T", "1230768000", "-U", str(fsid),
         new, f"fs/{name}")
    call("fsck.erofs", "--extract", new)
    info = check_output(["avbtool", "info_image", "--image", old], text=True)
    salt = next(line.split()[-1] for line in info.splitlines() if line.strip().startswith("Salt:"))
    call("avbtool", "add_hashtree_footer", "--image", new, "--partition_name", name,
         "--salt", salt, *split(meta[f"avb_{name}_add_hashtree_footer_args"]))
    new.replace(old)


def vbmeta(meta, name, members, extra=()):
    descriptors = []
    for member in members:
        image = "result/vendor_boot.img" if member == "vendor_boot" else f"lp/{member}_a.img"
        descriptors += ["--include_descriptors_from_image", image]
    call("avbtool", "make_vbmeta_image", "--output", f"result/{name}.img",
         "--algorithm", meta[f"avb_{name}_algorithm"], "--key", KEY,
         *split(meta[f"avb_{name}_args"]), *descriptors, *extra)


def pack(changed):
    meta = dict(line.split("=", 1) for line in Path("META/misc_info.txt").read_text().splitlines()
                if "=" in line and not line.startswith("#"))
    for name in sorted(changed):
        rebuild(name, meta)

    chains = []
    call("avbtool", "extract_public_key", "--key", KEY, "--output", "test.avbpubkey")
    for name in CHAINS:
        if name.startswith("vbmeta_"):
            vbmeta(meta, name, meta[f"avb_{name}"].split())
        slot = meta[f"avb_{name}_rollback_index_location"]
        chains += ["--chain_partition", f"{name}:{slot}:test.avbpubkey"]
    # The Mac has no pvmfw disk. Omit its standalone hash and property.
    vbmeta(meta, "vbmeta", ["odm", "odm_dlkm", "vendor", "vendor_boot"], chains)

    cmd = ["lpmake", "--metadata-size", "65536", "--metadata-slots", "3", "--virtual-ab",
           "--super-name", "super", "--device", "super:" + meta["super_super_device_size"]]
    for group in meta["super_partition_groups"].split():
        for slot in "ab":
            cmd += ["--group", f"{group}_{slot}:" + meta[f"super_{group}_group_size"]]
        for part in meta[f"super_{group}_partition_list"].split():
            for slot in "ab":
                name = f"{part}_{slot}"
                image = Path(f"lp/{name}.img")
                size = image.stat().st_size
                cmd += ["--partition", f"{name}:readonly:{size}:{group}_{slot}"]
                if size:
                    cmd += ["--image", f"{name}={image}"]
    call(*cmd, "--sparse", "--output", "result/super.img")


def verify_avb():
    avb = Path("audit/avb")
    avb.mkdir()
    for path in Path("audit/lp").glob("*_a.img"):
        (avb / path.name.replace("_a.img", ".img")).symlink_to(path.absolute())
    for path in Path("result").glob("*.img"):
        (avb / path.name).symlink_to(path.absolute())
    args = []
    for name, slot in CHAINS.items():
        args += ["--expected_chain_partition", f"{name}:{slot}:test.avbpubkey"]
    call("avbtool", "verify_image", "--image", avb / "vbmeta.img", "--key", KEY,
         "--follow_chain_partitions", *args)


def verify_settings(fs, manifest):
    for name in manifest["remove_files"]:
        if (fs / name).exists():
            raise ValueError(f"stock file still present: {name}")
    for entry in manifest["files"]:
        if (fs / entry["destination"]).read_bytes() != entry["source"].read_bytes():
            raise ValueError(f"wrong file: {entry['destination']}")
    option = manifest["composer"]
    if option and (fs / composer.APEX).read_bytes() != option["apex"].read_bytes():
        raise ValueError(f"wrong composer: {composer.APEX}")
    for name in product.STOCK_AUDIO:
        if not (fs / "vendor/etc" / name).is_file():
            raise ValueError(f"missing stock audio policy: {name}")
    for part, updates in manifest["properties"].items():
        path = fs / part / ("build.prop" if part == "vendor" else "etc/build.prop")
        actual = {}
        for line in path.read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep:
                actual.setdefault(key.strip().rstrip("? "), []).append(value)
        for key, value in updates.items():
            if actual.get(key, []) != ([] if value is None else [value]):
                raise ValueError(f"{path}: unexpected assignments for {key}: {actual.get(key)}")


def verify(target, manifest):
    call(VERIFY, "result")
    with ZipFile(target) as stock:
        for name in UNCHANGED:
            with stock.open("IMAGES/" + name) as original, Path("result", name).open("rb") as actual:
                while True:
                    chunk = original.read(1024 * 1024)
                    if chunk != actual.read(1024 * 1024):
                        raise ValueError(f"{name} differs from target files")
                    if not chunk:
                        break

    extract("result/super.img", Path("audit"), keep_raw=True)
    verify_avb()
    for image in Path("lp").glob("*.img"):
        call("cmp", image, Path("audit/lp") / image.name)
    fs = Path("audit/fs")
    call("diff", "-qr", "--no-dereference", "fs", fs)
    verify_settings(fs, manifest)
    policy.compile_policy(fs)
    framework = fs / "system/system/framework/framework-res.apk"
    platform = packages.certificate(framework)
    for app in manifest["apps"] + manifest["overlays"]:
        name = app["name"]
        folder = "overlay" if "resources" in app else f"priv-app/{name}"
        apk = fs / app["partition"] / folder / f"{name}.apk"
        if packages.certificate(apk) != platform:
            raise ValueError(f"wrong platform certificate on {apk}")
        call("zipalign", "-c", "-P", "16", "4", apk)
        if name == packages.GUEST:
            lib = apk.parent / "lib/arm64" / packages.LIBRARY
            with ZipFile(apk) as z:
                for library in packages.guest_libraries(app):
                    if z.read("lib/arm64-v8a/" + library) != (lib.parent / library).read_bytes():
                        raise ValueError(f"standalone and packaged {library} differ")
            if "Java_org_local_emulatte_guest_VsockServer_peerCid" not in check_output(
                    ["readelf", "-Ws", lib], text=True):
                raise ValueError("guest JNI library lacks peerCid")
        if name == "EmulatteDisplays":
            resources = check_output(["aapt2", "dump", "resources", apk], text=True)
            if not re.search(r"bool/config_localDisplaysMirrorContent\s+\(\) false", resources):
                raise ValueError("display overlay does not disable mirroring")
    # Publish the same raw file lpunpack read. The engine can clone it on APFS.
    finish_super(Path("result"), Path("audit/super.raw"))
    print("Verified both slots, partition contents, SELinux, APKs and JNI")


def finish_super(result, raw):
    original = result / "super.img"
    with original.open("rb") as sparse, raw.open("rb") as expanded:
        raw_super.check_raw(sparse, expanded)
    raw.replace(original)
    call(VERIFY, result)
