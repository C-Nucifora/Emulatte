"""Check for files saved outside the hosted Sharing walk's temporary home."""

from contextlib import contextmanager
import os
from pathlib import Path
import pwd


@contextmanager
def watch_runner_folders():
    # The app and panel driver use a temporary HOME. Check the account
    # folders independently, without opening or removing any of their files.
    account = Path(pwd.getpwuid(os.getuid()).pw_dir)

    def listing():
        return {entry for name in ("Desktop", "Documents", "Downloads")
                for entry in (account / name).iterdir()}

    before = listing()

    def verify():
        added = listing() - before
        if added:
            raise RuntimeError(f"New entries in the runner’s folders during file transfer: {sorted(added)}")

    try:
        yield verify
    finally:
        verify()
