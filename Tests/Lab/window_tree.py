"""Show a guest's last snapshot in a Mac window and read it as another app would.

VoiceOver stays off. The window uses the Mac app's own accessibility code.
"""

import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def last_snapshot(lines):
    rows = [row for row in map(json.loads, lines) if row.get("event") == "snapshot"]
    if not rows:
        raise ValueError("No snapshot in that file")
    # Escaped, because the window reads one line at a time and Unicode has more line ends.
    return rows[-1]["seq"], json.dumps(rows[-1])


def main():
    if len(sys.argv) != 2:
        sys.exit("Usage: window_tree.py SNAPSHOTS.jsonl")
    with open(sys.argv[1]) as stream:
        seq, snapshot = last_snapshot(stream)
    build = ["swift", "build", "--configuration", "release"]
    subprocess.run([*build, "--product", "AccessibilityWindowProbe"], cwd=ROOT, check=True,
                   stdout=sys.stderr)
    binary = subprocess.check_output([*build, "--show-bin-path"], cwd=ROOT, text=True).strip()
    # A Unix socket path has to be short.
    with tempfile.TemporaryDirectory(dir="/tmp") as folder, socket.socket(socket.AF_UNIX) as control:
        reader = Path(folder) / "ax_tree"
        subprocess.run(["swiftc", ROOT / "Tests/Lab/ax_tree.swift", "-o", reader], check=True)
        # The window wants an engine to send input to. Nothing answers here.
        path = Path(folder) / "control.sock"
        control.bind(str(path))
        control.listen()
        window = subprocess.Popen([Path(binary) / "AccessibilityWindowProbe", path],
                                  stdin=subprocess.PIPE, text=True)
        try:
            window.stdin.write(snapshot + "\n")
            window.stdin.flush()
            subprocess.run([reader, str(window.pid), f"Android snapshot {seq}"], check=True, timeout=300)
        finally:
            window.terminate()
            window.wait()


if __name__ == "__main__":
    main()
