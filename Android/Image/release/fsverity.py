"""Keep the pinned Cuttlefish fs-verity metadata in step with release signing."""

import hashlib
import os
from dataclasses import dataclass
from pathlib import Path
import runpy
import shutil
import stat
import subprocess
import tempfile

FRAMEWORK = "SYSTEM/framework/framework-res.apk"
SUFFIX = ".fsv_meta"
PARTITIONS = {"SYSTEM": "system/system", "SYSTEM_EXT": "system_ext"}
TOOLS = Path("ota")
INSTALLED = Path("system/system/framework/framework-res.apk")


@dataclass(frozen=True)
class Expected:
    paths: dict[Path, str | None]
    framework_sha256: bytes
    metadata: bytes


def generator():
    binary = shutil.which("fsverity")
    if not binary:
        raise ValueError("install fsverity-utils with fsverity digest support before signing")
    # Run the generator from the same pinned otatools.zip as the release signer.
    tools = runpy.run_path(str(TOOLS / "releasetools/fsverity_metadata_generator.py"))
    generate = tools["FSVerityMetadataGenerator"](binary)
    generate.set_hash_alg("sha256")
    generate.set_signature("none")  # The stock descriptor and Merkle tree have no PKCS#7 signature.
    return generate


def sign_copy(apk, output, platform):
    # Match common.SignFile for Android 17's framework-res.apk. The actual
    # package stays in the normal signing plan. Check its final bytes below.
    subprocess.run(["java", "--enable-native-access=ALL-UNNAMED",
                    f"-Djava.library.path={TOOLS / 'lib64'}",
                    "-jar", TOOLS / "framework/signapk.jar", "--min-sdk-version", "37",
                    f"{platform}.x509.pem", f"{platform}.pk8", apk, output],
                   check=True, stdin=subprocess.DEVNULL)


def covered(name):
    """Inputs selected by the pinned Soong fsgen/filesystem_creator.go."""
    part, _, path = name.partition("/")
    if part not in PARTITIONS:
        return False
    match path.split("/"):
        case ["framework", _] | ["framework", _, _] | ["framework", "oat", _, _]:
            return True
        case ["etc", "boot-image.prof" | "dirty-image-objects" | "preloaded-classes"]:
            return part == "SYSTEM"
        case ["etc", "classpaths", file]:
            return part == "SYSTEM" and file.endswith(".pb")
    return False


def regular_target(path, dest, pairs):
    """Resolve a relative link within one partition without reading through it."""
    target = Path(os.path.normpath(path.parent / dest))
    return (target.parts[:1] == path.parts[:1] and target in pairs and pairs[target] is None
            and os.path.relpath(target, path.parent) == dest)


def inspect_source(archive, files, blockers):
    """Compare both halves of every pair in the original m dist ZIP."""
    entries = {e.filename: e for e in archive.infolist() if not e.is_dir()}
    expected = {name + SUFFIX for name in entries if not name.endswith(SUFFIX) and covered(name)}
    actual = {name for name in entries if name.endswith(SUFFIX)}
    for name in sorted(expected - actual):
        blockers.append(f"missing fs-verity metadata: {name}")
    for name in sorted(actual - expected):
        blockers.append(f"unexpected fs-verity metadata: {name}")

    pairs = {}
    for name in sorted(expected & actual):
        source = name.removesuffix(SUFFIX)
        if name in files and source in files:
            pairs[Path(name)] = None
        elif all(stat.S_ISLNK(entries[p].external_attr >> 16) for p in (source, name)):
            dest = archive.read(source).decode()
            if dest and archive.read(name).decode() == dest + SUFFIX:
                pairs[Path(name)] = dest + SUFFIX
            else:
                blockers.append(f"unexpected fs-verity link target: {name}")
        else:
            blockers.append(f"expected nonempty regular files or matching fs-verity links: {name}")

    counts = {part.lower(): dict(regularPairs=0, linkPairs=0) for part in PARTITIONS}
    for path, dest in pairs.items():
        part = counts[path.parts[0].lower()]
        if dest is None:
            part["regularPairs"] += 1
        elif regular_target(path, dest, pairs):
            part["linkPairs"] += 1
        else:
            blockers.append(f"fs-verity link lacks a regular pair: {path}")
    for part, count in counts.items():
        if not count["regularPairs"]:
            blockers.append(f"no regular fs-verity pairs in {part.upper()}")
    return counts


