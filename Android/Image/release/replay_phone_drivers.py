#!/usr/bin/env -S python3 -B
"""Rebuild the 51 virtual-device drivers with known pahole compilation unit orders."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import compare_phone_build as compare
import phone_tools
from rebuild_phone_kernel import OUTPUT

HERE = Path(__file__).resolve().parent
# Android kernel/prebuilts/build-tools 484fbc79adb06e140839221736e08bd5939db17e, manifest.xml.
TREES = {
    "dwarves": "0600e0a939b142eb65108107c8f375a1d49bef23d59910663c76b9bd2c0fcbf1",
    "libbpf": "2ef5522f2451c3f715fe0712a4ea360002b1e09f9dedd5a7fefff3818dbc0336",
}
FEATURES = "encode_force,var,float,enum64,decl_tag,type_tag,optimized_func,consistent_func,decl_tag_kfuncs"
CONTROL = "9c99770bb403ef9f76ab2baeb9ae617f647506e4cf36a6df00f2e96854b22553"


def driver_orders(text, drivers):
    orders = {}
    for line in text.splitlines():
        name, *ids = line.split()
        order = list(map(int, ids))
        if name in orders or len(order) < 2 or sorted(order) != list(range(len(order))):
            raise ValueError(f"expected one permutation for {name}")
        orders[name] = order
    if orders.keys() != drivers.keys():
        raise ValueError("driver orders differ from the device module list")
    return orders


def build_pahole(sources, tools, scratch, env):
    """Compile Android's 1.27 against the same musl libraries as the phone build."""
    for name, digest in TREES.items():
        path = sources / name
        if path.is_symlink() or not path.is_dir():
            raise ValueError(f"expected a real source directory at {path}")
        ids = phone_tools.inputs.tree_ids(path)
        if not ids or ids[1].hex() != digest:
            raise ValueError(f"{path}: expected SHA-256 tree {digest}")
    src, bpf = sources / "dwarves", sources / "libbpf"
    argp, obstack = tools / "argp", tools / "obstack"
    (scratch / "bpf").symlink_to(bpf / "src")
    (scratch / "config.h").write_text("#define HAVE_DWFL_MODULE_BUILD_ID 1\n")
    for name in phone_tools.LIBRARIES:
        (scratch / f"{name}.so").symlink_to(tools / f"phone-{name}.so")
    shutil.copyfile(src / "dwarf_loader.c", scratch / "dwarf_loader.c")
    subprocess.run(["patch", "--batch", "--fuzz=0", "-s", "dwarf_loader.c", HERE / "pahole-order.patch"],
                   cwd=scratch, env=env, check=True)

    def clang(*args):
        subprocess.run(["clang", "--target=x86_64-unknown-linux-musl", f"--sysroot={tools}/musl-sysroot",
                        "-O2", "-fPIC", f"-I{tools}/musl-include", *args], cwd=scratch, env=env, check=True)

    include = ["-I.", f"-I{bpf}/include/uapi"]
    clang("-c", *include, f"-I{bpf}/include", f"-I{bpf}/android", "-DCOMPAT_NEED_REALLOCARRAY",
          "-include", bpf / "android/android.h", "-Wno-constant-conversion", "-Wno-user-defined-warnings",
          *sorted(bpf.glob("src/*.c")))
    clang("-c", f"-I{argp}", "-DHAVE_UNISTD_H", "-DUNUSED=[[maybe_unused]]",
          "-DHAVE_DECL_PROGRAM_INVOCATION_NAME", "-Wno-incompatible-pointer-types-discards-qualifiers",
          *sorted(argp.glob("argp-*.c")))
    clang("-c", f"-I{obstack}/include", f"-I{obstack}/android", obstack / "libiberty/obstack.c")
    files = phone_tools.entries(src / "Android.bp", r"\w+\.c")
    clang("-c", *include, f"-I{src}", f"-I{argp}", f"-I{obstack}/include", "-D_GNU_SOURCE",
          "-DDWARVES_MAJOR_VERSION=1", "-DDWARVES_MINOR_VERSION=27", "-Wno-deprecated-declarations",
          *(scratch / f if f == "dwarf_loader.c" else src / f for f in files))
    objects = sorted(scratch.glob("*.o"))
    clang(*(p for p in objects if not p.name.startswith("argp-")), "-Wl,--start-lib",
          *sorted(scratch.glob("argp-*.o")), "-Wl,--end-lib", "-fuse-ld=lld", "--rtlib=compiler-rt",
          "-pie", "-Wl,-z,nodefaultlib", "-L.", "-ldw", "-lelf", "-lz-host", "-o", "pahole")


