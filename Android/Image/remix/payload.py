"""Resolve payload sources in the checkout and install them into unpacked EROFS trees."""

import json
import re
import shutil
from pathlib import Path
from xml.etree import ElementTree as ET

import composer
import policy
import product
from packages import GUEST, guest_libraries

ROOT = Path(__file__).resolve().parents[3]
PARTITIONS = {"system_ext", "product", "vendor"}


def source(path):
    result = (ROOT / path).resolve()
    if Path(path).is_absolute() or not result.is_relative_to(ROOT) or not result.exists():
        raise ValueError(f"expected a checkout path: {path}")
    return result


def destination(path):
    parts = path.split("/")
    if (len(parts) < 2 or parts[0] not in PARTITIONS or
            any(p in ("", ".", "..") or not re.fullmatch(r"[a-zA-Z0-9_.+@-]+", p) for p in parts)):
        raise ValueError(f"invalid partition path: {path}")
    return Path(path)


def load(path, guest_only=False, *, vdm=False):
    data = json.loads(path.read_text())
    if set(data) != {"apps", "composer", "overlays", "files", "policy", "vendor_policy",
                     "properties", "product_makefiles", "remove_files"}:
        raise ValueError(f"unexpected or missing payload section in {path}")
    if guest_only:
        apps = [a for a in data["apps"] if a["name"] == GUEST]
        for app in apps:
            app.pop("allowlist", None)
        data = dict(apps=apps, composer=None, overlays=[], files=[], policy=[], vendor_policy=[],
                    properties={}, remove_files=[])
    else:
        option = data["composer"]
        if option is not None:
            # null keeps the stock composer. Otherwise name the goldfish patches to build with.
            patches = option.get("patches") if isinstance(option, dict) else None
            if (not isinstance(patches, list) or not patches or set(option) != {"patches"}
                    or not all(isinstance(p, str) for p in patches)):
                raise ValueError(f"invalid composer option: {option}")
            option["patches"] = [source(p) for p in patches]
            if not all(p.is_file() for p in option["patches"]):
                raise ValueError(f"expected patch files in the composer option: {patches}")
        for makefile in data.pop("product_makefiles"):
            product.add_settings(data, source(makefile))
        for name in data["remove_files"]:
            destination(name)
    if vdm and not guest_only:
        fragment = json.loads(source("Android/GuestService/vdm/payload.json").read_text())
        if set(fragment) != {"overlays", "files", "policy"}:
            raise ValueError("invalid virtual window payload")
        for key, entries in fragment.items():
            data[key].extend(entries)
    names = set()
    for kind, required, optional in (
        ("apps", {"name", "partition", "source"}, {"allowlist"}),
        ("overlays", {"name", "partition", "package", "resources"}, {"priority", "target"}),
        ("files", {"source", "destination"}, set()),
    ):
        for entry in data[kind]:
            if not required <= entry.keys() <= required | optional:
                raise ValueError(f"invalid {kind} entry: {entry}")
            for field in ("source", "resources", "allowlist"):
                if field in entry:
                    entry[field] = source(entry[field])
            if kind == "files":
                destination(entry["destination"])
                continue
            name = entry["name"]
            if (entry["partition"] not in PARTITIONS or name in names or
                    not re.fullmatch("[A-Za-z][A-Za-z0-9_]+", name)):
                raise ValueError(f"invalid partition or duplicate/invalid APK name: {entry}")
            names.add(name)
            if kind == "overlays":
                for field in ("package", "target"):
                    if not re.fullmatch("[A-Za-z][A-Za-z0-9_.]*", entry.get(field, "android")):
                        raise ValueError(f"invalid overlay {field}")
                priority = entry.get("priority", 999)
                if (not entry["resources"].is_dir() or type(priority) is not int
                        or not 0 <= priority <= 999):
                    raise ValueError(f"invalid overlay resources or priority for {name}")
            else:
                if vdm and name == GUEST:
                    entry["vdm"] = True
                manifest = ET.parse(entry["source"] / "AndroidManifest.xml")
                entry["package"] = manifest.getroot().attrib["package"]
    if not any(a["name"] == GUEST for a in data["apps"]):
        raise ValueError(f"missing {GUEST}")
    for part, props in data["properties"].items():
        if part not in PARTITIONS or not isinstance(props, dict):
            raise ValueError(f"invalid property partition: {part}")
        for key, value in props.items():
            if (not re.fullmatch("[A-Za-z0-9_.-]+", key) or
                    value is not None and (not isinstance(value, str) or re.search(r"[\0\r\n]", value))):
                raise ValueError(f"invalid property: {key}")
    data["policy"] = [source(p) for p in data["policy"]]
    data["vendor_policy"] = [source(p) for p in data["vendor_policy"]]
    return data


