"""The engine's end of the channel on which the app passes connections."""

import socket
import threading
from types import SimpleNamespace

import passed

GUEST_OPERATIONS = {"displays", "displays.watch", "display.density", "text.attach",
                    "clipboard.get", "clipboard.set", "a11y.watch", "a11y.action"}


def may_run(display, line):
    """Whether a window of this display may send this command."""
    words = line.split()
    scope = passed.PASSED["windowCommands"].get(words[0]) if words else None
    if scope in (None, "any"):
        return scope == "any"
    # Surface commands carry their protocol version first.
    place = 2 if words[0].startswith("surface-") else 1
    if scope == "own or none" and words[1:] == ["none"]:
        return True
    if words[0] == "subscribe" and len(words) != 2:
        return False
    return words[place:place + 1] == [str(display)]


def may_ask(sim, display, request):
    """Whether a window of this display may make this request of Android."""
    if request["op"] not in GUEST_OPERATIONS:
        return False
    # Android refuses everything until it has the window's display, and after that has gone.
    if not any(screen.port == display for screen in sim.screens.values()):
        return False
    if "port" in request and request["port"] != display:
        return False
    if "display" in request:
        return any(screen.port == display and screen.display == request["display"]
                   for screen in sim.screens.values())
    return True


class Connections:
    """Serves passed connections until the app closes the channel."""

    def __init__(self, sim, channel, control, guest):
        self.sim, self.channel = sim, channel
        self.handlers = {"control": control, "guest": guest}
        self.leases = passed.Leases()
        self.open = []

    def run(self):
        while (received := passed.receive(self.channel, self.leases)) is not None:
            (kind, role, display), lease, what = received
            if kind == "end":
                self.end(display, lease)
                passed.accept_end(self.channel, what)
                continue
            if role == "window":
                self.end(display, lease - 1)
            self.sim.passed(kind, role, display, lease)
            thread = threading.Thread(target=self.serve, args=(kind, display, what), daemon=True)
            self.open = [entry for entry in self.open if entry[3].is_alive()]
            self.open.append((display, lease, what, thread))
            thread.start()
        for _, _, connection, _ in self.open:
            self.hang_up(connection)

    def end(self, display, lease):
        """Returns once every connection of this lease and earlier ones has ended."""
        old = [entry for entry in self.open if entry[0] == display and entry[1] <= lease]
        for _, _, connection, _ in old:
            self.hang_up(connection)
        for _, _, _, thread in old:
            thread.join()

    @staticmethod
    def hang_up(connection):
        try:
            connection.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass  # The client was first.

    def serve(self, kind, display, connection):
        with connection:
            try:
                self.handlers[kind](connection, None, SimpleNamespace(sim=self.sim, window=display))
            except (OSError, ValueError):
                pass  # The client or the end of its lease closed the connection.
