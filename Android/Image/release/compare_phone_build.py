"""Compare local phone kernel outputs with Android build 17174557 offline."""

import argparse
from collections import Counter
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import kernel
from kernel import remix, sha256, virtualization
import module_btf

# These paths and offsets are specific to the 4 KiB kernel from build 16041044.
LLVM = "80d3ed195ba6ad67670506dfe265d344832ef8344d913fb9e46b7b71e5744007"
BASE_BTF = "a9473a6c50b9a3c28a3bef77d52bcbed3710b49f81f8b6607b71305e22622e02"
IMAGE = "58e576d443dd42608f1d0d00367400cb8967bcdde83031ea3b184bbb55bed1a3"
GKI = {
    ".config": "8ecb5ed3a03159b694332948739c6f8333a7abcd649da770394b9946979d1831",
    "System.map": "c7e79e7d502cb3efaef8eaa445c2d3511530cff77a2e40a08df320ba6da45350",
    "Module.symvers": "712cd468c9a311abef5f5434f184b8b3cf28633a68b04cdec00bd7069b33d790",
    "kernel/kheaders_data.tar.xz": "45a9aaf46dc56fbfd5a7f10e69f04bfb9cb42af83ea7cb0f07c04c883fa223ba",
    "modules.order": "abcea4353882ac12269f9964387febd2f0294e0882cc69c18e3bf7b2c768d8d0",
}
# Recorded from the local build with the three virtual-device fragments.
DEVICE = {
    ".config": "307ef44c2f858e8b5910424c0b8adf7f24c765098d5aa7c725e2acc083c97b39",
    "Module.symvers": "4e14631d6d1cfafbce687102b4264c8f677c62935bf3cc2c53bcfd9bee0e9241",
    "modules.order": "97b8ea9bde39b7e831871fcb1e3afd16bfa2799da95cc9b382904c0bfb7625e4",
}
EXTERNAL = (
    "virtual-device/goldfish_drivers/goldfish_address_space.ko",
    "virtual-device/goldfish_drivers/goldfish_pipe.ko",
    "virtual-device/goldfish_drivers/goldfish_sync.ko",
    "virtual-device/v4l2loopback.ko",
    "virtio-media/driver/virtio-media.ko",
)
BUILD_ID = 0x1B4674C
CERTIFICATE = 0x2687E00
CERTIFICATE_SIZE = 0x2688400
TRAILER = b"~Module signature appended~\n"


def check_files(root, pins):
    for name, expected in pins.items():
        if remix.sha256(root / name) != expected:
            raise ValueError(f"SHA-256 mismatch for {root / name}")


def image_fields(image):
    """Locate the GNU build ID and public certificate with the pinned System.map."""
    note = struct.pack("<III4s", 4, 20, 3, b"GNU\0")
    if image[BUILD_ID - len(note):BUILD_ID] != note:
        raise ValueError("unexpected build ID note")
    size, = struct.unpack_from("<Q", image, CERTIFICATE_SIZE)
    certificate = image[CERTIFICATE:CERTIFICATE + size]
    if size != 1324 or certificate[:4] != b"\x30\x82\x05\x28":
        raise ValueError("unexpected system certificate list")
    rest = image[:BUILD_ID], image[BUILD_ID + 20:CERTIFICATE], image[CERTIFICATE + size:]
    return rest, image[BUILD_ID:BUILD_ID + 20].hex(), certificate


def compare_image(built, stock, certificate):
    if sha256(stock) != IMAGE:
        raise ValueError("unexpected BOOT/kernel")
    expected, stock_id, original = image_fields(stock)
    other, built_id, actual = image_fields(built)
    if other != expected:
        raise ValueError("kernel differs outside its build ID and certificate")
    if actual != certificate:
        raise ValueError("kernel certificate differs from signing_key.x509")
    return dict(exact=built == stock, builtSha256=sha256(built), stockSha256=IMAGE,
                builtId=built_id, stockId=stock_id, builtCertificateSha256=sha256(actual),
                stockCertificateSha256=sha256(original))


def before_signing(stock):
    """Identify the payload in an already pinned GKI module, without validating PKCS#7."""
    end = len(stock) - len(TRAILER) - 12
    if (end <= 0 or not stock.endswith(TRAILER)
            or stock[end:end + 8] != b"\0\0\x02\0\0\0\0\0"):
        raise ValueError("expected a signed GKI module")
    size, = struct.unpack_from(">I", stock, end + 8)
    if not 0 < size < end or not stock[:end - size].startswith(b"\x7fELF"):
        raise ValueError("invalid GKI signature size")
    return stock[:end - size]


