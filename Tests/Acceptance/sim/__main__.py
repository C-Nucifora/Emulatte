"""Run with python3 -B -m sim from Tests/Acceptance."""

from tempfile import TemporaryDirectory
import threading

from sim import Simulator


with TemporaryDirectory(prefix="emu-") as runtime, Simulator(runtime, icons=True):
    print(f"Use --runtime {runtime} and press Control-C to stop", flush=True)
    try:
        threading.Event().wait()
    except KeyboardInterrupt:
        pass
