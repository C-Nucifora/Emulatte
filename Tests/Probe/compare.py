"""Compare schema 1 and 2 capability reports."""

import argparse
import copy
import json
from pathlib import Path


def read(path):
    report = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(report, dict) or report.get("schema") not in (1, 2):
        raise ValueError(f"{path}: expected probe schema 1 or 2")
    return report


def common_fields(report):
    """Project a schema 2 report onto the fields a schema 1 run could measure."""
    data = copy.deepcopy(report)
    for key in ("nativeLibraries", "sharedLibraries", "webView", "locationProviders", "usbManagerAvailable"):
        data.pop(key, None)
    for codec in data.get("codecs", []):
        for key in ("canonicalName", "isAlias", "isVendor"):
            codec.pop(key, None)
        for old, new in (("hardwareAccelerated", "isHardwareAccelerated"), ("softwareOnly", "isSoftwareOnly")):
            if new in codec:
                codec[old] = codec.pop(new)
    for camera in data.get("cameras", []):
        for key in ("flashAvailable", "afModes", "capabilities"):
            camera.pop(key, None)
    for device in data.get("graphics", {}).get("vulkan", {}).get("devices", []):
        device.pop("limits", None)
        device.pop("queueFamilies", None)
        for key in ("variablePointers", "variablePointersStorageBuffer", "samplerYcbcrConversion"):
            device.get("features", {}).pop(key, None)
    return data


def label(section, item):
    if section == "codecs":
        direction = "encoder" if item["encoder"] else "decoder"
        return f'{item["name"]} {item["type"]} {direction}'
    if section == "sensors":
        return f'{item["name"]} ({item["type"]}, {item["vendor"]})'
    if section == "graphics.vulkan.devices":
        return item["name"]
    if section == "errors":
        return item["path"]
    return str(item["id"])


def indexed(section, items):
    # Keep duplicate names, for example two identical Vulkan adapters.
    result = {}
    for item in items:
        name = label(section, item)
        key = name
        index = 1
        while key in result:
            index += 1
            key = f"{name} #{index}"
        result[key] = item
    return result


def display(value):
    if isinstance(value, str):
        return value
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def changes(old, new, path=""):
    if not path and old.get("schema") != new.get("schema"):
        if old.get("schema") == 2:
            old = common_fields(old)
        if new.get("schema") == 2:
            new = common_fields(new)
    if old == new:
        return
    if isinstance(old, dict) and isinstance(new, dict):
        for key in sorted(old.keys() | new.keys()):
            field = f"{path}.{key}" if path else key
            if key not in old or key not in new:
                present = new if key in new else old
                sign = "+" if key in new else "-"
                value = present[key]
                detail = "" if isinstance(value, (dict, list)) else " " + display(value)
                yield f"{sign} {field}{detail}"
            else:
                yield from changes(old[key], new[key], field)
    elif isinstance(old, list) and isinstance(new, list) and path in (
            "codecs", "graphics.vulkan.devices", "audio.devices", "sensors", "inputs",
            "cameras", "displays", "errors"):
        before, after = indexed(path, old), indexed(path, new)
        for sign, entries, other in (("-", before, after), ("+", after, before)):
            for name in sorted(entries.keys() - other.keys()):
                detail = ""
                if path == "errors":
                    error = entries[name]
                    detail = f' {error["class"]} {error["message"]}'
                yield f"{sign} {path} {name}{detail}"
        for name in sorted(before.keys() & after.keys()):
            yield from changes(before[name], after[name], f"{path} [{name}]")
    elif isinstance(old, list) and isinstance(new, list) and not path.endswith((".abis", ".safeInsets")):
        before, after = set(map(display, old)), set(map(display, new))
        for sign, items in (("-", before - after), ("+", after - before)):
            if items:
                yield f"{sign} {path} " + ", ".join(sorted(items))
    else:
        yield f"{path} {display(old)} -> {display(new)}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("old", type=Path)
    parser.add_argument("new", type=Path)
    args = parser.parse_args()
    try:
        lines = list(changes(read(args.old), read(args.new)))
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.error(str(error))
    print("\n".join(lines) or "No changes")


if __name__ == "__main__":
    main()