def relink(device, path, target, env):
    """Run the final Kbuild link using only the original object files."""
    subprocess.run(["ld.lld", "-r", "-EL", "-maarch64elf", "-z", "norelro", "--fatal-warnings",
                    "--compress-debug-sections=zstd", "-z", "noexecstack", "--build-id=sha1",
                    "-T", "./scripts/module.lds", "-o", target, path.with_suffix(".o"),
                    path.with_suffix(".mod.o"), ".module-common.o"], cwd=device, env=env, check=True)


def encode(device, kernel, binary, module, order, scratch, env):
    if order is None:
        jobs = ["-j", "--reproducible_build"]
    else:
        # One encoder per unit. The diagnostic calls them in sequence.
        jobs = [f"-j{len(order)}"]
        env = dict(env, EMULATTE_CU_ORDER=",".join(map(str, order)))
    # Parsing --btf_features resets --reproducible_build in pahole 1.27.
    subprocess.run([scratch / "libc_musl.so", "--library-path", scratch, binary, "-J",
                    f"--btf_features={FEATURES}", "--lang_exclude=rust", *jobs, "--btf_base", kernel, module],
                   env=env, check=True)
    subprocess.run([device / "tools/bpf/resolve_btfids/resolve_btfids", "-b", kernel, module],
                   env=env, check=True)
    stripped = module.with_suffix(".stripped")
    subprocess.run(["llvm-strip", "--strip-debug", module, "-o", stripped], env=env, check=True)
    return stripped.read_bytes()


def exact(name, built, archive, copies):
    if not copies:
        raise ValueError(f"{name}: missing from target files")
    for path in copies:
        if built != compare.virtualization.member(archive, path):
            raise ValueError(f"{name}: replay differs from {path}")
    return dict(paths=copies, bytes=len(built), sha256=compare.sha256(built))


def replay(root, out, sources, archive, scratch):
    tools, gki, device = root / "tools", out / "gki" / OUTPUT, out / "device" / OUTPUT
    llvm = tools / "clang-r584948c/bin"
    env = dict(PATH=f"{llvm}:{os.environ['PATH']}", LLVM_OBJCOPY=str(llvm / "llvm-objcopy"),
               TMPDIR=str(scratch), LC_ALL="C")
    phone_tools.verify(root)
    compare.check_files(gki, compare.GKI)
    compare.check_files(device, compare.DEVICE)
    modules = compare.module_paths(gki, device, out / "ddk/out/android17-6.18/common-modules")
    copies = compare.stock_paths(archive, modules)
    drivers = {name: path.relative_to(device) for name, (group, path) in modules.items() if group == "device"}
    orders = driver_orders((HERE / "phone-driver-order.txt").read_text(), drivers)
    kernel = gki / "vmlinux"
    subprocess.run(["llvm-objcopy", "-O", "binary", "--only-section=.BTF", kernel, scratch / "base.btf"],
                   env=env, check=True)
    compare.check_files(scratch, {"base.btf": compare.BASE_BTF})
    build_pahole(sources, tools, scratch, env)

    # The unmodified prebuilt and our tool with replay off must agree on the original discrepancy.
    for tool in (tools / "phone-pahole", scratch / "pahole"):
        module = scratch / "control.ko"
        relink(device, drivers["cfg80211.ko"], module, env)
        control = encode(device, kernel, tool, module, None, scratch, env)
        digest = compare.sha256(control)
        if digest != CONTROL:
            raise ValueError(f"{tool}: unexpected cfg80211 control {digest}")

    def rebuild(name):
        module = scratch / name
        relink(device, drivers[name], module, env)
        built = encode(device, kernel, scratch / "pahole", module, orders[name], scratch, env)
        return name, exact(name, built, archive, copies[name])

    with ThreadPoolExecutor(max_workers=len(os.sched_getaffinity(0))) as pool:
        return dict(pool.map(rebuild, sorted(drivers)))


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="verified phone kernel inputs")
    parser.add_argument("output", type=Path, help="completed rebuild_phone_kernel.py directory")
    parser.add_argument("sources", type=Path, help="pinned dwarves and libbpf source directories")
    parser.add_argument("target_files", type=Path, help="original Android 17174557 target files ZIP")
    args = parser.parse_args(argv)
    remix = compare.remix
    pins, _, name = remix.pins(argparse.Namespace(build=remix.DEFAULT_BUILD,
                                                 target=remix.DEFAULT_TARGET, guest_only=False))
    remix.fetch(args.target_files, *pins[name], offline=True)
    with ZipFile(args.target_files) as archive, tempfile.TemporaryDirectory() as tmp:
        modules = replay(args.root.resolve(), args.output.resolve(), args.sources.resolve(), archive, Path(tmp))
    print(json.dumps(dict(kind="emulatte-phone-driver-replay", format=1, kernelBuild="16041044",
                          targetFilesSha256=pins[name][0], controlSha256=CONTROL, sourceTrees=TREES,
                          exact=len(modules), modules=modules), indent=2))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (BadZipFile, EOFError, ZlibError, OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"replay_phone_drivers: {error}")
