import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest

import passed

HERE = Path(__file__).resolve().parent

# Answers each connection with what it was passed for. Stops when the channel
# closes, as the engine does, or when a manager says so.
ENGINE = f"""#!{sys.executable} -B
import socket, sys, threading
sys.path.insert(0, {str(HERE)!r})
if sys.argv[1:] == ["--features"]:
    print("stats passed-connections")
    sys.exit()
import passed
channel = socket.socket(fileno=0)
windows = {{}}
leases = passed.Leases()
reply = threading.Event()
reply.set()
def answer(purpose, connection):
    with connection, connection.makefile("rw") as stream:
        for line in stream:
            if line == "hold\\n":
                reply.clear()
            if line == "resume\\n":
                reply.set()
            stream.write(f"{{line.strip()}} {{purpose}}\\n")
            stream.flush()
            if line == "stop\\n":
                channel.shutdown(socket.SHUT_RDWR)
while (given := passed.receive(channel, leases)) is not None:
    (kind, role, display), lease, connection = given
    if kind == "end":
        for old in windows.pop(display, []):
            try:
                old.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass  # Its client left, and the thread closed it.
        if not reply.wait(20):
            raise TimeoutError("Waiting to release the lease reply")
        passed.accept_end(channel, connection)
        continue
    if role == "window":
        windows.setdefault(display, []).append(connection)
    threading.Thread(target=answer, args=(given[0], connection), daemon=True).start()
print("closed", sys.argv[1:], flush=True)
sys.exit(7)
"""


