#!/usr/bin/env -S python3 -B
"""Build the Android 17 phone kernel and drivers from verified local sources."""

import argparse
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

import compare_phone_build as compare
import phone_tools

RELEASE = "6.18.32-android17-5-g7db742ad9d16-ab16041044-4k"
LOCALVERSION = "-android17-5-g7db742ad9d16-ab16041044\n"
OUTPUT = "android17-6.18/common"
CONFIG_GZ = "268d248f1339c6beea396731052a139121386b03393521d010a320c69ec06a72"
FRAGMENTS = ("virtual_device_core.fragment", "virtual_device.fragment", "aarch64.fragment")
VMLINUX_SYMVERS = "5c9a1533bef30e73e3c93f2cab5ab78b0445afa4ff571bd8fee2ef5868d8290b"
DRIVERS = {
    "virtual-device": ("138b39b97781", {
        "goldfish_drivers/goldfish_address_space": ["goldfish_drivers/goldfish_address_space"],
        "goldfish_drivers/goldfish_pipe": ["goldfish_drivers/goldfish_pipe"],
        "goldfish_drivers/goldfish_sync": ["goldfish_drivers/goldfish_sync"],
        "v4l2loopback": ["v4l2loopback/v4l2loopback"],
    }),
    "virtio-media/driver": ("c8d880c2ac0a", {
        "virtio-media": ["scatterlist_builder", "virtio_media_driver", "virtio_media_ioctls"],
    }),
}
SYMBOLS = (
    "base", "allwinner", "asr", "db845c", "desktop", "exynos", "exynosauto", "fips140",
    "galaxy", "honor", "imx", "kunit", "lenovo", "mtk", "oplus", "pixel", "qcom", "trusty",
    "type_visibility", "unisoc", "virtual_device", "vivo", "wonder", "xiaomi", "xring",
)
PROTECTED = (
    "_COMMON_GKI_MODULES_LIST", "_ARM64_GKI_MODULES_LIST", "_KUNIT_FRAMEWORK_MODULES",
    "_KUNIT_COMMON_MODULES_LIST", "_KUNIT_CLK_MODULES_LIST",
)
LISTS = {
    "abi_symbollist.raw": "808689ede55711b2cb6989b88595ebed7a2f46fae0a890dc39beaac0bd43826d",
    "protected_module_names_list": "45543864b77299294eb00c0a3763c8b17171e3961382bd09670e906b5590f72d",
}


def protected_modules(path):
    """Read just the literal lists in kernel/common, without executing Starlark."""
    arrays = {}
    for node in ast.parse(path.read_text()).body:
        if isinstance(node, ast.Assign) and isinstance(node.value, ast.List):
            arrays[node.targets[0].id] = ast.literal_eval(node.value)
    exclude = set(arrays["_COMMON_UNPROTECTED_MODULES_LIST"])
    return sorted(m.removesuffix(".ko") for key in PROTECTED for m in arrays[key] if m not in exclude)


def symbol_lists(root, out, env):
    common, abi = root / "phone/common", root / "kmi/abi"
    subprocess.run([
        sys.executable, "-IB", abi / "process_symbols.py", "--in-dir", common / "gki/aarch64/symbols",
        "--out-dir", out, "--out-file", "abi_symbollist", *SYMBOLS,
    ], cwd=out, env=env, check=True)
    with (out / "abi_symbollist").open("rb") as source, (out / "abi_symbollist.raw").open("xb") as dest:
        subprocess.run([sys.executable, "-IB", abi / "flatten_symbol_list.py"],
                       cwd=out, env=env, stdin=source, stdout=dest, check=True)
    names = protected_modules(common / "bazel/modules_private.bzl")
    (out / "protected_module_names_list").write_text("\n".join(names) + "\n")
    compare.check_files(out, LISTS)


