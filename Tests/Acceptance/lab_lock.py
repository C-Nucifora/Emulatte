"""Pause a snapshot and a write to a synthetic Mac file across a manual PIN lock."""

from contextlib import nullcontext
import json
import struct
import sys
import time
import uuid

from accessibility import event, session, snapshot, validate_snapshot, watch
from device_common import ROOT, refused
from device_state import StateChecks
from protocol import read_exact, receive, receive_body, reply_size, require


def prompt(message):
    print(message, file=sys.stderr, flush=True)
    input()


def answer(sock, **fields):
    frame = json.dumps(dict(v=1, ok=True, **fields)).encode()
    sock.sendall(struct.pack(">I", len(frame)) + frame)


def pending_write(pair, root, size, automatic=False):
    """Serve a zero-filled file without opening any path on the Mac."""
    sock, stream = pair
    file = dict(root, id="data", name="lab.bin", size=size, directory=False, writable=True)
    handles = {}
    # The operator needs time to open the file through the picker and start a write.
    if not automatic:
        sock.settimeout(None)
        print("Open Mac/lab.bin read-write, read it, then start a large write.", file=sys.stderr)
    while True:
        length = reply_size(stream)
        require(length <= 1 << 20, "Oversized folder request")
        req = json.loads(read_exact(stream, length))
        require(req["v"] == 1, "Invalid folder protocol")
        op = req["op"]
        if op == "stat":
            answer(sock, entry={root["id"]: root, file["id"]: file}[req["id"]])
        elif op == "list" and req["id"] == root["id"]:
            answer(sock, entry=file)
            answer(sock, done=True)
        elif op == "child":
            answer(sock, child=req["parent"] == root["id"] and req["id"] == file["id"])
        elif op == "open" and req["id"] == file["id"] and req["mode"] in ("r", "rw"):
            handle = str(uuid.uuid4())
            handles[handle] = req["mode"]
            answer(sock, handle=handle)
        elif req.get("handle") not in handles:
            raise ValueError("Use the existing lab.bin in rw mode without truncating it")
        elif op == "size":
            answer(sock, size=size)
        elif op == "read":
            require(0 < req["size"] <= 1 << 20 and req["offset"] >= 0, "Invalid read")
            count = min(req["size"], max(0, size - req["offset"]))
            answer(sock, size=count)
            sock.sendall(bytes(count))
        elif op in ("close", "abandon"):
            del handles[req["handle"]]
            answer(sock)
        elif op == "write":
            require(handles[req["handle"]] == "rw" and 0 < req["size"] <= 1 << 20,
                    "Invalid folder write")
            return req["size"]
        else:
            raise ValueError("Unexpected operation on lab.bin")


def check_lock(stack, guest, args, emit, driver=None):
    require(args.bytes > 0, "Specify a positive synthetic file size")
    grant = str(uuid.uuid4())
    session(stack, guest, grant, guest.call("a11y.status"))
    posts = stack.enter_context(guest.request("notifications.watch"))
    event(posts[1], "ready")
    if driver:
        driver.post(1)
    else:
        prompt("Post one public test notification. Press Return.")
    initial = event(posts[1], "posted")
    if driver:
        driver.verify(initial, 1)
    token = initial["id"]

    root = dict(ROOT, name="Lab")
    folder = stack.enter_context(guest.request("folder.attach", root=root))
    receive(folder[1])
    if driver:
        count = driver.open_file(grant, folder, root)
    else:
        count = pending_write(folder, root, args.bytes)
    folder[0].settimeout(guest.timeout)
    # Both frames have started. They may already be queued in the transport.
    trees = watch(stack, guest, args.display, grant)
    stream = trees[1]
    size = reply_size(stream)
    emit(event="paused", snapshot_bytes=size, write_bytes=count)
    with driver.locked() if driver else nullcontext():
        if not driver:
            prompt("Lock Android. Leave the PIN screen visible and press Return.")
        refused(lambda: guest.call("clipboard.get"), "locked")
        read_exact(folder[1], count)
        answer(folder[0], size=count)
        seq, nodes, _, _ = validate_snapshot(receive_body(stream, size), 0)
        require(nodes, "Expected a populated tree before locking")
        event(stream, "locked")
        require(event(posts[1], "removed")["id"] == token, "Wrong notification withdrawn")
        refused(lambda: guest.call("folder.attach", root=ROOT), "locked")
        refused(lambda: guest.call("a11y.action", display=args.display, grant=grant,
                                   node=next(iter(nodes)), action="focus"), "locked")
        emit(event="locked", drained_seq=seq)
        if driver:
            driver.retry()
            driver.post(2)
        else:
            prompt("Retry the open handle and post a notification while locked. Keep it open. Press Return.")
        refused(lambda: guest.call("clipboard.get"), "locked")
        for pair in (folder, trees, posts):
            StateChecks.quiet(pair)
    if not driver:
        prompt("Unlock Android, post one fresh test notification and press Return.")
    resumed, _, _, _ = snapshot(trees, time.monotonic() + guest.timeout, seq)
    if driver:
        emit(event="credential-cleared")
        driver.post(3)
    fresh = event(posts[1], "posted")
    if driver:
        driver.verify(fresh, 3)
    require(fresh["id"] != token, "Old notification token reused")
    emit(event="resumed", seq=resumed)
