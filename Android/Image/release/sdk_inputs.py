#!/usr/bin/env -S python3 -B
"""Trace the Android 17 CI product's static links to SDK library declarations offline."""

import argparse
from collections import defaultdict
import hashlib
from io import BytesIO
import json
from pathlib import Path
import re
import sys
from xml.etree import ElementTree as ET
from zipfile import BadZipFile, ZipFile

# Build 17174557. The metadata digest covers the Android.bp and POM files read below.
SBOM = "27b60f53878a60d67e2f75471f859c01f6ff4323681e9e15b71b0701ae61d53b"
SDK = "a4fe57362cba2d33571a7ade0d96d84ba6d5f6b7"
METADATA = "b4437b510282a70c30d1f0f710cd137d913a564d78484b6c063188bf7f122dc2"
ARCHIVES = "3252989665512bbfafe952f10b9be12afc46e899cd2ab964c4dc5b328ebcc01e"
EMPTY_SHA1 = "da39a3ee5e6b4b0d3255bfef95601890afd80709"
PREFIX = "prebuilts/sdk/"
LEGACY = {"androidx.legacy_legacy-support-v4", "androidx.legacy_legacy-preference-v14"}


def reachable(start, graph):
    seen = set(start)
    pending = list(seen)
    while pending:
        for item in graph.get(pending.pop(), ()):
            if item not in seen:
                seen.add(item)
                pending.append(item)
    return seen


def sdk_files(doc):
    """Follow only STATIC_LINK edges on paths from product files to SDK inputs."""
    product, = [p for p in doc["packages"] if p["SPDXID"] == "SPDXRef-PRODUCT"]
    roots = set(product["hasFiles"])
    files = defaultdict(list)
    for entry in doc["files"]:
        files[entry["SPDXID"]].append(entry)
    links, parents = defaultdict(set), defaultdict(set)
    for edge in doc["relationships"]:
        if edge["relationshipType"] == "STATIC_LINK":
            start, end = edge["spdxElementId"], edge["relatedSpdxElement"]
            links[start].add(end)
            parents[end].add(start)
    used = reachable(roots, links)
    if used - files.keys():
        raise ValueError("missing file in the product dependency graph")
    sdk = {key for key in used if any(f["fileName"].startswith(PREFIX) for f in files[key])}
    # This SBOM has duplicate Kotlin IDs outside the relevant paths.
    for key in used & reachable(sdk, parents):
        if len(files[key]) != 1:
            raise ValueError(f"ambiguous SDK dependency: {key}")
    for key in sorted(sdk):
        paths = sorted(files[item][0]["fileName"] for item in roots & reachable([key], parents))
        yield files[key][0], paths


def module(path):
    folder, name, platform, stage, jar = path.removeprefix(PREFIX).rsplit("/", 4)
    if (not folder.startswith("current/") or platform != "android_common" or jar != name + ".jar"
            or stage not in ("combined", "res-combined", "local-combined", "aar")):
        raise ValueError(f"unrecognised SDK input: {path}")
    return folder, name.removesuffix("-nodeps")


def rules(text):
    """Read the flat library rules used by the pinned SDK, not arbitrary Soong syntax."""
    result = {}
    for kind, body in re.findall(r"^(\w+) \{\n((?:    .*\n|\n)*)\}", text, re.MULTILINE):
        name = re.search(r'^    name: "([^"]+)",$', body, re.MULTILINE)
        if name:
            if name[1] in result:
                raise ValueError(f"duplicate SDK module: {name[1]}")
            result[name[1]] = kind, body
    return result


def archive(modules, name):
    kind, body = modules[name]
    if kind in ("android_library", "java_library_static"):
        libs = re.search(r"^    static_libs: \[(.*?)\],", body, re.MULTILINE | re.DOTALL)
        if not libs or not libs[1].strip() or re.search(r"^    (srcs|jars|aars):", body, re.MULTILINE):
            raise ValueError(f"unexpected SDK wrapper: {name}")
        if name in LEGACY:
            return None
        if f'"{name}-nodeps"' not in libs[1]:
            raise ValueError(f"missing import for {name}")
        kind, body = modules[name + "-nodeps"]
    field = {"android_library_import": "aars", "java_import": "jars"}[kind]
    path, = re.findall(rf'^    {field}: \["([^"]+\.(?:aar|jar))"\],$', body, re.MULTILINE)
    return path