def environment(root, host):
    tools = root / "tools"
    clang, rust = tools / "clang-r584948c", tools / "rust-191"
    target = f"--target=aarch64-linux-android31 --sysroot={tools}/ndk-27"
    env = {key: os.environ[key] for key in ("HOME", "TMPDIR", "BISON_PKGDATADIR") if key in os.environ}
    env.update(
        PATH=f"{host}:{clang}/bin:{rust}/bin:{os.environ['PATH']}", LD_LIBRARY_PATH=f"{clang}/lib",
        LIBCLANG_PATH=f"{clang}/lib", RUST_LIB_SRC=f"{rust}/lib/rustlib/src/rust/library",
        RUSTC_FORCE_RUSTC_VERSION="rustc-android", LC_ALL="C", TZ="UTC", PYTHONDONTWRITEBYTECODE="1",
        KBUILD_BUILD_TIMESTAMP="Fri Aug  7 19:54:43 UTC 2026", SOURCE_DATE_EPOCH="1786132483",
        LOCALVERSION="", KBUILD_BUILD_VERSION="1", KBUILD_BUILD_USER="kleaf",
        KBUILD_BUILD_HOST="build-host", KBUILD_GENDWARFKSYMS_STABLE="1",
        USERCFLAGS=f"{target} -Wno-unused-function",
        USERLDFLAGS=f"{target} -fuse-ld=lld --rtlib=compiler-rt",
        HOSTCFLAGS=os.environ.get("HOSTCFLAGS", ""), HOSTLDFLAGS=os.environ.get("HOSTLDFLAGS", ""),
    )
    return env


def build_paths(env, root, base):
    # The build directory is part of the debug data in the vDSO build ID.
    rust = root / "tools/rust-191"
    maps = f"-ffile-prefix-map={root}/phone=/proc/self/cwd -ffile-prefix-map={base}=/proc/self/cwd/out"
    return dict(env, KCPPFLAGS=maps, KCPPFLAGS_COMPAT=maps, KCFLAGS=" -D__ANDROID_COMMON_KERNEL__",
                KRUSTFLAGS=f"--remap-path-prefix={root}/phone=/proc/self/cwd "
                           f"--remap-path-prefix={rust}=/proc/self/cwd/prebuilts/rust-toolchain/linux-x86/1.91.1.p3 "
                           f"--remap-path-prefix={base}=/proc/self/cwd/out")


def make_command(root, host, out, env, pahole):
    jobs = subprocess.check_output(["nproc"], env=env, text=True).strip()
    return ["make", "-C", root / "phone/common", f"O={out}", "ARCH=arm64", "LLVM=1",
            f"HOSTCC={host}/host-clang", "KGZIP=pigz", f"TAR={host}/tar", f"DTC={host}/dtc",
            f"PAHOLE={host}/{pahole}", f"KERNELRELEASE={RELEASE}", f"-j{jobs}"]


def check_config(out, env):
    config = out / ".config"
    phone_tools.check(config, compare.GKI[".config"])
    # Kbuild embeds this stream. A different zlib can change the kernel even
    # when the expanded configuration matches the published one.
    compressed = subprocess.check_output(["pigz", "-n", "-f", "-9"],
                                         input=config.read_bytes(), cwd=out, env=env)
    if hashlib.sha256(compressed).hexdigest() != CONFIG_GZ:
        raise ValueError("phone configuration compressed differently. Use pigz with standard zlib.")


def generic_kernel(root, host, base, env):
    common, out = root / "phone/common", base / OUTPUT
    out.mkdir(parents=True)
    env = build_paths(env, root, base)
    env["CLANG_AUTOFDO_PROFILE"] = str(common / "gki/aarch64/afdo/kernel.afdo")
    make = make_command(root, host, out, env, "pahole")
    subprocess.run([*make, "gki_defconfig"], cwd=out, env=env, check=True)
    symbol_lists(root, out, env)
    subprocess.run([
        common / "scripts/config", "--file", out / ".config",
        "--set-str", "MODULE_SIG_PROTECT_LIST", "protected_module_names_list",
        "--enable", "TRIM_UNUSED_KSYMS", "--set-str", "UNUSED_KSYMS_WHITELIST", "abi_symbollist.raw",
    ], cwd=out, env=env, check=True)
    for goal in ("olddefconfig", "syncconfig", "rustavailable"):
        subprocess.run([*make, goal], cwd=out, env=env, check=True)
    check_config(out, env)
    (out / "localversion").write_text(LOCALVERSION)
    subprocess.run([*make, "Image", "modules"], cwd=out, env=env, check=True)
    compare.check_files(out, compare.GKI)
    return out


