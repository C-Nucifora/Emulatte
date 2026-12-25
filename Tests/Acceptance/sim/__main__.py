"""Run with python3 -B -m sim from Tests/Acceptance."""

import argparse
from tempfile import TemporaryDirectory
import threading

from sim import Simulator


parser = argparse.ArgumentParser()
parser.add_argument("--vdm", action="store_true", help="simulate a lab image with virtual windows")
args = parser.parse_args()

with TemporaryDirectory(prefix="emu-") as runtime, Simulator(runtime, icons=True, vdm=args.vdm):
    print(f"Use --runtime {runtime} and press Control-C to stop", flush=True)
    try:
        threading.Event().wait()
    except KeyboardInterrupt:
        pass
