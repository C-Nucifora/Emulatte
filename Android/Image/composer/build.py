#!/usr/bin/env -S python3 -B
"""Build the patched hardware composer and repack its APEX, without an AOSP checkout."""

import argparse
import fcntl
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path

if __name__ == "__main__":
    sys.dont_write_bytecode = True

import apex
import elf
import inputs
import soong

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
MODULE = "android.hardware.graphics.composer3-service.ranchu"
GOLDFISH = "device/generic/goldfish"
KEYS = "hardware/interfaces/apexkey/com.android.hardware"
READELF = f"{soong.CLANG}/bin/llvm-readelf"
# Build products both variants share. Their paths inside a tree are the same.
SHARED = ("gen", "lib", "rust", "llndk", "stock")
# Programs taken from PATH, with the arguments that print a version.
HOST_TOOLS = {"sh": ["--version"], "cp": ["--version"], "git": ["--version"], "curl": ["--version"],
              "tar": ["--version"], "openssl": ["version"], "java": ["--version"]}
RECORD = "tools.txt"


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cache", type=Path, help="folder for the pinned inputs and build results")
    parser.add_argument("--stock-apex", type=Path, required=True,
                        help=f"vendor/apex/{apex.NAME} from the stock image")
    parser.add_argument("--otatools", type=Path, required=True, help="unpacked otatools.zip of the CI build")
    parser.add_argument("--patch", type=Path, action="append", dest="patches",
                        help="patch for device/generic/goldfish, in order. Default: goldfish-hwc3.patch")
    parser.add_argument("--system-lib64", type=Path,
                        help="system/lib64 of the stock image, to check imports against the real libraries")
    parser.add_argument("--unpinned", action="store_true",
                        help="accept patches that inputs.ini has no expected result for, to try them out")
    parser.add_argument("--apex", type=Path, help="copy the signed APEX here")
    parser.add_argument("--service", type=Path, help="copy the service binary here")
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 1,
                        help="parallel compile and hash jobs. Default: one per core")
    args = parser.parse_args(argv)
    args.cache = args.cache.resolve()
    if args.cache.is_relative_to(ROOT):
        parser.error("choose a cache folder outside the repository")
    args.patches = [p.resolve() for p in args.patches or [ROOT / "Android/Image/goldfish-hwc3.patch"]]
    args.otatools = args.otatools.resolve()
    return args


@contextmanager
def step(label):
    start = time.monotonic()
    print(f"\n{label}", flush=True)
    yield
    print(f"{label} took {time.monotonic() - start:.1f}s", flush=True)


def digest(*parts):
    h = hashlib.sha256()
    for part in parts:
        data = part.read_bytes() if isinstance(part, Path) else part.encode()
        h.update(b"%d\0" % len(data) + data)
    return h.hexdigest()


def host_tools():
    """The unpinned programs of this run: name, path, SHA-256 and version, one per line."""
    lines = [("python3", sys.executable, platform.python_version())]
    for name, arguments in HOST_TOOLS.items():
        path = shutil.which(name)
        version = "not found"
        if path:
            result = subprocess.run([path, *arguments], stdin=subprocess.DEVNULL, capture_output=True, text=True)
            # dash is a common sh and has no version option. Its hash still tells two apart.
            printed = result.stdout.splitlines() if result.returncode == 0 else []
            version = printed[0] if printed else "reports no version"
        lines.append((name, path, version))
    return "".join(f"{name}\t{os.path.realpath(path) if path else '-'}\t{inputs.sha256(path) if path else '-'}"
                   f"\t{version}\n" for name, path, version in lines)


def tree(root, aosp, pins, patches=(), shared=None):
    """A build tree: the pinned inputs as links, goldfish as a patched copy, and out/."""
    tops = {name.split("/")[0] for kind in ("trees", "files") for name in pins[kind]}
    if [name for name in pins["trees"] if name.startswith("device/")] != [GOLDFISH]:
        raise ValueError(f"expected {GOLDFISH} as the only pinned device project")
    goldfish = root / GOLDFISH
    goldfish.parent.mkdir(parents=True)
    for top in tops - {"device"}:
        (root / top).symlink_to(os.path.relpath(aosp / top, root))
    if patches:
        shutil.copytree(aosp / GOLDFISH, goldfish, symlinks=True)
        for patch in patches:
            # A ceiling keeps git from treating an enclosing repository as the target.
            result = subprocess.run(["git", "apply", str(patch)], cwd=goldfish, capture_output=True, text=True,
                                    env={**os.environ, "GIT_CEILING_DIRECTORIES": str(goldfish.parent)})
            if result.returncode:
                raise ValueError(f"{patch} does not apply to {GOLDFISH}\n{result.stderr.strip()}")
    else:
        goldfish.symlink_to(os.path.relpath(aosp / GOLDFISH, goldfish.parent))
    out = root / soong.OUT
    out.mkdir()
    for name in SHARED if shared else ():
        if name == "lib":
            # A patch can name one more static library. Its archive must stay out of the shared base.
            (out / name).mkdir()
            for library in (shared / soong.OUT / name).iterdir():
                (out / name / library.name).symlink_to(os.path.relpath(library, out / name))
        else:
            (out / name).symlink_to(os.path.relpath(shared / soong.OUT / name, out))
    return root