def merge_fragments(common, virtual, out, env):
    # merge_config.sh expects plain assignments. Kleaf reads the original
    # comments to decide which choices depend on the target architecture.
    for name in FRAGMENTS:
        text = (virtual / name).read_text()
        (out / name).write_text(re.sub(r"[ \t]+# nocheck:.*", "", text))
    subprocess.run([common / "scripts/kconfig/merge_config.sh", "-m", "-r", ".config", *FRAGMENTS],
                   cwd=out, env=dict(env, KCONFIG_CONFIG=".config.tmp"), check=True)
    (out / ".config.tmp").replace(out / ".config")


def mixed_tree(gki, out):
    """Use only the generic kernel's own symbols and unstripped image."""
    for name in ("System.map", "vmlinux"):
        (out / name).symlink_to(gki / name)
    symbols = out / "vmlinux.symvers"
    with (gki / "Module.symvers").open("rb") as source, symbols.open("xb") as dest:
        for line in source:
            if line.split()[2] == b"vmlinux":
                dest.write(line)
    phone_tools.check(symbols, VMLINUX_SYMVERS)


def device_modules(root, host, base, env, gki):
    common, out = root / "phone/common", base / OUTPUT
    virtual = root / "tools/virtual-device"
    out.mkdir(parents=True)
    env = build_paths(env, root, base)
    make = make_command(root, host, out, env, "pahole-127")
    check = [sys.executable, "-B", root / "tools/kleaf/impl/check_config.py", "--dot_config", out / ".config"]
    (out / "localversion").write_text(LOCALVERSION)
    subprocess.run([*make, "gki_defconfig"], cwd=out, env=env, check=True)
    subprocess.run([*check, "--defconfig", common / "arch/arm64/configs/gki_defconfig"],
                   cwd=out, env=env, check=True)
    subprocess.run([common / "scripts/config", "--file", out / ".config",
                    "--set-str", "UNUSED_KSYMS_WHITELIST", "abi_symbollist.raw"],
                   cwd=out, env=env, check=True)
    merge_fragments(common, virtual, out, env)
    subprocess.run([*make, "olddefconfig"], cwd=out, env=env, check=True)
    subprocess.run([*check, "--post_defconfig_fragments", *(virtual / name for name in FRAGMENTS)],
                   cwd=out, env=env, check=True)
    subprocess.run([*make, "syncconfig"], cwd=out, env=env, check=True)
    phone_tools.check(out / ".config", compare.DEVICE[".config"])
    mixed_tree(gki, out)
    subprocess.run([*make, f"KBUILD_MIXED_TREE={out}", "MODULE_PAHOLE_FLAGS=--reproducible_build",
                    "modules", "arm/fvp-base-revc.dtb"], cwd=out, env=env, check=True)
    with (out / "Module.symvers").open("wb") as symbols:
        for name in ("vmlinux.symvers", "modules-only.symvers"):
            symbols.write((out / name).read_bytes())
    compare.check_files(out, compare.DEVICE)
    return out


def ddk_command(root, cwd, env, *args, stdout=None):
    # A host installation of python3-absl may live outside the system path.
    generator = root / "tools/kleaf/impl/ddk/gen_makefiles.py"
    subprocess.run([sys.executable, "-B", generator, *args], cwd=cwd, stdout=stdout,
                   env=dict(env, PYTHONPATH=os.environ.get("PYTHONPATH", "")), check=True)


def driver_files(root, base, source, common, name, version, modules, env):
    """Use Kleaf's DDK generator for the same version stamps and include paths."""
    package = Path("common-modules") / name
    tools = root / "tools"
    dest = source / package
    for path in (tools / name).rglob("*"):
        if path.suffix in (".c", ".h") and path.is_file():
            target = dest / path.relative_to(tools / name)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.symlink_to(path)

    for module, files in modules.items():
        generated = base / "gen" / Path(module).stem
        generated.mkdir(parents=True)
        stamp = generated / "localversion"
        stamp.write_text(f"-g{version}-ab16041044\n")
        inputs = generated / "sources.json"
        inputs.write_text(json.dumps([{"files": [str(package / f"{file}.c") for file in files]}]))
        args = ["--package", package, "--kernel-module-out", module + ".ko",
                "--kernel-module-srcs-json", inputs, "--localversion-file", stamp,
                "--output-makefiles", generated, "--produce-top-level-makefile",
                "--kbuild-has-linux-include", "--support-ftrace", "--gcov", "inherit"]
        if name == "virtual-device":
            args += ["--linux-include-dirs", package / "uapi", "--include-dirs", package]
        ddk_command(root, source, env, *args)
        for path in generated.rglob("*"):
            if not path.is_file() or path in (stamp, inputs):
                continue
            relative = path.relative_to(generated)
            text = path.read_text()
            if path.name.endswith("flags_shipped"):
                text = text.replace("$(ROOT_DIR)", str(source)).replace("$(COMMON_OUT_DIR)", str(common))
            if path.name == "ddk_modinfo.c":
                output = common / package / relative
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_text(text)
            target = dest / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            if not target.exists():
                target.write_text(text)
            elif target.read_text() != text:
                if path.name != "Kbuild":
                    raise ValueError(f"conflicting generated files at {target}")
                with target.open("a") as combined:
                    combined.write(text)