class StarterTests(unittest.TestCase):
    def setUp(self):
        # Darwin limits a socket's path to 103 bytes.
        folder = tempfile.TemporaryDirectory(dir="/tmp", prefix="es.")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.runtime = self.root / "r"
        self.engine = self.root / "engine"
        self.engine.write_text(ENGINE)
        self.engine.chmod(0o700)

    def start(self, *options):
        process = subprocess.Popen(
            [sys.executable, "-B", HERE / "engine_starter.py", *options, "--", self.engine, "cuttlefish", "--runtime", self.runtime],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(process.communicate)
        self.addCleanup(process.kill)
        return process

    def ask(self, name, line="hello"):
        path = self.runtime / name
        deadline = time.monotonic() + 20
        while not path.exists():
            self.assertLess(time.monotonic(), deadline, f"no {name}")
            time.sleep(0.01)
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(20)
            client.connect(str(path))
            if line:
                client.sendall(line.encode() + b"\n")
            with client.makefile() as replies:
                return replies.readline().strip()

    def test_each_socket_has_its_purpose(self):
        process = self.start("--window", "3", "--window", "15")
        for name, purpose in (("window-15-vsock.sock", ("guest", "window", 15)), ("control.sock", ("control", "manager", None)),
                              ("vsock.sock", ("guest", "manager", None)), ("window-3-control.sock", ("control", "window", 3)),
                              ("window-3-vsock.sock", ("guest", "window", 3))):
            for _ in range(20):  # One short connection for each request.
                self.assertEqual(self.ask(name), f"hello {purpose}")
        for path in self.runtime.iterdir():
            self.assertEqual(path.stat().st_mode & 0o777, 0o600, path.name)
        self.ask("control.sock", "stop")
        output, errors = process.communicate(timeout=20)
        self.assertEqual((process.returncode, errors), (7, ""), "the engine's own status")
        self.assertIn("'--connections-stdin'", output)
        self.assertEqual(list(self.runtime.iterdir()), [])

    def test_the_end_of_a_lease(self):
        self.start("--window", "3", "--window", "4")
        self.ask("window-4-end.sock", "")
        with socket.socket(socket.AF_UNIX) as old, socket.socket(socket.AF_UNIX) as other:
            for client, display in ((old, 3), (other, 4)):
                client.settimeout(20)
                client.connect(str(self.runtime / f"window-{display}-vsock.sock"))
                client.sendall(b"hello\n")
                self.assertTrue(client.recv(100))
            self.assertEqual(self.ask("window-3-end.sock", ""), "accepted")
            self.assertEqual(old.recv(1), b"")
            other.sendall(b"hello\n")
            self.assertTrue(other.recv(100))
        self.assertIn("('guest', 'window', 3)", self.ask("window-3-vsock.sock"))

    def test_leaving_before_the_lease_reply_keeps_the_engine_running(self):
        self.start("--window", "3")
        self.assertIn("manager", self.ask("control.sock"))
        with socket.socket(socket.AF_UNIX) as manager, socket.socket(socket.AF_UNIX) as old:
            for client, name in ((manager, "control.sock"), (old, "window-3-control.sock")):
                client.settimeout(20)
                client.connect(str(self.runtime / name))
            with manager.makefile() as replies, old.makefile() as window:
                manager.sendall(b"hold\n")
                self.assertIn("hold", replies.readline())
                old.sendall(b"hello\n")
                self.assertIn("window", window.readline())
                with socket.socket(socket.AF_UNIX) as end:
                    end.settimeout(20)
                    end.connect(str(self.runtime / "window-3-end.sock"))
                    self.assertEqual(window.readline(), "")
                # Only let the engine reply after the client has gone.
                manager.sendall(b"resume\n")
                self.assertIn("resume", replies.readline())
            self.assertIn("window", self.ask("window-3-vsock.sock"))
            self.assertEqual(self.ask("window-3-end.sock", ""), "accepted")
            self.assertIn("manager", self.ask("control.sock"))

    def test_a_signal_closes_the_channel_and_waits_for_the_engine(self):
        for number in (signal.SIGTERM, signal.SIGINT):
            process = self.start()
            self.ask("control.sock")
            process.send_signal(number)
            output, errors = process.communicate(timeout=20)
            self.assertEqual(process.returncode, 7, errors)
            self.assertIn("closed", output)

    def test_stop_with_an_unread_engine_reply(self):
        # Stop just as the first reply arrives, before the starter reads it.
        script = """
import os, signal, socket
import engine_starter

def interrupt(channel):
    channel.socket.recv(1, socket.MSG_PEEK)
    os.kill(os.getpid(), signal.SIGTERM)

engine_starter.Channel.answer = interrupt
engine_starter.main()
"""
        result = subprocess.run(
            [sys.executable, "-B", "-c", script, "--", self.engine, "cuttlefish", "--runtime", self.runtime],
            cwd=HERE, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            timeout=20, text=True)
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertIn("closed", result.stdout)
        self.assertEqual(list(self.runtime.iterdir()), [])

    def test_what_it_refuses(self):
        for display in ("0", "16", "255"):
            self.assertIn("invalid choice", self.start("--window", display).communicate(timeout=20)[1])
        self.runtime.mkdir(mode=0o755)
        self.runtime.chmod(0o755)
        process = self.start()
        self.assertIn("private folder", process.communicate(timeout=20)[1])
        self.engine.write_text("#!/bin/sh\necho stats\n")
        process = self.start()
        self.assertIn("does not list passed-connections", process.communicate(timeout=20)[1])


class ReceiveTests(unittest.TestCase):
    """The stand-in's end, against what the engine's own tests expect."""

    def setUp(self):
        self.channel = passed.Channel()
        self.leases = passed.Leases()
        for end in (self.channel.socket, self.channel.child):
            self.addCleanup(end.close)

    def test_fields_that_go_together(self):
        for display in range(256):
            shown = None if display == 255 else display
            for fields, good in (((1, 1), display == 255), ((1, 2), 0 < display < 16), ((2, 1), display == 255),
                                 ((2, 2), 0 < display < 16), ((0, 1), False), ((1, 0), False), ((3, 1), False)):
                self.assertEqual(passed.purpose(*fields, display) is not None, good, (fields, display))
                if good:
                    self.assertEqual(passed.purpose(*fields, display)[2], shown)

    def test_a_bad_record_is_answered_and_the_next_one_works(self):
        ours, theirs = socket.socketpair()
        self.addCleanup(ours.close)
        good = passed.record("control", "manager", 255, 9)
        sender = self.channel.socket
        socket.send_fds(sender, [b"\2" + good[1:]], [theirs.fileno()])
        socket.send_fds(sender, [good[:3] + b"\1" + good[4:]], [theirs.fileno()])
        sender.sendall(good)
        socket.send_fds(sender, [good], [theirs.fileno()] * 2)
        with open(os.devnull) as null:
            socket.send_fds(sender, [good[:8] + b"\0" * 8], [null.fileno()])
        # In two parts, with the descriptor on the second.
        sender.sendall(good[:5])
        socket.send_fds(sender, [good[5:]], [theirs.fileno()])
        theirs.close()
        purpose, lease, connection = passed.receive(self.channel.child, self.leases)
        self.assertEqual(lease, 0)
        self.assertEqual(purpose, ("control", "manager", None))
        self.assertFalse(connection.get_inheritable())
        with open(os.devnull) as null:
            socket.send_fds(sender, [passed.lease_end(3, 4, 1)], [null.fileno()])
        sender.sendall(passed.lease_end(0, 4, 1) + passed.lease_end(3, 4, 0) + passed.lease_end(3, 5, 1))
        self.assertEqual(passed.receive(self.channel.child, self.leases), (("end", "window", 3), 1, 5))
        passed.accept_end(self.channel.child, 5)
        answers = sender.recv(1024)
        self.assertEqual([answers[at + 1] for at in range(0, len(answers), 16)], [1, 2, 3, 3, 2, 0, 3, 2, 2, 0])
        connection.close()
        self.assertEqual(ours.recv(1), b"", "every other copy is closed")
        sender.sendall(good[:15])
        sender.close()
        self.assertIsNone(passed.receive(self.channel.child, self.leases))

    def test_a_lease_that_is_over(self):
        sender, engine = self.channel.socket, self.channel.child
        ours, theirs = socket.socketpair()
        self.addCleanup(ours.close)
        self.addCleanup(theirs.close)

        def send(lease):
            socket.send_fds(sender, [passed.record("guest", "window", 3, 9, lease)], [theirs.fileno()])

        send(0)
        send(2)
        purpose, lease, connection = passed.receive(engine, self.leases)
        connection.close()
        self.assertEqual((purpose, lease), (("guest", "window", 3), 2))
        sender.sendall(passed.lease_end(3, 9, 2))
        passed.receive(engine, self.leases)
        passed.accept_end(engine, 9)
        for lease in (1, 2, 3):
            send(lease)
        _, lease, connection = passed.receive(engine, self.leases)
        connection.close()
        self.assertEqual(lease, 3)
        answers = sender.recv(1024)
        self.assertEqual([answers[at + 1] for at in range(0, len(answers), 16)], [2, 0, 0, 5, 5, 0])


if __name__ == "__main__":
    unittest.main()