def module_paths(gki, device, external):
    def order(root):
        return {Path(line).with_suffix(".ko") for line in (root / "modules.order").read_text().splitlines()}

    generic = order(gki)
    drivers = order(device) - generic
    modules = {}
    for group, root, paths in (("gki", gki, generic), ("device", device, drivers),
                               ("external", external, map(Path, EXTERNAL))):
        for path in paths:
            kernel.add(modules, path.name, (group, root / path))
    if len(generic) != 105 or len(drivers) != 51 or len(modules) != 161:
        raise ValueError("unexpected module lists")
    return modules


def stock_paths(archive, modules):
    paths = {}
    for name in sorted(archive.namelist()):
        if name.endswith(".ko"):
            paths.setdefault(Path(name).name, []).append(name)
    if paths.keys() != modules.keys() or sum(map(len, paths.values())) != 169:
        raise ValueError("module lists differ from target files")
    return paths


def compare_module(group, built, stock, base):
    expected = before_signing(stock) if group == "gki" else stock
    if built == expected:
        result = dict(comparison="beforeSigning" if group == "gki" else "exact")
    elif group == "device":
        result = module_btf.compare(built, stock, base)
    else:
        raise ValueError(f"{group} module differs")
    return dict(group=group, builtSha256=sha256(built), stockSha256=sha256(stock),
                expectedSha256=sha256(expected), **result)


def compare_modules(archive, args, scratch):
    modules = module_paths(args.gki, args.device, args.external)
    paths = stock_paths(archive, modules)
    output = scratch / "base.btf"
    subprocess.run([args.llvm_bin / "llvm-objcopy", "-O", "binary", "--only-section=.BTF",
                    args.gki / "vmlinux", output], check=True)
    check_files(scratch, {output.name: BASE_BTF})
    base = module_btf.base_types(output.read_bytes())
    results = {}
    for name, copies in sorted(paths.items()):
        group, binary = modules[name]
        stock = virtualization.member(archive, copies[0])
        if any(virtualization.member(archive, path) != stock for path in copies[1:]):
            raise ValueError(f"conflicting copies of {name}")
        # llvm-strip selects its mode by argv[0]. Keep the symlink's name.
        stripped = scratch / name
        subprocess.run([args.llvm_bin / "llvm-strip", "--strip-debug", binary, "-o", stripped], check=True)
        try:
            result = compare_module(group, stripped.read_bytes(), stock, base)
        except (ValueError, struct.error) as error:
            raise ValueError(f"{name}: {error}") from error
        results[name] = dict(paths=copies, **result)
    return results


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target_files", type=Path)
    parser.add_argument("gki", type=Path, help="generic kernel output directory")
    parser.add_argument("device", type=Path, help="virtual-device kernel output directory")
    parser.add_argument("external", type=Path, help="common-modules output directory")
    parser.add_argument("--llvm-bin", type=Path, required=True, help="Clang r584948c bin directory")
    args = parser.parse_args(argv)
    pins, _, name = remix.pins(argparse.Namespace(build=remix.DEFAULT_BUILD,
                                                 target=remix.DEFAULT_TARGET, guest_only=False))
    remix.fetch(args.target_files, *pins[name], offline=True)
    args.llvm_bin = args.llvm_bin.absolute()
    args.gki, args.device, args.external = args.gki.absolute(), args.device.absolute(), args.external.absolute()
    check_files(args.llvm_bin, {"llvm-objcopy": LLVM, "llvm-strip": LLVM})
    check_files(args.gki, GKI)
    check_files(args.device, DEVICE)
    with ZipFile(args.target_files) as archive, tempfile.TemporaryDirectory() as work:
        stock = virtualization.member(archive, "BOOT/kernel")
        built = (args.gki / "arch/arm64/boot/Image").read_bytes()
        image = compare_image(built, stock, (args.gki / "certs/signing_key.x509").read_bytes())
        config = virtualization.member(archive, "META/kernel_configs.txt")
        if config != kernel.configuration(built) or sha256(config) != GKI[".config"]:
            raise ValueError("embedded configuration differs from META/kernel_configs.txt")
        modules = compare_modules(archive, args, Path(work))
    counts = Counter(row["comparison"] for row in modules.values())
    unresolved = [name for name, row in modules.items() if row["comparison"] == "unresolved"]
    print(json.dumps(dict(kind="emulatte-phone-build", format=1, targetFilesSha256=pins[name][0],
                          kernelBuild="16041044", gki=GKI, device=DEVICE, image=image,
                          baseBtfSha256=BASE_BTF, counts=counts, unresolved=unresolved,
                          modules=modules), indent=2))
    return 2 if unresolved else 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (BadZipFile, EOFError, ZlibError, OSError, ValueError, struct.error, subprocess.CalledProcessError) as error:
        sys.exit(f"compare_phone_build: {error}")
