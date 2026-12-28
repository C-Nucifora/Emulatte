#!/usr/bin/env -S python3 -B
"""Map published test keys to private ones. Create a private set.

Nothing here reads or prints private key contents. The signing tools get paths.
"""

import argparse
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
AVB = "avb.pem"
SIGNING_ALIAS = Path("emulatte-keys")
TESTKEY = "build/make/target/product/security/testkey"
# AOSP's own signing guide names the replacement for testkey this way.
RENAMED = {"testkey": "releasekey"}


def table(path=HERE / "keys.txt"):
    """Return {published certificate or payload key: file name of its replacement}."""
    certificates, payloads = {}, {}
    for line in path.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        kind, source = line.split()
        base = source.rsplit("/", 1)[-1].removesuffix(".pem")
        name = RENAMED.get(base, base)
        group = {"certificate": certificates, "payload": payloads}[kind]
        if source in group or name in group.values():
            raise ValueError(f"duplicate key in {path}: {source}")
        group[source] = name
    return certificates, payloads


def files(certificates, payloads):
    names = {AVB}
    for name in certificates.values():
        names |= {name + ".pk8", name + ".x509.pem"}
    return names | {name + ".pem" for name in payloads.values()}


def check(directory):
    """Refuse a key folder that others can read, that sits in the checkout or lacks a key."""
    directory = Path(directory).resolve()
    if directory.is_relative_to(ROOT):
        raise ValueError("keep keys outside the repository")
    if not directory.is_dir():
        raise ValueError("the key folder does not exist")
    missing = []
    for name in sorted(files(*table())):
        path = directory / name
        if not path.is_file():
            missing.append(name)
        elif not name.endswith(".x509.pem") and path.stat().st_mode & 0o077:
            raise ValueError(f"other users can read {name}. Set its mode to 0600")
    if missing:
        raise ValueError(f"{len(missing)} keys missing, starting with {missing[0]}")
    if directory.stat().st_mode & 0o077:
        raise ValueError("other users can open the key folder. Set its mode to 0700")
    return directory


def create(directory, subject):
    """Write one RSA 4096 key for each entry in the table. Never replace a file."""
    directory = Path(directory).resolve()
    if directory.is_relative_to(ROOT):
        raise ValueError("keep keys outside the repository")
    certificates, payloads = table()
    os.umask(0o077)
    directory.mkdir(parents=True, exist_ok=True)
    if any(directory.iterdir()):
        raise ValueError("choose an empty folder for new keys")

    def openssl(*args):
        subprocess.run(["openssl", *args], check=True, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    for name in sorted(certificates.values()):
        pem, out = directory / f".{name}.tmp", directory / name
        try:
            openssl("genrsa", "-out", pem, "4096")
            openssl("req", "-new", "-x509", "-sha256", "-days", "10950", "-key", pem,
                    "-subj", f"/CN={subject} {name}", "-out", f"{out}.x509.pem")
            openssl("pkcs8", "-topk8", "-nocrypt", "-in", pem, "-outform", "DER", "-out", f"{out}.pk8")
        finally:
            pem.unlink(missing_ok=True)
    for name in sorted(payloads.values()):
        openssl("genrsa", "-out", directory / f"{name}.pem", "4096")
    openssl("genrsa", "-out", directory / AVB, "4096")
    return check(directory)


def main(argv):
    parser = argparse.ArgumentParser(description="Create a private key set outside the repository.")
    parser.add_argument("directory", type=Path, help="new private folder")
    parser.add_argument("--subject", default="Emulatte", help="certificate common name prefix")
    args = parser.parse_args(argv)
    create(args.directory, args.subject)
    print(f"Created {len(files(*table()))} key files. Back them up offline. Losing one ends updates.")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        # CalledProcessError names the command and key paths, never key contents.
        sys.exit(f"keys: {error}")
