"""Turn the stock target-files tree into the player's before anything is signed."""

import hashlib
import re
import shutil
from contextlib import contextmanager
from pathlib import Path

import payload

HERE = Path(__file__).resolve().parent
STOCK = ("aosp_cf_arm64_only_phone", "vsoc_arm64_only")
PLAYER = ("aosp_player_cf_arm64", "player_arm64")
# The repacker expects the layout of unpacked images.
LAYOUT = {"SYSTEM": "fs/system/system", "SYSTEM_EXT": "fs/system_ext", "PRODUCT": "fs/product",
          "VENDOR": "fs/vendor", "ODM": "fs/odm", "META": "META"}
# What build/soong's gen_build_prop.py at dd2b84ae and post_process_props.py do
# differently for user. AOSP can already set ro.debuggable=0 in a userdebug build.
USER = {
    "ro.debuggable": "0",
    "ro.adb.secure": "1",
    "persist.sys.usb.config": "none",
    "persist.debug.dalvik.vm.core_platform_api_policy": None,
    "dalvik.vm.lockprof.threshold": None,
}
# cuttlefish.patch removes this from the product partition.
ADB = {"persist.adb.tcp.port": None}
DLKM = ("vbmeta_system_dlkm", "vbmeta_vendor_dlkm")
# Every signed vbmeta struct in the image. The engine keeps an index for each.
ROLLBACK = {"avb_boot_add_hash_footer_args", "avb_init_boot_add_hash_footer_args",
            "avb_system_other_add_hashtree_footer_args", "avb_vbmeta_args", "avb_vbmeta_system_args",
            *(f"avb_{name}_args" for name in DLKM)}
PLATFORM = "build/make/target/product/security/platform"
PERMISSIVE = "(typepermissive su)\n"


@contextmanager
def image_layout(tree):
    """Lend the partition folders to the repacker, then put them back."""
    for name, place in LAYOUT.items():
        Path(place).parent.mkdir(parents=True, exist_ok=True)
        (tree / name).rename(place)
    yield Path("fs")
    for name, place in LAYOUT.items():
        Path(place).rename(tree / name)


def removed(path=HERE / "removed.txt"):
    return [line for line in path.read_text().splitlines() if line and not line.startswith("#")]


def remove(tree, names):
    for name in names:
        path = tree / name
        if path.is_dir() and not path.is_symlink():
            raise ValueError(f"expected a file: {name}")
        path.unlink()


def digest(directory, name, version):
    data = (directory / f"{name}_sepolicy.cil").read_bytes()
    return hashlib.sha256(data + (directory / f"mapping/{version}.cil").read_bytes()).hexdigest() + "\n"


def enforce_su(fs, version="202604"):
    """Take the su domain out of permissive mode. userdebug policy leaves it there."""
    selinux = fs / "system/system/etc/selinux"
    cil = selinux / "plat_sepolicy.cil"
    text = cil.read_text()
    if text.count(PERMISSIVE) != 1 or text.count("(typepermissive ") != 1:
        raise ValueError("expected su to be the only permissive domain")
    cil.write_text(text.replace(PERMISSIVE, ""))
    (selinux / "plat_sepolicy_and_mapping.sha256").write_text(digest(selinux, "plat", version))


def precompile(fs, policy):
    """Install the checked policy so init loads it and never the stock one."""
    odm = fs / "odm/etc/selinux"
    shutil.copyfile(policy, odm / "precompiled_sepolicy")
    for name, directory in (("plat", "system/system"), ("system_ext", "system_ext"), ("product", "product")):
        file = f"{name}_sepolicy_and_mapping.sha256"
        shutil.copyfile(fs / directory / "etc/selinux" / file, odm / f"precompiled_sepolicy.{file}")


def identify(text, build, version):
    """Name the player in property lines or AVB arguments and call the variant user."""
    release = f"{build}.{version}"

    def words(key, value):
        for old, new in zip(STOCK, PLAYER):
            value = re.sub(rf"(?<![\w]){old}(?![\w])", new, value)
        value = re.sub(r"(?<![a-z])userdebug(?![a-z])", "user", value)
        # The same number can occur in the OS version, patch date or rollback index.
        if key.endswith(".version.incremental") and value == build:
            return release
        if key.endswith((".description", ".display.id")):
            # AOSP uses "product-variant release build_id build_number tags".
            return re.sub(rf"^(\S+\s+\S+\s+\S+\s+){re.escape(build)}(?=\s|$)", rf"\g<1>{release}", value)
        if key.endswith(".fingerprint") or key.startswith("avb_"):
            return value.replace(f"/{build}:user/", f"/{release}:user/")
        return value

    lines = []
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        if sep and re.fullmatch(r"ro\.(product\.)?(\w+\.)?(name|device|build\.(\w+\.)*"
                                r"(type|fingerprint|flavor|description|id|incremental))|"
                                r"avb_\w+_args|build_type", key):
            line = key + sep + words(key, value)
        lines.append(line)
    return "\n".join(lines) + "\n"


