"""writer.py on a volume with a fixed size, which it also counts as written to
the Mac. $HURT names what goes wrong."""
import os
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import writer

MAC, HURT = Path(os.environ["MAC"]), os.environ.get("HURT")
folder = Path(os.readlink(f"/proc/self/fd/{sys.argv[2]}")).parent
size = int((MAC / "size").read_text()[:-1]) * 512
pwrite = os.pwrite


def capped(file, data, at):
    used = sum(path.stat().st_size for path in folder.iterdir())
    if used + len(data) > size and HURT != "endless":
        raise OSError(28, "No space left on device")
    count = pwrite(file, data, at)
    path = MAC / "written"
    path.write_text(str((int(path.read_text()) if path.exists() else 0) + count * (10 if HURT == "tenfold" else 1)))
    if HURT == "hang" and at > 50 << 20:
        path.write_text(str(4 * 10 ** 9))
        time.sleep(100)
    return count


os.pwrite = capped
{"fill": writer.fill, "wait": writer.wait}[sys.argv[1]](int(sys.argv[2]))
