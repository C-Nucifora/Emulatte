"""Read the player's generated product overlays and named system_ext overlay before signing."""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile
from zipfile import ZipFile

import keys
import overlay_values
import remix


# Low to high in Android 17's PackagePartitions. OverlayConfig can override this order.
PARTITIONS = ("SYSTEM", "VENDOR", "ODM", "OEM", "PRODUCT", "SYSTEM_EXT")
NAMED = "EmulatteFrameworkOverlay"


def providers(entries):
    """Soong merges each target's PRODUCT_PACKAGE_OVERLAYS into one resource package."""
    result = {}
    for entry in entries:
        target = entry.get("target", "android")
        package = entry["package"] if entry["name"] == NAMED else target + ".auto_generated_rro_product__"
        if package in result:
            raise ValueError(f"duplicate player overlay {package}")
        result[package] = dict(entry, resources=remix.ROOT / entry["resources"],
                               package=package, target=target, priority=1)
    return result


def target_path(path):
    # EROFS extraction puts SYSTEM at fs/system/system. The ZIP starts at SYSTEM.
    partition, rest = path.split("/", 1)
    if partition == "system":
        rest = rest.removeprefix("system/")
    return partition.upper() + "/" + rest


def copy_apk(archive, name, directory):
    # members() has already checked the ZIP names. Never use a member as an output path.
    apk = directory / "input.apk"
    with archive.open(name) as src, apk.open("wb") as output:
        shutil.copyfileobj(src, output)
    return apk


def check_provider(apk, name, sections, entry, certificate, values):
    generated = entry["name"] != NAMED
    if generated and not name.startswith("PRODUCT/overlay/"):
        raise ValueError(f"expected a generated product overlay, found {name}")
    if not generated and name != f"SYSTEM_EXT/overlay/{NAMED}.apk":
        raise ValueError(f"unexpected path for {NAMED}: {name}")
    if certificate != keys.TESTKEY:
        raise ValueError(f"expected the default certificate registration for {name}")
    with ZipFile(apk) as overlay:
        if any(member.endswith((".dex", ".so")) for member in overlay.namelist()):
            raise ValueError(f"unexpected code in {name}")
    overlay_values.check_manifest(sections, entry["package"], entry["target"], entry["priority"], generated=generated)
    checked = overlay_values.check_values(name, entry, values, generated=generated)
    return dict(path=name, target=entry["target"], priority=entry["priority"], sha256=remix.sha256(apk),
                replacementCertificate=keys.table()[0][certificate], resources=sorted(checked))


def rank(name, priority):
    return PARTITIONS.index(name.split("/")[0]), priority


def lower_priority(providers, others):
    """A different configuration can beat our default even on an earlier partition."""
    lower = []
    for target, key, name, priority, lines in others:
        owner, = (item for item in providers.values() if item["target"] == target and key in item["resources"])
        if (rank(name, priority) >= rank(owner["path"], owner["priority"])
                or len(lines) != 1 or not lines[0].startswith("() ")):
            raise ValueError(f"review competing {target}:{key} in {name}")
        lower.append(dict(path=name, target=target, resource=key, priority=priority))
    return lower


def inspect(archive, files, entries, registrations, tools):
    """Check known default providers. Leave the active idmaps and user state to the boot test."""
    aapt2 = tools.resolve() / "aapt2"
    planned = providers(entries)
    targets = {}
    for entry in planned.values():
        targets.setdefault(entry["target"], set()).update(overlay_values.expected(entry["resources"]))
    configs = {"PRODUCT/overlay/partition_order.xml", *(p + "/overlay/config/config.xml" for p in PARTITIONS)}
    for name in sorted(configs.intersection(archive.namelist())):
        raise ValueError(f"review overlay precedence in {name}")
    found, others = {}, []
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        for target, names in targets.items():
            name = target_path(overlay_values.TARGETS[target])
            if name not in files:
                raise ValueError(f"missing overlay target {name}")
            apk = copy_apk(archive, name, folder)
            overlay_values.check_target(apk, target, names, aapt2=aapt2)
        for name in sorted(files):
            part, _, suffix = name.partition("/")
            if part not in PARTITIONS or not suffix.startswith("overlay/") or not name.endswith(".apk"):
                continue
            apk = copy_apk(archive, name, folder)
            sections = overlay_values.read_manifest(apk, aapt2=aapt2)
            package = json.loads(sections.get("manifest", {}).get("package", "null"))
            attrs = sections.get("overlay", {})
            target = json.loads(attrs.get("targetPackage", "null"))
            if not isinstance(package, str) or not package or not isinstance(target, str) or not target:
                raise ValueError(f"missing overlay package or target in {name}")
            if package in found:
                raise ValueError(f"duplicate overlay package {package}")
            if package not in planned and (target not in targets or attrs.get("isStatic") != "true"):
                continue
            if "resourcesMap" in attrs:
                raise ValueError(f"review explicit resource mapping in {name}")
            dump = subprocess.check_output([aapt2, "dump", "resources", apk], text=True)
            values = overlay_values.resources(dump, package)
            if package in planned:
                found[package] = check_provider(apk, name, sections, planned[package], registrations.get(name), values)
            if target == "android" and any("org.local.emulatte.guest" in row
                                           for row in values.get("array/config_companionDevicePackages", [])):
                raise ValueError(f"lab companion grant in {name}")
            own = found[package]["resources"] if package in found else []
            for key in sorted((values.keys() & targets[target]).difference(own)):
                others.append((target, key, name, int(attrs.get("priority", 0)), values[key]))
    missing = sorted(planned.keys() - found.keys())
    if missing:
        raise ValueError(f"missing player overlays: {', '.join(missing)}")
    return dict(providers=found, lowerPriority=lower_priority(found, others),
                scope="Compiled defaults and manifest order. Check active overlays after boot.")
