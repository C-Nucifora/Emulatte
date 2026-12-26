"""Start an engine that takes its connections on standard input, and open named
sockets for the test tools in its private runtime folder.

    python3 -B Tests/Acceptance/engine_starter.py --window 3 -- avo-vmm cuttlefish IMAGES --runtime DIR ...

A connection to `window-3-end.sock` ends the lease of display 3.

This is for tests. Any program of the same user can use these sockets.
"""

import argparse
import os
from pathlib import Path
import selectors
import signal
import socket
import stat
import subprocess
import sys

from passed import CONTRACT, Channel, NONE, PASSED


def sockets(windows):
    """File names in the runtime folder, and what a connection to each is for."""
    yield "control.sock", ("control", "manager", NONE)
    yield "vsock.sock", ("guest", "manager", NONE)
    for display in windows:
        # Before a window has its lease there is no control connection.
        if display != NONE:
            yield f"window-{display}-control.sock", ("control", "window", display)
        yield f"window-{display}-vsock.sock", ("guest", "window", display)
        if display != NONE:
            yield f"window-{display}-end.sock", ("end", "window", display)


def listen(path):
    if path.is_socket():
        path.unlink()
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(path))
    path.chmod(0o600)
    listener.listen(128)
    return listener


def private(folder):
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    found = folder.lstat()
    if not stat.S_ISDIR(found.st_mode) or found.st_uid != os.getuid() or found.st_mode & 0o077:
        raise SystemExit(f"{folder} must be a private folder of yours")


def serve(channel, engine, listeners):
    """Hand every accepted connection over until the engine ends."""
    with selectors.DefaultSelector() as selector:
        selector.register(channel.socket, selectors.EVENT_READ)
        for listener, purpose in listeners:
            selector.register(listener, selectors.EVENT_READ, purpose)
        while engine.poll() is None:
            for key, _ in selector.select(0.5):
                if key.data is None:
                    return  # Only an answer or the end comes here, and no answer is due.
                connection, _ = key.fileobj.accept()
                with connection:
                    if key.data[0] == "end":
                        result = channel.end_lease(key.data[2])
                        connection.sendall(result.encode() + b"\n")
                    else:
                        result = channel.give(connection, *key.data)
                if result != "accepted":
                    print(f"engine_starter: {' '.join(map(str, key.data))}: {result}", file=sys.stderr)


def run(command, windows):
    """Returns the engine's exit status."""
    features = subprocess.run([command[0], "--features"], stdout=subprocess.PIPE, text=True).stdout.split()
    if PASSED["feature"] not in features:
        raise SystemExit(f"{command[0]} does not list {PASSED['feature']}")
    try:
        runtime = Path(command[command.index("--runtime") + 1])
    except (ValueError, IndexError):
        raise SystemExit("The engine's command needs --runtime")
    private(runtime)
    channel, listeners = Channel(), []

    def stop(*_):
        # The engine then powers Android off, and `serve` sees it end.
        raise KeyboardInterrupt

    # A session of its own, so that Ctrl-C reaches Android through the channel.
    engine = subprocess.Popen([*command, PASSED["flag"]], stdin=channel.child, start_new_session=True)
    channel.child.close()
    signal.signal(signal.SIGTERM, stop)
    paths = []
    try:
        # The engine answers once it can serve connections. Tools take a socket for that sign.
        first, other = socket.socketpair()
        with first, other:
            channel.give(other, "control", "manager")
        for name, purpose in sockets(windows):
            listeners.append((listen(runtime / name), purpose))
            paths.append(runtime / name)
        serve(channel, engine, listeners)
    except (KeyboardInterrupt, ConnectionError, BrokenPipeError):
        pass
    finally:
        channel.socket.close()
        for listener, _ in listeners:
            listener.close()
        for path in paths:
            path.unlink(missing_ok=True)
    return engine.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    window = CONTRACT["connections"]["displays"]["guest window"]
    choices = [*range(window["first"], window["last"] + 1), NONE]
    parser.add_argument("--window", type=int, action="append", default=[], choices=choices, metavar="DISPLAY",
                        help=f"also open the sockets of a window for this display, or {NONE} for one without a display yet")
    parser.add_argument("command", nargs="+", help="after --, the engine and its arguments")
    options = parser.parse_args()
    status = run(options.command, dict.fromkeys(options.window))
    sys.exit(status if status >= 0 else 128 - status)


if __name__ == "__main__":
    main()