def declaration(path, data):
    pom = ET.fromstring(data)
    group, artifact, version = (pom.findtext("{*}" + k) for k in ("groupId", "artifactId", "version"))
    if not group or not artifact or not version:
        raise ValueError(f"incomplete Maven coordinates for {path}")
    expected = f"/{group.replace('.', '/')}/{artifact}/{version}/{artifact}-{version}{path.suffix}"
    if not path.as_posix().endswith(expected):
        raise ValueError(f"Maven coordinates disagree with {path}")
    licenses = [{"name": item.findtext("{*}name"), "url": item.findtext("{*}url")}
                for item in pom.findall("./{*}licenses/{*}license")]
    if not licenses or not all(item["name"] and item["url"] for item in licenses):
        raise ValueError(f"missing licence declaration for {path}")
    return {"artifact": path.as_posix(), "coordinate": f"{group}:{artifact}:{version}", "licenses": licenses}


def inventory_hash(hashes):
    inventory = "".join(f"{value}  {path}\n" for path, value in sorted(hashes.items()))
    return hashlib.sha256(inventory.encode()).hexdigest()


def credits(data, prefix=""):
    """Inspect each archive and its immediate JARs, keeping build tools distinguishable."""
    with ZipFile(BytesIO(data)) as source:
        for entry in source.infolist():
            if entry.is_dir():
                continue
            name = entry.filename
            if not prefix and name.endswith(".jar"):
                yield from credits(source.read(entry), name + "!")
            elif re.fullmatch(r"(?:copyright|notice|licen[cs]es?|copying|about)(?:[._-].*)?",
                              Path(name).name, re.IGNORECASE) and not name.endswith(".class"):
                yield {"entry": prefix + name, "sha256": hashlib.sha256(source.read(entry)).hexdigest()}


def contents(sdk, path):
    source = sdk / path
    if not path.is_relative_to("current") or source.resolve(strict=True) != source or not source.is_file():
        raise ValueError(f"expected a regular SDK file: {path}")
    return source.read_bytes()


def check_archives(sdk, modules):
    imports = [item for item in modules if "artifact" in item]
    hashes = {name: hashlib.sha256(contents(sdk, Path(name))).hexdigest()
              for name in (item["artifact"] for item in imports)}
    if inventory_hash(hashes) != ARCHIVES:
        raise ValueError(f"SDK archives differ from {SDK}")
    for item in imports:
        name = item["artifact"]
        data = contents(sdk, Path(name))
        if hashlib.sha256(data).hexdigest() != hashes[name]:
            raise ValueError(f"archive changed during inspection: {name}")
        item["sha256"] = hashes[name]
        item["credits"] = list(credits(data))


def trace(sbom, sdk, archives=False):
    if hashlib.sha256(sbom).hexdigest() != SBOM:
        raise ValueError("expected the SPDX inventory of Android CI build 17174557")
    hashes = {}

    def read(path):
        data = contents(sdk, path)
        hashes[path.as_posix()] = hashlib.sha256(data).hexdigest()
        return data

    grouped = defaultdict(list)
    for entry, paths in sdk_files(json.loads(sbom)):
        grouped[module(entry["fileName"])].append((entry, paths))
    imports = {}
    result = []
    for (folder, name), rows in sorted(grouped.items()):
        bp = Path(folder) / "Android.bp"
        if bp not in imports:
            imports[bp] = rules(read(bp).decode())
        source = archive(imports[bp], name)
        inputs = []
        for entry, _ in rows:
            checksum, = entry["checksums"]
            if checksum["algorithm"] != "SHA1":
                raise ValueError("expected a SHA-1 checksum for each intermediate")
            digest = checksum["checksumValue"]
            inputs.append({"path": entry["fileName"], "spdxLicense": entry["licenseConcluded"],
                           "sha1": None if digest == EMPTY_SHA1 else digest})
        item = {"module": name, "blueprint": bp.as_posix(), "inputs": inputs,
                "paths": sorted({path for _, paths in rows for path in paths})}
        if source:
            path = bp.parent / source
            item.update(declaration(path, read(path.with_suffix(".pom"))))
        result.append(item)
    if inventory_hash(hashes) != METADATA:
        raise ValueError(f"SDK metadata differs from {SDK}")
    report = {"kind": "emulatte-sdk-inputs", "format": 1, "sbomSha256": SBOM, "sdkRevision": SDK,
              "metadataSha256": METADATA, "modules": result}
    if archives:
        check_archives(sdk, result)
        report["archivesSha256"] = ARCHIVES
    return report


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sbom", type=Path, help="sbom.spdx.json from Android CI build 17174557")
    parser.add_argument("sdk", type=Path, help="prebuilts/sdk from the corresponding AOSP checkout")
    parser.add_argument("--archives", action="store_true", help="also check the AARs and JARs for licence files")
    args = parser.parse_args(argv)
    print(json.dumps(trace(args.sbom.read_bytes(), args.sdk.resolve(strict=True), args.archives), indent=2))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (BadZipFile, OSError, KeyError, ValueError, ET.ParseError) as error:
        sys.exit(f"sdk_inputs: {error}")
