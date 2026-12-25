"""Install, launch and export a probe report through the guest service."""

import argparse
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from frames import Unavailable
from protocol import Guest, Rejected

PACKAGE = "org.local.emulatte.probe"


class ReportBytes(bytearray):
    # Guest.export normally feeds a digest one chunk at a time.
    update = bytearray.extend


def collect(guest, apk, output):
    if output.exists():
        raise FileExistsError(output)
    print("Confirm installation in Android System.", flush=True)
    guest.install(PACKAGE, apk)
    guest.launch(package=PACKAGE, activity=PACKAGE + ".ProbeActivity", display=0)
    input("Wait for the probe to close, then press Return to open the file picker. ")
    print("Select Emulatte Probe, then report.json.", flush=True)
    data = ReportBytes()
    guest.export("report.json", data)
    report = json.loads(data)
    if not isinstance(report, dict) or report.get("schema") != 2 or "build" not in report:
        raise ValueError("Expected a schema 2 probe report")
    with output.open("xb") as stream:
        stream.write(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path, help="private engine directory containing vsock.sock")
    parser.add_argument("apk", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        collect(Guest(args.runtime, timeout=None), args.apk, args.output)
    except (EOFError, OSError, ValueError, Rejected, Unavailable) as error:
        sys.exit(f"collect: {error}")


if __name__ == "__main__":
    main()