def merge_allowlist(existing, addition, package):
    """Combine grants by package, preserving unrelated stock entries."""
    root = ET.fromstring(existing or "<permissions/>")
    new = ET.fromstring(addition)
    if root.tag != "permissions" or new.tag != "permissions" or not len(new):
        raise ValueError("expected privapp permissions XML")
    blocks = [b for b in root.findall("privapp-permissions") if b.get("package") == package]
    if len(blocks) > 1:
        raise ValueError(f"duplicate allowlist for {package}")
    block = blocks[0] if blocks else ET.SubElement(root, "privapp-permissions", package=package)
    seen = {child.get("name"): child.tag for child in block}
    for group in new:
        if group.tag != "privapp-permissions" or group.get("package") != package:
            raise ValueError(f"expected allowlist for {package}")
        for item in group:
            name = item.get("name")
            if not name or item.tag not in ("permission", "deny-permission"):
                raise ValueError(f"invalid permission for {package}")
            if name in seen:
                if seen[name] != item.tag:
                    raise ValueError(f"conflicting grant for {name}")
            else:
                seen[name] = item.tag
                block.append(item)
    if not existing and len(new) == 1 and len(new[0]) == len(block):
        return addition
    ET.indent(root)
    return ET.tostring(root, encoding="utf-8", xml_declaration=True) + b"\n"


def properties(text, updates):
    lines = []
    for line in text.splitlines():
        key = line.partition("=")[0].strip().rstrip("? ")
        if key not in updates:
            lines.append(line)
    lines.extend(f"{key}={value}" for key, value in updates.items() if value is not None)
    return "\n".join(lines) + "\n"


def install(data):
    changed = {"system_ext"}
    written = set()

    def claim(name):
        rel = destination(name)
        path = Path("fs") / rel
        if rel in written or any(p.is_symlink() for p in [path, *path.parents]):
            raise ValueError(f"duplicate or symlink destination: {name}")
        written.add(rel)
        partition = rel.parts[0]
        changed.add(partition)
        return path

    def write(name, source=None):
        path = claim(name)
        rel = path.relative_to("fs")
        partition = rel.parts[0]
        # Record only new paths. Stock entries carry their own IDs and capabilities.
        config = Path(f"META/{partition}_filesystem_config.txt")
        with config.open("a") as out:
            for parent in reversed(path.parents):
                if not parent.exists():
                    parent.mkdir()
                    print(parent.relative_to("fs"), "0 0 755 capabilities=0x0", file=out)
            if not path.exists():
                print(rel, "0 0 644 capabilities=0x0", file=out)
        if source:
            shutil.copyfile(source, path)
        return path

    for name in data.get("remove_files", []):
        claim(name).unlink()
    for entry in data["files"]:
        write(entry["destination"], entry["source"])
    if data.get("composer"):
        write(composer.APEX, data["composer"]["apex"])
    for part, updates in data["properties"].items():
        path = write(f"{part}/build.prop" if part == "vendor" else f"{part}/etc/build.prop")
        path.write_text(properties(path.read_text(), updates))
    for entry in data["overlays"]:
        apk = entry["name"] + ".apk"
        write(f"{entry['partition']}/overlay/{apk}", Path("packages") / apk)
    for app in data["apps"]:
        part, name = app["partition"], app["name"]
        folder = f"{part}/priv-app/{name}"
        write(f"{folder}/{name}.apk", Path("packages") / f"{name}.apk")
        if name == GUEST:
            for library in guest_libraries(app):
                write(f"{folder}/lib/arm64/{library}", Path(name) / "lib/arm64-v8a" / library)
        if "allowlist" in app:
            package = app["package"]
            path = write(f"{part}/etc/permissions/privapp-permissions-{package}.xml")
            current = path.read_bytes() if path.exists() else b""
            path.write_bytes(merge_allowlist(current, app["allowlist"].read_bytes(), package))
    rules = []
    for source in data["policy"]:
        if source.name == "property_contexts":
            path = write("system_ext/etc/selinux/system_ext_property_contexts")
            with path.open("a") as out:
                out.write("\n" + source.read_text())
        else:
            rules.append(source)
    if data.get("vendor_policy"):
        path = claim("vendor/etc/selinux/vendor_sepolicy.cil")
        with path.open("a") as out:
            for source in data["vendor_policy"]:
                out.write("\n" + policy.translate(source.read_text()))
    policy.compile_policy(Path("fs"), rules)
    return changed