def external_modules(root, host, base, env, device):
    # The five external drivers use the device's prepared headers and symbols.
    # Kleaf does not supply vmlinux for these modules, so they have no split BTF.
    source = base / "src"
    out = base / "out" / OUTPUT
    common = out.parent
    out.mkdir(parents=True)
    for name in (".config", "Makefile", "Module.symvers", "localversion"):
        shutil.copyfile(device / name, out / name)
    for name in ("include", "arch/arm64/include", "scripts"):
        shutil.copytree(device / name, out / name, symlinks=True)
    (out / "source").symlink_to(root / "phone/common")

    env = build_paths(env, root, base / "out")
    env.update(ROOT_DIR=str(source), COMMON_OUT_DIR=str(common))
    env["KCPPFLAGS"] += f" -ffile-prefix-map={source}=/proc/self/cwd"
    env["KCPPFLAGS_COMPAT"] = env["KCPPFLAGS"]
    make = make_command(root, host, out, env, "pahole-127")
    for name, (version, modules) in DRIVERS.items():
        driver_files(root, base, source, common, name, version, modules, env)
        package = Path("common-modules") / name
        subprocess.run([*make, f"M={source / package}", f"MO={common / package}", "modules"],
                       cwd=out, env=env, check=True)
    return common / "common-modules"


def check_outputs(gki, device, external):
    files = [gki / name for name in ("arch/arm64/boot/Image", "vmlinux", "certs/signing_key.x509")]
    files.extend(path for _, path in compare.module_paths(gki, device, external).values())
    for path in files:
        if not path.is_file() or not path.stat().st_size:
            raise ValueError(f"missing or empty kernel output {path}")


def build(root, dest):
    if any(not re.fullmatch(r"/[a-zA-Z0-9_./+-]+", str(path)) for path in (root, dest)):
        raise ValueError("use simple absolute build paths without spaces or shell metacharacters")
    if dest.resolve() != dest or (dest.parent != root and root in dest.parents):
        raise ValueError("place the build beside the input directories or outside the source root")
    if dest.exists():
        raise FileExistsError(f"output already exists: {dest}")
    phone_tools.verify(root)
    host = dest / "host"
    env = environment(root, host)
    # The last five drivers are the first users of Kleaf's Python dependencies.
    ddk_command(root, root, env, "--help", stdout=subprocess.DEVNULL)
    dest.mkdir(mode=0o700)
    phone_tools.prepare(root, host, env)
    gki = generic_kernel(root, host, dest / "gki", env)
    device = device_modules(root, host, dest / "device", env, gki)
    external = external_modules(root, host, dest / "ddk", env, device)
    check_outputs(gki, device, external)
    return gki, device, external


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="source directory containing manifest.xml")
    parser.add_argument("output", type=Path, nargs="?", help="new directory for all build outputs")
    parser.add_argument("--list", action="store_true", help="print the Gitiles exports without building")
    args = parser.parse_args(argv)
    if args.list == bool(args.output):
        parser.error("provide an output directory or use --list")
    try:
        root = args.folder.resolve(strict=True)
        if args.list:
            for kind, path, _, url in phone_tools.sources(root):
                print(kind, path, url)
        else:
            gki, device, external = build(root, args.output.absolute())
            print(f"GKI={gki}\nDEVICE={device}\nEXTERNAL={external}")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
