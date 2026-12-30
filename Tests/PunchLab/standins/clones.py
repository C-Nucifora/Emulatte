"""Linux stand-ins for the two macOS operations. The guest folder goes with userdata."""

import ctypes
import os
from pathlib import Path
import shutil


def clone(source, folder, name):
    disk, target = Path(f"/proc/self/fd/{source}"), Path(f"/proc/self/fd/{folder}")
    with disk.open("rb") as old, (target / name).open("xb") as new:
        shutil.copyfileobj(old, new)
    if name == "userdata.img":
        shutil.copytree(disk.resolve().parent / "guest", target / "guest")


def swap(left, right, name):
    exchange = ctypes.CDLL(None, use_errno=True).renameat2
    for entry in (name, "guest") if name == "userdata.img" else (name,):
        leaf = os.fsencode(entry)
        if exchange(left, leaf, right, leaf, 2):  # RENAME_EXCHANGE
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error), entry)
