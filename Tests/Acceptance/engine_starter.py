"""Start an engine that takes its connections on standard input, and open named
sockets for the test tools in its private runtime folder.

    python3 -B Tests/Acceptance/engine_starter.py --window 3 -- avo-vmm cuttlefish IMAGES --runtime DIR ...

A connection to `window-3-end.sock` ends the lease of display 3. The next
connection to one of its sockets begins a new one.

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
        yield f"window-{display}-control.sock", ("control", "window", display)
        yield f"window-{display}-vsock.sock", ("guest", "window", display)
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
    leases = {}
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
                    kind, role, display = key.data
                    lease = leases.setdefault(display, 1) if role == "window" else 0
                    if kind == "end":
                        result = channel.end_lease(display, lease)
                        leases[display] += 1
                        try:
                            connection.sendall(result.encode() + b"\n")
                        except ConnectionError:
                            # Only the client left. Keep the engine channel open.
                            pass
                    else:
                        result = channel.give(connection, *key.data, lease)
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
        with channel.socket:
            # A signal can interrupt the wait for the engine's reply. Closing
            # with that reply unread resets the socket on Linux. Send EOF
            # and leave room for the one outstanding answer until it exits.
            try:
                channel.socket.shutdown(socket.SHUT_WR)
            except OSError:
                channel.socket.close()
            for listener, _ in listeners:
                listener.close()
            for path in paths:
                path.unlink(missing_ok=True)
            status = engine.wait()
    return status


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    window = CONTRACT["connections"]["displays"]["guest window"]
    choices = range(window["first"], window["last"] + 1)
    parser.add_argument("--window", type=int, action="append", default=[], choices=choices, metavar="DISPLAY",
                        help="also open the sockets of a window for this display, 1 to 15")
    parser.add_argument("command", nargs="+", help="after --, the engine and its arguments")
    options = parser.parse_args()
    status = run(options.command, dict.fromkeys(options.window))
    sys.exit(status if status >= 0 else 128 - status)


if __name__ == "__main__":
    main()