def link(build):
    """Compile and link the service against the stock APEX's libraries and the LLNDK stubs."""
    def library(name):
        for folder in ("stock/lib64", "llndk"):
            if build.exists(f"{soong.OUT}/{folder}/{name}.so"):
                return f"{soong.OUT}/{folder}/{name}.so"
        raise ValueError(f"no link input for {name}.so")

    build.generate()
    build.llndk_stubs()
    names = soong.last_unique(build.bp.module(MODULE).get("shared_libs", [])) + soong.SYSTEM_SHARED
    binary, _ = build.link(MODULE, {name: library(name) for name in names})
    return build.root / binary


def build_base(args, pins, aosp, base):
    """Everything that does not depend on the patch, proven against the stock binary and APEX."""
    partial = base.with_name(base.name + ".partial")
    for stale in base.parent.glob("*.partial"):
        shutil.rmtree(stale)
    root = tree(partial, aosp, pins)
    stock = root / soong.OUT / "stock"
    apex.extract(args.otatools, args.stock_apex, stock)
    if inputs.sha256(stock / apex.SERVICE) != pins["stock"]["service"]:
        raise ValueError(f"the service in {args.stock_apex} differs from the pinned stock binary")
    with step("Build the unpatched composer"):
        control = link(soong.Build(root, args.jobs))
    different = elf.differences(stock / apex.SERVICE, control)
    if different:
        raise ValueError("the unpatched build differs from the stock service in " + ", ".join(different))
    tolerated = elf.tolerated_differences(stock / apex.SERVICE, control)
    print("The unpatched build equals the stock service" + (" outside " + ", ".join(tolerated) if tolerated else "")
          + ".")
    with step("Repack the stock service"):
        apex.repack(args.otatools, aosp / KEYS, args.stock_apex, stock / apex.SERVICE, partial / apex.NAME)
    if (partial / apex.NAME).read_bytes() != args.stock_apex.read_bytes():
        raise ValueError("repacking the stock service does not reproduce the stock APEX")
    print("Repacking the stock service reproduces the stock APEX byte for byte.")
    (partial / apex.NAME).unlink()
    (root / soong.OUT / RECORD).write_text(host_tools())
    (partial / "tree-id").write_text(base_id(partial) + "\n")
    partial.rename(base)


def base_id(base):
    return "".join(digest.hex() for digest in (inputs.tree_ids(base / soong.OUT) or ())[1:])


def check_base(base):
    """Refuse a base that changed after its control builds passed."""
    recorded = base / "tree-id"
    if not recorded.is_file() or base_id(base) != recorded.read_text().strip():
        raise ValueError(f"cached base differs from the one the control builds proved: {base}\n"
                         "Look at it, then remove it to build it again.")