def inventory(root, *, installed=False):
    """Record regular pairs and the exact relative links to them, without following links."""
    result = {}
    for meta in sorted(root.rglob("*" + SUFFIX)):
        path = meta.relative_to(root)
        if not installed:
            part, *rest = path.parts
            if part not in PARTITIONS:
                raise ValueError(f"unexpected fs-verity partition: {path}")
            path = Path(PARTITIONS[part], *rest)
        source = meta.with_suffix("")
        if meta.is_symlink() or source.is_symlink():
            if not (meta.is_symlink() and source.is_symlink()):
                raise ValueError(f"expected matching fs-verity links: {path}")
            dest = os.readlink(meta)
            if os.path.isabs(dest) or dest != os.readlink(source) + SUFFIX:
                raise ValueError(f"unexpected fs-verity link target: {path}")
            result[path] = dest
        elif not meta.is_file() or not source.is_file() or not meta.stat().st_size:
            raise ValueError(f"missing fs-verity file or metadata: {path}")
        else:
            result[path] = None
    for path, dest in result.items():
        if dest is not None and not regular_target(path, dest, result):
            raise ValueError(f"fs-verity link lacks a regular pair: {path}")
    return result


def prepare(tree, platform):
    """Generate metadata from a signed copy before AOSP builds the system image."""
    apk = tree / FRAMEWORK
    meta = tree / (FRAMEWORK + SUFFIX)
    paths = inventory(tree)
    if INSTALLED.with_suffix(".apk" + SUFFIX) not in paths or meta.is_symlink():
        raise ValueError(f"missing regular {FRAMEWORK}{SUFFIX}")
    tool = generator()
    with tempfile.TemporaryDirectory() as tmp:
        signed = Path(tmp) / apk.name
        generated = Path(tmp) / "metadata"
        tool.generate(str(apk), str(generated))
        if generated.read_bytes() != meta.read_bytes():
            raise ValueError(f"cannot reproduce the original fs-verity metadata for {FRAMEWORK}")
        sign_copy(apk, signed, platform)
        tool.generate(str(signed), str(generated))
        result = Expected(paths, hashlib.sha256(signed.read_bytes()).digest(), generated.read_bytes())
        meta.write_bytes(result.metadata)
        return result


def verify_signed(archive, expected):
    """The signer must produce the exact APK and metadata used to plan the image."""
    for name in (FRAMEWORK, FRAMEWORK + SUFFIX):
        members = [e for e in archive.infolist() if e.filename == name]
        if len(members) != 1 or stat.S_IFMT(members[0].external_attr >> 16) not in (0, stat.S_IFREG):
            raise ValueError(f"expected one regular {name}")
    if (hashlib.sha256(archive.read(FRAMEWORK)).digest() != expected.framework_sha256
            or archive.read(FRAMEWORK + SUFFIX) != expected.metadata):
        raise ValueError(f"signed {FRAMEWORK} or its fs-verity metadata changed")


def verify_images(fs, expected):
    """Regenerate each regular file's companion from the bytes Android will use."""
    paths = expected.paths
    actual = inventory(fs, installed=True)
    if actual != paths:
        changed = sorted(p for p in paths.keys() | actual.keys()
                         if p not in paths or p not in actual or paths[p] != actual[p])
        raise ValueError(f"fs-verity inventory changed at {changed[0]}")
    if hashlib.sha256((fs / INSTALLED).read_bytes()).digest() != expected.framework_sha256:
        raise ValueError(f"installed {FRAMEWORK} differs from the signed copy")
    tool = generator()
    with tempfile.TemporaryDirectory() as tmp:
        generated = Path(tmp) / "metadata"
        for name, link in actual.items():
            if link is None:
                meta = fs / name
                tool.generate(str(meta.with_suffix("")), str(generated))
                if meta.read_bytes() != generated.read_bytes():
                    raise ValueError(f"stale fs-verity metadata: {name}")
    print(f"Checked {len(actual)} fs-verity entries.")
