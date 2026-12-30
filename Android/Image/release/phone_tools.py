"""Host tools for the ARM64 phone kernel in Android build 16041044."""

import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "composer"))
import inputs

MANIFEST = "0e91f61dac064656f940894b9b39c9f819ab3d35d12ad9612cceccc1de333661"
PINS = Path(__file__).with_name("phone-kernel.txt")
LIBRARIES = ("libc_musl", "libc++", "libdw", "libelf", "libfdt", "libz-host")
EXECUTABLES = ("tools/bindgen-191", "tools/phone-libc_musl.so", "tools/phone-pahole", "tools/phone-dtc")


def check(path, expected):
    if path.resolve() != path or not path.is_file() or inputs.sha256(path) != expected:
        raise ValueError(f"{path}: expected a regular file with SHA-256 {expected}")


def sources(root, *, pins=None):
    """Map the kernel manifest and its external drivers to Gitiles exports."""
    manifest = root / "manifest.xml"
    check(manifest, MANIFEST)
    revisions = {p.get("name"): p.get("revision") for p in ET.parse(manifest).iter("project")}
    pin_file = PINS if pins is None else pins
    for line in pin_file.read_text().splitlines():
        kind, name, digest, project, path = line.split()
        revision = revisions[project]
        suffix = "" if path == "-" else "/" + path
        if kind == "tree":
            url = f"{inputs.HOST}{project}/+archive/{revision}{suffix}.tar.gz"
        elif kind == "file":
            url = f"{inputs.HOST}{project}/+/{revision}{suffix}?format=TEXT"
        else:
            raise ValueError(f"unknown input kind {kind}")
        yield kind, name, digest, url


def verify(root):
    for kind, name, digest, _ in sources(root):
        path = root / name
        if kind == "file":
            check(path, digest)
            if name in EXECUTABLES and not os.access(path, os.X_OK):
                raise ValueError(f"missing execute permission for {path}")
        else:
            if path.resolve() != path or not path.is_dir():
                raise ValueError(f"expected a real source directory at {path}")
            ids = inputs.tree_ids(path)
            if not ids or ids[1].hex() != digest:
                raise ValueError(f"{path}: expected SHA-256 tree {digest}")


def entries(path, pattern):
    # The checked Kleaf definitions list one quoted argument or filename per line.
    return re.findall(r'^ *"(' + pattern + r')",$', path.read_text(), re.MULTILINE)


def executable(path, text):
    path.write_text(text)
    path.chmod(0o700)


def toybox(tools, host, env):
    """Kleaf uses Toybox to pack the headers embedded in kheaders.ko."""
    src = tools / "toybox"
    files = entries(tools / "kleaf/toybox.BUILD", r"toys/.*\.c")
    subprocess.run([
        "clang", "-O3", "-Wno-string-plus-int", "-funsigned-char", "-ffunction-sections",
        "-fdata-sections", '-DTOYBOX_VENDOR="-kleaf"', "-I.", "-Iandroid/linux",
        "main.c", *sorted(src.glob("lib/*.c")), *files, "-o", host / "toybox", "-lcrypto", "-lz", "-lm",
    ], cwd=src, env=env, check=True)
    executable(host / "tar", """#!/bin/sh
exec "$(dirname "$0")/toybox" tar "$@" --mtime=@0 --owner=0 --group=0 --numeric-owner --sort=name
""")


def pahole(root, host, env):
    """The generic kernel uses pahole 1.31 built against Android's libdw."""
    src = host / "dwarves"
    src.mkdir()
    tools = root / "tools"
    kernel = root / "phone/common/tools"
    kleaf, dwarf, argp, obstack = (tools / name for name in ("kleaf", "dwarves", "argp", "obstack"))
    flags = kleaf / "dwarves.bzl"
    config = entries(flags, r'#define [^"]*')
    (src / "config.h").write_text("\n".join(config) + "\n")
    files = entries(kleaf / "dwarves.BUILD", r'[^"]*\.c')

    def clang(*args):
        subprocess.run([
            "clang", "--target=x86_64-unknown-linux-musl", f"--sysroot={tools}/musl-sysroot",
            "-fPIC", f"-I{tools}/musl-include", f"-I{kernel}/lib", *args,
        ], cwd=src, env=env, check=True)

    clang("-c", "-isystem", kernel / "include", "-isystem", kernel / "include/uapi",
          *sorted(kernel.glob("lib/bpf/*.c")))
    clang("-c", "-Wall", "-Werror", f"-I{obstack}/include", f"-I{obstack}/android",
          obstack / "libiberty/obstack.c")
    include = ["-I.", f"-I{argp}", f"-I{obstack}/include"]
    clang("-c", *include, *entries(flags, r'-[^"]*'), *(dwarf / f for f in files if f != "pahole.c"))
    clang("-c", *include, dwarf / "pahole.c")
    clang(f"-I{argp}", *entries(kleaf / "argp-standalone.BUILD", r'-[^"]*'), *sorted(src.glob("*.o")),
          "-Wl,--start-lib", *sorted(argp.glob("argp-*.c")), "-Wl,--end-lib", "-fuse-ld=lld",
          "--rtlib=compiler-rt", "-pie", "-Wl,-z,nodefaultlib", f"-Wl,-rpath,{host}/lib",
          f"-L{host}/lib", "-ldw", "-lelf", "-lz-host", "-o", host / "pahole")


def prepare(root, host, env):
    tools = root / "tools"
    libs = host / "lib"
    libs.mkdir(parents=True)
    for name in LIBRARIES:
        (libs / f"{name}.so").symlink_to(tools / f"phone-{name}.so")
    (host / "bindgen").symlink_to(tools / "bindgen-191")
    for name, binary in (("dtc", "dtc"), ("pahole-127", "pahole")):
        executable(host / name, f"""#!/bin/sh
exec "{libs}/libc_musl.so" --library-path "{libs}" "{tools}/phone-{binary}" "$@"
""")
    # Use the same DWARF reader as Kleaf when generating module symbol versions.
    executable(host / "host-clang", f"""#!/bin/bash
set -eu
for input in "$@"; do
  case "$input" in
    scripts/gendwarfksyms/*|*/scripts/gendwarfksyms/*)
      args=()
      for arg in "$@"; do
        case "$arg" in
          "${{HOSTCFLAGS-}}"|"${{HOSTLDFLAGS-}}") continue ;;
          -lz) arg=-lz-host ;;
        esac
        args+=("$arg")
      done
      musl=(--target=x86_64-unknown-linux-musl --sysroot={tools}/musl-sysroot -I{tools}/musl-include)
      if [[ " $* " != *" -c "* ]]; then
        musl+=(-fuse-ld=lld --rtlib=compiler-rt -pie -Wl,-z,nodefaultlib -Wl,-rpath,{libs} -L{libs})
      fi
      exec clang "${{musl[@]}}" "${{args[@]}}" ;;
  esac
done
exec clang "$@"
""")
    toybox(tools, host, env)
    pahole(root, host, env)
