"""Verify the synthetic tree without recording the guest's text."""

from contextlib import ExitStack
import json
import re
import time

from accessibility import snapshot, watch as open_watch
from lab_timing import events, since
from launch import adb
from protocol import require

LABEL_MODE = "log.tag.EmulatteLabLabels"


def check_tree(nodes):
    def find(**fields):
        match = next((node for node in nodes.values()
                      if all(node.get(key) == value for key, value in fields.items())), None)
        require(match, "Missing tree fixture fields " + ", ".join(fields))
        return match

    require("LabOnly729" not in json.dumps(nodes), "The tree contains the synthetic password")
    secret = find(password=True)
    require(secret.get("value") and not secret["value"].strip("•")
            and {"error", "links", "labeledBy", "roleDescription"}.isdisjoint(secret),
            "Password metadata escaped")
    find(heading=True, paneTitle="Checkout", containerTitle="Contact details")
    find(value="x" * 16_384, truncated=True)
    label = find(value="Postal code")
    find(value="123", label="Postal code", labeledBy=label["id"], error="Too short",
         help="Too short. Enter four digits")
    find(role="switch", roleDescription="Changer")
    find(role="tab", roleDescription="Onglet")

    paragraph = find(value="📖 Read help or terms")
    actions = {a["id"]: a["label"] for a in paragraph.get("actions", []) if isinstance(a, dict)}
    links = paragraph.get("links", [])
    require(len(links) == 2, "Expected two inline links")
    offsets = {(link["start"], link["end"]): link["action"] for link in links}
    require(actions.get(offsets.get((8, 12))) == "help" and actions.get(offsets.get((16, 21))) == "terms",
            "Unexpected UTF-16 ranges or action IDs")
    return paragraph["id"], offsets[(16, 21)]


def tree(cases):
    cases.launch("tree")
    with cases.live() as watch:
        # The Compose controls can appear after the platform views.
        watch.wait_for(lambda: any("Delivery" in (n.get("value"), n.get("label"))
                                   for n in watch.nodes.values()), "Delivery tab")
        with watch.changed:
            node, action = check_tree(watch.nodes)
        watch.command(dict(node=node, action=dict(id=action)))
        watch.wait_for(lambda: any(n.get("value") == "Opened terms" for n in watch.nodes.values()),
                       "terms link result")
        timings = measure(cases, watch.grant)
    cases.emit(event="tree", truncated=True, heading=True, paneTitle=True, containerTitle=True,
               error=True, labeledBy=True, roleDescription=True, links=2, activated=True,
               masked=True, **timings)


def measure(cases, grant):
    # Reuse the live connection so both watches see the same panel and service.
    args = cases.args
    previous = adb(args, "shell", "getprop", LABEL_MODE)
    require(re.fullmatch(r"[A-Za-z0-9]*", previous), "Unexpected label trace property")
    timings = {}
    try:
        for mode in ("without", "with"):
            adb(args, "shell", "setprop", LABEL_MODE, mode)
            before = events(args)
            with ExitStack() as stack:
                pair = open_watch(stack, cases.lab.guest, args.display, grant)
                _, nodes, _, _ = snapshot(pair, time.monotonic() + args.timeout)
                require(any(n.get("value") == "Opened terms" for n in nodes.values()),
                        "The timed watch did not open on the same panel")
                if mode == "with":
                    check_tree(nodes)
                else:
                    require(any(n.get("value") == "123" and "labeledBy" not in n
                                and not n.get("label") for n in nodes.values()),
                            "Label lookup remained enabled")
                samples = [ns for kind, ns in since(args, before) if kind == mode + "Labels"]
                require(len(samples) == 1, "Expected one fresh guest snapshot timing")
                timings["snapshot_" + mode + "_labels_ns"] = samples[0]
    finally:
        adb(args, "shell", "setprop", LABEL_MODE, previous or "''")
    return timings
