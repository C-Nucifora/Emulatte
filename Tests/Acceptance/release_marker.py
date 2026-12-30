"""Check a running, unlocked disposable guest against its release facts.

Run init on release one. Pass the printed name to update on release two,
then to reverted on release one or confirmed after restarting release two.
Supply the expected boot's facts each time. This leaves the marker in place.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import secrets
import sys

from device_common import SERVICE, check_shape, checked_reply
from frames import Unavailable
from protocol import Guest, Rejected, receive, require

PROBE = "org.local.emulatte.probe"
ORIGINAL, UPDATED = b"one", b"release two"


def check_build(guest, facts):
    check_shape(facts, {"kind": "string", "format": "integer", "sdk": "integer",
                        "secure": "boolean", "debuggable": "boolean", "osVersion": "string",
                        "android": {"fingerprint": "string", "securityPatch": {"system": "string"}}},
                "facts")
    android = facts["android"]
    require(facts["kind"] == "emulatte-image-facts" and facts["format"] == 1 and facts["sdk"] > 0
            and facts["osVersion"] and android["fingerprint"] and android["securityPatch"]["system"],
            "Invalid release facts")
    require(facts["secure"] and not facts["debuggable"], "Expected secure, non-debuggable release facts")
    expected = dict(fingerprint=android["fingerprint"], type="user", sdk=str(facts["sdk"]),
                    release=facts["osVersion"], securityPatch=android["securityPatch"]["system"])
    apps = checked_reply("list", guest.call("list"))
    require(apps["sdk"] == facts["sdk"], f"Unexpected list SDK {apps['sdk']}")
    image = checked_reply("image.info", guest.call("image.info"))["image"]
    for key, value in expected.items():
        require(image[key] == value, f"Expected {key} {value!r}, got {image[key]!r}")


def check_marker(guest, package, name, expected):
    listing = checked_reply("obb.list", guest.call("obb.list", package=package))
    sizes = [f["size"] for f in listing["files"] if f["name"] == name]
    wanted = [] if expected is None else [len(expected)]
    require(sizes == wanted, f"Expected sizes {wanted} for {name}, got {sizes}")
    if package == PROBE and expected is not None:
        print(f"Select Emulatte Probe, then {name}.", file=sys.stderr, flush=True)
        digest = hashlib.sha256()
        size = guest.export(name, digest)
        require(size == len(expected) and digest.digest() == hashlib.sha256(expected).digest(),
                f"Unexpected contents for {name}")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--disposable-runtime", type=Path, required=True)
    parser.add_argument("--facts", type=Path, required=True)
    parser.add_argument("--probe", action="store_true",
                        help="check equal-size markers with the installed Emulatte Probe and Android picker")
    parser.add_argument("phase", choices=("init", "update", "reverted", "confirmed"))
    parser.add_argument("marker", nargs="?")
    args = parser.parse_args(argv)
    name = args.marker
    if args.phase == "init":
        if name is not None:
            parser.error("init generates its own marker")
        name = f"emulatte-update-{secrets.token_hex(16)}.obb"
    elif not re.fullmatch(r"emulatte-update-[0-9a-f]{32}\.obb", name or ""):
        parser.error("pass the marker printed by init")

    guest = Guest(args.disposable_runtime, timeout=None)
    check_build(guest, json.loads(args.facts.read_text(encoding="utf-8")))
    package = PROBE if args.probe else SERVICE
    updated = b"two" if args.probe else UPDATED
    before = dict(init=None, update=ORIGINAL, reverted=ORIGINAL, confirmed=updated)
    check_marker(guest, package, name, before[args.phase])
    if args.phase in ("init", "update"):
        data = ORIGINAL if args.phase == "init" else updated
        with guest.request("obb.import", package=package, name=name, size=len(data)) as (sock, stream):
            sock.sendall(data)
            receive(stream)
        check_marker(guest, package, name, data)
    return name


if __name__ == "__main__":
    try:
        print(main())
    except (OSError, ValueError, Rejected, Unavailable) as error:
        raise SystemExit(str(error)) from error
