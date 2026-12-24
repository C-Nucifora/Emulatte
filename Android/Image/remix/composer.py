"""Build the patched hardware composer for the stock Ranchu APEX."""

import subprocess
import sys
from pathlib import Path

BUILD = Path(__file__).resolve().parents[1] / "composer/build.py"
APEX = "vendor/apex/com.android.hardware.graphics.composer.ranchu.apex"


def build(option, cache):
    """Run the standalone build against the unpacked stock image and return the signed APEX.

    The build keeps its inputs and results in the cache, so only a changed patch compiles again.
    """
    output = Path("composer.apex").absolute()
    patches = [flag for patch in option["patches"] for flag in ("--patch", patch)]
    subprocess.run([sys.executable, "-B", BUILD, cache, "--stock-apex", Path("fs") / APEX,
                    "--otatools", "ota", "--system-lib64", "fs/system/system/lib64",
                    "--apex", output, *patches], check=True)
    return output
