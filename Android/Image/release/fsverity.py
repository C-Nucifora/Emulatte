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
        if dest is not None:
            target = Path(os.path.normpath(path.parent / dest))
            if target.parts[:1] != path.parts[:1] or target not in result or result[target] is not None:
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
