#!/usr/bin/env -S python3 -B
"""Rebuild the stock crosvm ARM64 bootloader from the unpacked Android CI 16106771 sources."""

import argparse
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "composer"))
import inputs
import virtualization as virt

MANIFEST = "ffa17e7bcf5a5b36193f7bee932906933ed06448362f94eaaaabac2e11fa3792"
# SHA-256 Git trees of the four Gitiles exports. Empty directories have no tree entry.
SOURCES = {
    "u-boot": "902f26744fabea08864b096308b5a9ea1b14ac89a5190321c8301a83eed6c38e",
    "bootable/libbootloader/libxbc": "0f4cc587f24c528e9b860edcca2cd68fb187ea2462f4e7e94e1f6d3480245f14",
    "external/dtc/libfdt": "57a1281ed03606cc388654db1f888650ceb815e3273932631b6c3111a72d7dcc",
    "clang": "3d0c7e11c8509676e49de65de8f2dce8da005935057b362dcf8fe6f2a8424a6b",
}
CONFIG = "a973361ebe082bb7413e08e8a36972c996b7d0caf124a1632aec00f478e959fe"
SYMBOLS = "6042b0c841c965107e272e8e9b0f5df322723a86a76641abbb4bb0a2fc084e8d"
DEFCONFIG = "kleaf_internal_crosvm_aarch64_defconfig"
FRAGMENTS = ("qemu-minimal", "arm", "cuttlefish", "crosvm", "crosvm-aarch64")


def check(path, expected):
    actual = inputs.sha256(path)
    if actual != expected:
        raise ValueError(f"{path}: expected SHA-256 {expected}, got {actual}")


def verify_sources(root):
    """Check the compiler, scripts and their inputs before running any of them."""
    check(root / "manifest.xml", MANIFEST)
    for name, expected in SOURCES.items():
        folder = root / name
        if folder.resolve() != folder:
            raise ValueError(f"expected a real source directory at {folder}")
        ids = inputs.tree_ids(folder)
        if not ids or ids[1].hex() != expected:
            raise ValueError(f"{folder}: expected SHA-256 tree {expected}")


def build(root):
    verify_sources(root)
    out = root / "out"
    out.mkdir()
    (out / "arch").mkdir()
    (out / "configs").mkdir()
    clang = root / "clang"
    env = os.environ.copy()
    for key in ("DTC", "LLVM", "KCONFIG_CONFIG"):
        env.pop(key, None)
    env.update(ARCH="arm64", CROSS_COMPILE="llvm-", CLANG_TRIPLE="aarch64-linux-gnu-",
               PATH=f"{clang}/bin:{env['PATH']}", LC_ALL="C", SOURCE_DATE_EPOCH="1787010508",
               LOCALVERSION="-g9d63f7b17f69-ab16106771", KCPPFLAGS=f"-ffile-prefix-map={root}=/proc/self/cwd")

    # Kleaf merges these into a defconfig before Make expands the defaults.
    subprocess.run(["u-boot/scripts/kconfig/merge_config.sh", "-m", "-r",
                    "u-boot/configs/qemu_arm64_defconfig", *(f"u-boot/{f}.fragment" for f in FRAGMENTS)],
                   cwd=root, env=dict(env, KCONFIG_CONFIG=str(out / "configs" / DEFCONFIG)), check=True)
    make = ["make", "-C", "u-boot", f"O={out}", "CC=clang", "HOSTCC=clang",
            "LD=ld.lld", "HOSTLD=ld.lld", "NM=llvm-nm"]
    subprocess.run([*make, DEFCONFIG], cwd=root, env=env, check=True)
    check(out / ".config", CONFIG)
    jobs = subprocess.check_output(["nproc"], text=True).strip()
    subprocess.run([*make, f"-j{jobs}", "all"], cwd=root, env=env, check=True)
    check(out / ".config", CONFIG)
    check(out / "u-boot.bin", virt.BINARIES[virt.LOADER][1])
    check(out / "System.map", SYMBOLS)
    return out


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="fresh build directory containing the manifest and source trees")
    args = parser.parse_args(argv)
    try:
        out = build(args.folder.resolve(strict=True))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1
    print(f"{out}/u-boot.bin and System.map match Android CI 16106771")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