def build_patched(args, pins, aosp, base, result):
    partial = result.with_name(result.name + ".partial")
    for stale in result.parent.glob("*.partial"):
        shutil.rmtree(stale)
    partial.mkdir(parents=True)
    root = tree(partial / "tree", aosp, pins, args.patches, base)
    stock = base / soong.OUT / "stock"
    with step("Build the patched composer"):
        build = soong.Build(root, args.jobs)
        service = link(build)
    readelf = root / READELF
    if elf.needed(readelf, service) != elf.needed(readelf, stock / apex.SERVICE):
        # apex_manifest.pb lists the libraries the APEX requires. The repack keeps it as is.
        raise ValueError("the patched service needs other shared libraries than the stock one")
    libraries = [stock / "lib64", args.system_lib64 or base / soong.OUT / "llndk"]
    if args.system_lib64:
        # libc, libm and libdl are links into the runtime APEX. The bootstrap copies are the same build.
        libraries.append(args.system_lib64 / "bootstrap")
    count, _ = elf.check_imports(readelf, service, libraries)
    against = "the image's libraries" if args.system_lib64 else "the APEX libraries and LLNDK stubs"
    print(f"All {count} imports of the patched service resolve in {against}.")
    with step("Repack the patched service"):
        apex.repack(args.otatools, aosp / KEYS, args.stock_apex, service, partial / apex.NAME)
    shutil.copyfile(service, partial / MODULE)
    shutil.copyfile(f"{service}.unstripped", partial / f"{MODULE}.unstripped")
    # Soong's flags colour the diagnostics.
    (partial / "warnings.txt").write_text(re.sub(r"\x1b\[[0-9;]*m", "", "".join(build.warnings)))
    if build.warnings:
        print(f"The compiler warned about {len(build.warnings)} of the service's sources. "
              f"See {result / 'warnings.txt'}")
    shutil.rmtree(partial / "tree")
    (partial / RECORD).write_text(f"# Host tools that built base/{base.name}\n{(base / soong.OUT / RECORD).read_text()}"
                                  f"# Host tools that built this result on it\n{host_tools()}")
    (partial / "sha256").write_text("".join(
        f"{inputs.sha256(partial / name)}  {name}\n" for name in (apex.NAME, MODULE)))
    partial.rename(result)


def patch_set(patches):
    """The name of a list of patches in the [patched] pins."""
    return "+".join(inputs.sha256(path) for path in patches)


def check_pin(args, pins, built, result):
    """Compare a result with the one the checkout expects. The cache cannot vouch for itself."""
    patches = patch_set(args.patches)
    expected = pins["patched"].get(patches)
    if expected == built:
        return
    names = ", ".join(path.name for path in args.patches)
    if not expected and args.unpinned:
        print(f"No pin covers {names}. Only the cache vouches for this result.")
        return
    if expected:
        problem = (f"the result for {names} is not the one inputs.ini expects\n"
                   f"expected {' '.join(expected)}\nreceived {' '.join(built)}\n"
                   f"If no script, pin or tool changed, do not trust {args.cache}. "
                   f"{result / RECORD} lists the host tools that built it.")
    else:
        problem = f"inputs.ini has no expected result for {names}. Pass --unpinned to try patches out."
    raise ValueError(f"{problem}\nTo accept a change you made on purpose, delete base and patched in {args.cache}, "
                     f"build again, and put the line it prints then under [patched] in inputs.ini:\n"
                     f"{patches} = {' '.join(built)}")


def main(argv):
    args = arguments(argv)
    pins = inputs.load()
    if inputs.sha256(args.stock_apex) != pins["stock"]["apex"]:
        raise ValueError(f"{args.stock_apex} is not the composer APEX of the pinned CI build")
    scripts = sorted(HERE.glob("*.py"))
    # The expected results judge a build. They do not change one.
    base_key = digest(json.dumps({**pins, "patched": None}, sort_keys=True), *scripts)
    # A result checked against the stubs only must not stand in for one checked against the image.
    patch_key = digest(base_key, "image" if args.system_lib64 else "stubs", *args.patches)
    aosp = args.cache / "aosp"
    base = args.cache / "base" / base_key[:16]
    result = args.cache / "patched" / patch_key[:16]
    args.cache.mkdir(parents=True, exist_ok=True)
    # Appending keeps the content of a file that a planted link points to.
    with open(args.cache / "lock", "a") as lock:
        # One build per cache at a time. A second run waits, then finds the result.
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not result.exists():
            # Every run that compiles checks the inputs again. A finished result carries its own hashes.
            with step("Check the pinned inputs"):
                inputs.fetch(aosp, pins, args.jobs)
            if base.exists():
                check_base(base)
            else:
                build_base(args, pins, aosp, base)
            build_patched(args, pins, aosp, base, result)
        listed = dict(reversed(line.split()) for line in (result / "sha256").read_text().splitlines())
        built = {name: (result / name).read_bytes() for name in (apex.NAME, MODULE)}
        for name, data in built.items():
            if hashlib.sha256(data).hexdigest() != listed.get(name):
                raise ValueError(f"cached build result is damaged: {result / name}")
        check_pin(args, pins, tuple(listed[name] for name in built), result)
        for name, destination in ((apex.NAME, args.apex), (MODULE, args.service)):
            print(f"{listed[name]}  {result / name}")
            if destination:
                destination.write_bytes(built[name])


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"composer: {error}")
