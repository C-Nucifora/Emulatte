#!/usr/bin/env -S python3 -B
"""Rebuild one of the two ARM64 kernels in the stock Android virtualisation module."""

import argparse
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "composer"))
import inputs
import virtualization as virt


@dataclass(frozen=True)
class Kernel:
    image: str
    epoch: int
    manifest: str
    common: str
    rust: str
    config: str


# SHA-256 of each CI manifest, exported Git trees and expanded configuration.
KERNELS = {
    "microdroid": Kernel(
        virt.KERNEL, 1778218020,
        "de02909db92e73f919d38f970d1eacacb1b01fa91aafac2f3906dd927a9afcc2",
        "f7369530896c368639efd84aa65dddcbe2a51882c347524954d2cf68e463696c",
        "32fc129edd3d05d6ed535fb93d67c2b5f4e2a86d075cbd8d3061dc1926e9add7",
        "501679e2ef539877f9acc690221d2e45fc4304c3b1ed9dd0f1ca3e7e5a81d729"),
    "crashdump": Kernel(
        virt.CRASH, 1770957363,
        "518b48dc0e706f0e4801957ef8356261144f599971be44fbe56d814041d2a0ed",
        "715969c12a6e9ca42f324b958c18717463d8435be91b2998363b84c0444ece0e",
        "249e514eefc64280d4de4715eeb699c2bfef20c9890c49d4ccacd407c0dff319",
        "cd879c5232b66d2738aa0cf7c5d8136e920d8c3a1a978a4e015e4cd5822a9054"),
}
TOOLS = {
    "clang-r536225": "2de80413d95f5ffb68196480fabd2549a240007e4bd8cab323ce38ef6607b466",
    "ndk-26": "d1f3c243b24ec6833de104e7568a3428187ffc5a3dfa7bd626ec989c77a43db5",
    "avf": "e498c771887db64d0bf10bc8e45614adb40bf5adf0fdc1b941ec61d969fbab69",
}
MICRODROID_CONFIG_GZ = "0467f60b456ca11a526a2b1005f35be0fb98d804b1fd84773a0c57a16eaf2974"


def check(path, expected):
    if path.resolve() != path or not path.is_file() or inputs.sha256(path) != expected:
        raise ValueError(f"{path}: expected a regular file with SHA-256 {expected}")


def check_tree(folder, expected):
    if folder.resolve() != folder or not folder.is_dir():
        raise ValueError(f"expected a real source directory at {folder}")
    ids = inputs.tree_ids(folder)
    if not ids or ids[1].hex() != expected:
        raise ValueError(f"{folder}: expected SHA-256 tree {expected}")


def build(work, name):
    if any(char.isspace() or char == ":" for char in str(work)):
        raise ValueError("Kbuild needs a work path without whitespace or colons")
    kernel = KERNELS[name]
    root = work / name
    tools = work / "tools"
    check(root / "manifest.xml", kernel.manifest)
    check_tree(root / "common", kernel.common)
    check_tree(root / "rust", kernel.rust)
    for folder, expected in TOOLS.items():
        check_tree(tools / folder, expected)

    # The vDSO build ID depends on this relative output path in the compiler's debug data.
    (root / "out").mkdir()
    out = root / "out/android16-6.12/common"
    clang, host, rust = tools / "clang-r536225", tools / "avf", root / "rust"
    target = f"--target=aarch64-linux-android31 --sysroot={tools}/ndk-26"
    prefix = f"-ffile-prefix-map={root}=/proc/self/cwd"
    release, expected = virt.BINARIES[kernel.image]
    env = {key: os.environ[key] for key in ("HOME", "TMPDIR", "BISON_PKGDATADIR") if key in os.environ}
    env.update(
        PATH=f"{host}/bin:{clang}/bin:{rust}/bin:{os.environ['PATH']}",
        LD_LIBRARY_PATH=f"{host}/lib64:{clang}/lib",
        LIBCLANG_PATH=f"{clang}/lib", RUST_LIB_SRC=f"{rust}/lib/rustlib/src/rust/library",
        RUSTC_FORCE_RUSTC_VERSION="rustc-android", LC_ALL="C", TZ="UTC",
        KBUILD_BUILD_TIMESTAMP=time.strftime("%a %b %e %T UTC %Y", time.gmtime(kernel.epoch)),
        SOURCE_DATE_EPOCH=str(kernel.epoch), LOCALVERSION="", KBUILD_BUILD_VERSION="1",
        KBUILD_BUILD_USER="kleaf", KBUILD_BUILD_HOST="build-host", KBUILD_GENDWARFKSYMS_STABLE="1",
        KCPPFLAGS=prefix, KCPPFLAGS_COMPAT=prefix, KRUSTFLAGS=f"--remap-path-prefix={root}=/proc/self/cwd",
        USERCFLAGS=f"{target} -Wno-unused-function",
        USERLDFLAGS=f"{target} -fuse-ld=lld --rtlib=compiler-rt",
    )
    jobs = subprocess.check_output(["nproc"], env=env, text=True).strip()
    make = ["make", "-C", "common", f"O={out}", "ARCH=arm64", "LLVM=1", "KGZIP=pigz",
            f"DTC={host}/bin/dtc", f"KERNELRELEASE={release}", f"-j{jobs}"]
    for goal in (f"{name}_defconfig", "syncconfig", "Image"):
        subprocess.run([*make, goal], cwd=root, env=env, check=True)
        if goal in ("syncconfig", "Image"):
            check(out / ".config", kernel.config)
        if goal == "syncconfig" and name == "microdroid":
            # Kbuild pipes .config through pigz. Some zlib replacements change the stream.
            compressed = subprocess.check_output(
                ["pigz", "-n", "-f", "-9"], input=(out / ".config").read_bytes(), env=env, cwd=root)
            if hashlib.sha256(compressed).hexdigest() != MICRODROID_CONFIG_GZ:
                raise ValueError("Microdroid configuration compressed differently. Use pigz with standard zlib.")
    image = out / "arch/arm64/boot/Image"
    check(image, expected)
    return image


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", choices=KERNELS)
    parser.add_argument("folder", type=Path, help="directory holding the exported kernel sources and tools")
    args = parser.parse_args(argv)
    try:
        image = build(args.folder.resolve(strict=True), args.kernel)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1
    release, _ = virt.BINARIES[KERNELS[args.kernel].image]
    print(f"{image} matches {release}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