def property_files(tree):
    for path in sorted(tree.rglob("*")):
        if path.name in ("build.prop", "prop.default", "default.prop") and not path.is_symlink():
            yield path


def set_properties(tree, build, version, manifest):
    ours = {k: v for props in manifest["properties"].values() for k, v in props.items()}
    for path in property_files(tree):
        text = identify(path.read_text(), build, version)
        present = {line.partition("=")[0].rstrip("? ") for line in text.splitlines()}
        updates = {k: v for k, v in {**USER, **ADB}.items()
                   if k in present or path == tree / "SYSTEM/build.prop"}
        # The recovery ramdisk carries a copy of every partition's properties.
        if path.name == "prop.default":
            updates.update({k: v for k, v in ours.items() if k in present})
        path.write_text(payload.properties(text, updates))


def set_misc_info(path, avb_key, build, version, rollback):
    """Name our AVB key where the signer cannot, drop pvmfw and raise the rollback indexes.

    Google's index is the time of the security patch level. Adding a release
    number keeps that order and tells releases with one patch level apart.
    Return the new index.
    """
    text = identify(path.read_text(), build, version)
    lines, replaced = [], set()
    indexes = dict(re.findall(r"^(\w+)=.*--rollback_index (\d+)", text, re.M))
    if indexes.keys() != ROLLBACK or len(set(indexes.values())) != 1:
        raise ValueError("misc_info.txt does not set one rollback index everywhere")
    index = int(indexes["avb_vbmeta_args"]) + rollback
    text = re.sub(r"--rollback_index \d+", f"--rollback_index {index}", text)
    for line in text.splitlines():
        key = line.partition("=")[0]
        if key in ("has_pvmfw", "pvmfw_size") or key.startswith("avb_pvmfw_"):
            continue
        for name in DLKM:
            if key == f"avb_{name}_key_path":
                line = f"{key}={avb_key}"
                replaced.add(name)
        lines.append(line)
    if replaced != set(DLKM):
        raise ValueError("misc_info.txt lacks the DLKM vbmeta keys")
    # Stock has no key for system_other, and the signer drops a key it did not find here.
    if any(line.startswith("avb_system_other_key_path=") for line in lines):
        raise ValueError("misc_info.txt already names a system_other key")
    lines.append(f"avb_system_other_key_path={avb_key}")
    path.write_text("\n".join(lines) + "\n")
    return index


def register(path, manifest):
    """List our APKs so the signer gives them our platform key."""
    lines = path.read_text().rstrip("\n").splitlines()
    for app in manifest["apps"] + manifest["overlays"]:
        name = app["name"] + ".apk"
        if any(line.startswith(f'name="{name}"') for line in lines):
            raise ValueError(f"stock already has {name}")
        lines.append(f'name="{name}" certificate="{PLATFORM}.x509.pem" '
                     f'private_key="{PLATFORM}.pk8" partition="{app["partition"]}"')
    path.write_text("\n".join(lines) + "\n")


def packages(tree):
    """Enumerate the same installed packages before signing and on readback."""
    for path in sorted(tree.rglob("*")):
        if path.suffix not in (".apk", ".apex", ".capex") or path.is_symlink() or not path.is_file():
            continue
        relative = path.relative_to(tree)
        if relative.parts[0] in ("IMAGES", "META"):
            continue
        # Cuttlefish shared/device.mk at 2258630a sets PRODUCT_COMPRESSED_APEX := false.
        if path.suffix == ".capex":
            raise ValueError(f"unexpected compressed APEX: {relative}")
        yield path


def signing_plan(tree, certificates, payloads):
    """Return (APEX name: (certificate, payload key)). Fail on a key without a replacement."""
    def rows(name):
        for line in (tree / "META" / name).read_text().splitlines():
            row = dict(re.findall(r'(\w+)="([^"]*)"', line))
            if "name" in row:
                yield row["name"], row

    apks, apexes = dict(rows("apkcerts.txt")), dict(rows("apexkeys.txt"))
    plan = {}
    for path in packages(tree):
        if path.suffix == ".apk":
            certificate = apks.get(path.name, {}).get("certificate", "no entry")
        else:
            row = apexes.get(path.stem + ".apex", {})
            certificate, key = row.get("container_certificate", "no entry"), row.get("private_key")
            if key not in payloads:
                raise ValueError(f"no replacement payload key for {path.name}: {key}")
        source = certificate.removesuffix(".x509.pem")
        if source not in certificates:
            raise ValueError(f"no replacement certificate for {path.name}: {certificate}")
        if path.suffix != ".apk":
            plan[path.stem + ".apex"] = (source, key)
    return plan


def same_name_same_key(plan, names):
    """apexd installs none of the APEXes that share a name if their payload keys differ."""
    keys = {}
    for file, name in names.items():
        keys.setdefault(name, set()).add(plan[file][1])
    for name, used in keys.items():
        if len(used) > 1:
            raise ValueError(f"APEXes named {name} need one payload key, found {len(used)}")
