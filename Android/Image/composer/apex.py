#!/usr/bin/env -S python3 -B
"""Put a replacement service binary into the stock composer APEX and sign it as the CI build did.

    apex.py OTATOOLS KEYS STOCK_APEX BINARY OUTPUT_APEX

OTATOOLS is the unpacked otatools.zip of the same CI build. KEYS is the path prefix of the AOSP
com.android.hardware key files, hardware/interfaces/apexkey/com.android.hardware. Given the
stock binary, the output is the stock APEX byte for byte.
"""

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import ZipFile, ZipInfo

NAME = "com.android.hardware.graphics.composer.ranchu.apex"
SERVICE = "bin/hw/android.hardware.graphics.composer3-service.ranchu"
PAYLOAD = "apex_payload.img"
# apexer writes the manifest into the image itself. mke2fs creates lost+found.
GENERATED = ("apex_manifest.pb", "apex_manifest.json", "lost+found")


def run(*command):
    subprocess.run([str(c) for c in command], check=True, stdout=subprocess.DEVNULL)


def extract(otatools, apex, directory):
    tools = otatools / "bin"
    run(tools / "deapexer", "--debugfs_path", tools / "debugfs_static", "--fsckerofs_path", tools / "fsck.erofs",
        "extract", apex, directory)


def replace_payload(stock, payload, output):
    """Copy the container with one entry replaced. Order, names, dates and compression stay."""
    with ZipFile(stock) as old, ZipFile(output, "w") as new:
        if PAYLOAD not in old.namelist():
            raise ValueError(f"no {PAYLOAD} in {stock}")
        for entry in old.infolist():
            copy = ZipInfo(entry.filename, entry.date_time)
            copy.compress_type, copy.external_attr, copy.create_system = (
                entry.compress_type, entry.external_attr, entry.create_system)
            new.writestr(copy, payload.read_bytes() if entry.filename == PAYLOAD else old.read(entry))


def files(directory):
    return {p.relative_to(directory).as_posix(): p for p in sorted(directory.rglob("*"))
            if p.is_file() and p.relative_to(directory).parts[0] not in GENERATED}


def repack(otatools, keys, stock, binary, output):
    """Rebuild the payload image around `binary`, swap it into the container and sign."""
    tools = otatools / "bin"
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        work = Path(tmp)
        with ZipFile(stock) as container:
            container.extractall(work / "container", ["apex_manifest.pb", "apex_build_info.pb", "apex_pubkey"])
        if (work / "container/apex_pubkey").read_bytes() != Path(f"{keys}.avbpubkey").read_bytes():
            raise ValueError(f"{stock} does not carry the com.android.hardware public key")
        extract(otatools, stock, work / "stock")
        shutil.copytree(work / "stock", work / "payload", symlinks=True,
                        ignore=lambda folder, names: [n for n in names if folder == str(work / "stock")
                                                      and n in GENERATED])
        if not (work / "payload" / SERVICE).is_file():
            raise ValueError(f"no {SERVICE} in {stock}")
        shutil.copyfile(binary, work / "payload" / SERVICE)
        # The stock build info supplies file_contexts, owners, modes and ext4. Without
        # --do_not_check_keyname the apex.key property stays com.android.hardware, as in stock.
        run(tools / "apexer", "--force", "--payload_only", "--apexer_tool_path", tools,
            "--manifest", work / "container/apex_manifest.pb", "--build_info", work / "container/apex_build_info.pb",
            "--key", f"{keys}.pem", work / "payload", work / PAYLOAD)
        run(tools / "avbtool", "verify_image", "--image", work / PAYLOAD, "--key", f"{keys}.pem")
        replace_payload(stock, work / PAYLOAD, work / "unsigned.apex")
        # Soong's flags for an APEX. signapk puts the payload on a 16 KiB boundary.
        run("java", f"-Djava.library.path={otatools / 'lib64'}", "-jar", otatools / "framework/signapk.jar",
            "--disable-v1", "--align-file-size", f"{keys}.x509.pem", f"{keys}.pk8",
            work / "unsigned.apex", work / "signed.apex")

        # Read the result back: only the service may differ from stock.
        extract(otatools, work / "signed.apex", work / "readback")
        old, new = files(work / "stock"), files(work / "readback")
        changed = sorted(name for name in old.keys() | new.keys()
                         if name not in old or name not in new or old[name].read_bytes() != new[name].read_bytes())
        if changed not in ([], [SERVICE]) or new[SERVICE].read_bytes() != Path(binary).read_bytes():
            raise ValueError(f"repacked APEX differs from stock in {', '.join(changed)}")
        (work / "signed.apex").replace(output)


def main(argv):
    if len(argv) != 5:
        sys.exit(__doc__.strip())
    otatools, keys, stock, binary, output = argv
    repack(Path(otatools).resolve(), keys, Path(stock), Path(binary), Path(output).resolve())
    print(output)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"apex: {error}")
