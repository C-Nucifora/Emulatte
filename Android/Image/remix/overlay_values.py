"""Compare the player's static Android overlays with the values in the checkout."""

import json
import re
from subprocess import check_output
from xml.etree import ElementTree as ET

TARGETS = {
    "android": "system/system/framework/framework-res.apk",
    "com.android.providers.settings": "system/system/priv-app/SettingsProvider/SettingsProvider.apk",
    "com.android.systemui": "system_ext/priv-app/SystemUI/SystemUI.apk",
}


def expected(directory):
    """Use the default configuration and preserve the order of arrays and tile lists."""
    values = {}
    for path in sorted(directory.glob("values/*.xml")):
        for entry in ET.parse(path).getroot():
            kind = entry.tag
            if not entry.get("name"):
                raise ValueError(f"unnamed resource in {path}")
            if kind == "string-array":
                kind = "array"
                if any(item.tag != "item" or not item.text for item in entry):
                    raise ValueError(f"unexpected array item in {path}")
                items = [item.text for item in entry]
                value = [f"() (array) size={len(items)}", json.dumps(items)]
            elif kind in ("bool", "integer", "string") and entry.text and not len(entry):
                text = entry.text.strip()
                value = ["() " + (json.dumps(text) if kind == "string" else text)]
            else:
                raise ValueError(f"unexpected resource type {kind} in {path}")
            key = f"{kind}/{entry.attrib['name']}"
            if key in values:
                raise ValueError(f"duplicate {key} in {directory}")
            values[key] = value
    if not values:
        raise ValueError(f"no default resources in {directory}")
    return values


def resources(dump, package, *, select=None):
    """Keep each configuration with its resource. A second configuration can override the first."""
    # Android 17 framework-res contains several tables with the same package ID.
    packages = set(re.findall(r"^Package name=(\S+) id=([0-9a-f]+)$", dump, re.M))
    if len(packages) != 1 or next(iter(packages))[0] != package:
        raise ValueError(f"expected the resource package {package}")
    values = {}
    key = None
    for line in dump.splitlines():
        line = line.strip()
        if line.startswith(("type ", "Package name=")):
            key = None
        elif line.startswith("resource "):
            match = re.fullmatch(r"resource 0x[0-9a-f]{8} (\S+)(?: .*)?", line)
            if not match:
                raise ValueError(f"unrecognised resource in {package}: {line}")
            key = match[1]
            if select is not None and key not in select:
                key = None
                continue
            if key in values:
                raise ValueError(f"duplicate {key} in {package}")
            values[key] = []
        elif key and line:
            values[key].append(line)
    return values


def read_manifest(apk, *, aapt2="aapt2"):
    """Read only the attributes on the named elements in aapt2's XML tree."""
    dump = check_output([aapt2, "dump", "xmltree", "--file", "AndroidManifest.xml", apk], text=True)
    sections = {}
    element = None
    android = "http://schemas.android.com/apk/res/android:"
    for line in dump.splitlines():
        line = line.strip()
        if line.startswith("E: "):
            element = line.split()[1]
            if element in sections:
                raise ValueError(f"{apk} has multiple {element} elements")
            if element in ("manifest", "application", "overlay"):
                sections[element] = {}
        elif line.startswith("A: ") and element in sections:
            name, _, value = line[3:].partition("=")
            if name.startswith(android):
                name = name[len(android):].split("(")[0]
            elif element == "overlay" or name == "hasCode":
                raise ValueError(f"unexpected attribute {name} in {apk}")
            if name in sections[element]:
                raise ValueError(f"{apk} repeats {name}")
            sections[element][name] = value.split(" (Raw: ")[0]
    return sections


def check_manifest(sections, package, target, priority, *, generated=False):
    if sections.get("manifest", {}).get("package") != json.dumps(package):
        raise ValueError(f"expected overlay package {package}")
    # AOSP's generated manifest omits the application element entirely.
    if ("application" in sections or not generated) and sections.get("application", {}).get("hasCode") != "false":
        raise ValueError(f"expected {package} to declare hasCode=false")
    if sections.get("overlay") != dict(targetPackage=json.dumps(target), isStatic="true", priority=str(priority)):
        raise ValueError(f"expected {package} to be a static overlay of {target} with priority {priority}")


def check_values(apk, entry, actual, *, generated=False):
    wanted = expected(entry["resources"])
    # Generated RROs can also contain the inherited phone product's settings.
    if generated:
        actual = {key: value for key, value in actual.items() if key in wanted}
    if entry["name"] == "EmulatteDisplays" and actual.get("bool/config_localDisplaysMirrorContent") != ["() false"]:
        raise ValueError("display overlay does not disable mirroring")
    for key in sorted(wanted.keys() | actual.keys()):
        if actual.get(key) != wanted.get(key):
            raise ValueError(f"{apk} has unexpected {key}: {actual.get(key)}, expected {wanted.get(key)}")
    return wanted


def verify(apk, entry):
    package = entry["package"]
    check_manifest(read_manifest(apk), package, entry.get("target", "android"), entry.get("priority", 999))
    dump = check_output(["aapt2", "dump", "resources", apk], text=True)
    return check_values(apk, entry, resources(dump, package))


def check_target(apk, package, keys, *, aapt2="aapt2"):
    """A preinstalled overlay with no targetName needs a target with no overlayable groups."""
    if check_output([aapt2, "dump", "overlayable", apk], text=True).strip():
        raise ValueError(f"review the overlayable groups declared by {package}")
    dump = check_output([aapt2, "dump", "resources", apk], text=True)
    defined = resources(dump, package, select=keys)
    missing = sorted(keys - defined.keys())
    if missing:
        raise ValueError(f"{package} lacks overlay targets: {', '.join(missing)}")
    return defined


def verify_image(fs, overlays):
    targets = {}
    for entry in overlays:
        target = entry.get("target", "android")
        apk = fs / entry["partition"] / "overlay" / (entry["name"] + ".apk")
        targets.setdefault(target, set()).update(verify(apk, entry))
    for package, keys in targets.items():
        check_target(fs / TARGETS[package], package, keys)
