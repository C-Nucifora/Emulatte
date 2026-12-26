"""Records that pass connections to the engine. Tools/Engine/README.md has the format."""

import os
import socket
import struct

from engine_contract import CONTRACT

PASSED = CONTRACT["connections"]
RECORD = struct.Struct("<BBBBIQ")
ANSWER = struct.Struct("<BB6xQ")
KINDS, ROLES, RESULTS = PASSED["kinds"], PASSED["roles"], PASSED["results"]
NONE = PASSED["noDisplay"]
END = PASSED["leaseEnd"]


def record(kind, role, display, number, lease=0):
    """A window's record needs its lease, from 1. The manager has none."""
    return RECORD.pack(PASSED["version"], KINDS[kind], ROLES[role], display, lease, number)


def lease_end(display, number, lease):
    return RECORD.pack(PASSED["version"], END["kind"], ROLES[END["role"]], display, lease, number)


class Channel:
    """The starter's end. `child` goes to the engine as its standard input."""

    def __init__(self):
        self.socket, self.child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        self.number = 0

    def give(self, connection, kind, role, display=NONE, lease=0):
        """Pass a connected socket and wait for the answer. Keep the socket open until then."""
        self.number += 1
        socket.send_fds(self.socket, [record(kind, role, display, self.number, lease)], [connection.fileno()])
        return self.answer()

    def end_lease(self, display, lease):
        """End every connection of this display's window. The next window needs a higher lease."""
        self.number += 1
        self.socket.sendall(lease_end(display, self.number, lease))
        return self.answer()

    def answer(self):
        answer = b""
        while len(answer) < ANSWER.size:
            part = self.socket.recv(ANSWER.size - len(answer))
            if not part:
                raise ConnectionError("The engine closed the channel")
            answer += part
        version, result, number = ANSWER.unpack(answer)
        if (version, number) != (PASSED["version"], self.number):
            raise ConnectionError(f"Unexpected answer {answer.hex()}")
        return next(name for name, value in RESULTS.items() if value == result)


def purpose(kind, role, display):
    """What a record's fields ask for, or None if they don't go together."""
    names = [next((name for name, value in table.items() if value == field), None)
             for table, field in ((KINDS, kind), (ROLES, role))]
    allowed = PASSED["displays"].get(" ".join(map(str, names)))
    if allowed is None:
        return None
    fits = allowed["none"] if display == NONE else "first" in allowed and allowed["first"] <= display <= allowed["last"]
    return (*names, None if display == NONE else display) if fits else None


class Leases:
    """The newest lease of each display, and whether it is over."""

    def __init__(self):
        self.newest = {}

    def over(self, display, lease):
        newest, over = self.newest.get(display, (0, False))
        return lease < newest or lease == newest and over

    def end(self, display, lease):
        if lease >= self.newest.get(display, (0, False))[0]:
            self.newest[display] = lease, True


def receive(channel, leases):
    """The engine's end, for a stand-in. Returns the purpose, the lease and the
    connected socket of the next good record and answers the bad ones. None at
    the end. Keep one `Leases` for each channel.

    A purpose with a newer lease than the display had means that the one before
    is over: close that window's connections. For ("end", "window", display)
    there is no socket. Close what came with this lease or an earlier one, then
    call `accept_end` with the number in its place.
    """
    while True:
        data, descriptors = b"", []
        while len(data) < RECORD.size:
            part, more, *_ = socket.recv_fds(channel, RECORD.size - len(data), 64)
            for descriptor in more:
                os.set_inheritable(descriptor, False)
            descriptors += more
            if not part:
                close(descriptors)
                return None
            data += part
        version, kind, role, display, lease, number = RECORD.unpack(data)
        ending = kind == END["kind"] and role == ROLES[END["role"]] and END["first"] <= display <= END["last"]
        wanted = ("end", "window", display) if ending else purpose(kind, role, display)
        if version != PASSED["version"]:
            result = "bad-version"
        elif wanted is None or not number or (wanted[1] == "window") != (lease != 0):
            result = "bad-fields"
        elif len(descriptors) != (0 if ending else 1):
            result = "bad-descriptor"
        elif ending:
            leases.end(display, lease)
            return wanted, lease, number
        elif lease and leases.over(display, lease):
            result = "lease-over"
        else:
            connection = socket.socket(fileno=descriptors.pop())
            result = "accepted"
            if connection.family != socket.AF_UNIX or connection.type != socket.SOCK_STREAM:
                connection.close()
                result = "bad-descriptor"
        close(descriptors)
        channel.sendall(ANSWER.pack(PASSED["version"], RESULTS[result], number))
        if result == "accepted":
            if lease:
                leases.newest[display] = lease, False
            return wanted, lease, connection


def accept_end(channel, number):
    channel.sendall(ANSWER.pack(PASSED["version"], RESULTS["accepted"], number))


def close(descriptors):
    for descriptor in descriptors:
        os.close(descriptor)
