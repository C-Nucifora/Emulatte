"""Verify the synthetic tree without recording the guest's text."""

import json

from protocol import require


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
    find(value="x" * 4096, truncated=True)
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
                                   for n in watch.nodes.values()))
        with watch.changed:
            node, action = check_tree(watch.nodes)
        watch.command(dict(node=node, action=dict(id=action)))
        watch.wait_for(lambda: any(n.get("value") == "Opened terms" for n in watch.nodes.values()))
        cases.emit(event="tree", truncated=True, heading=True, paneTitle=True, containerTitle=True,
                   error=True, labeledBy=True, roleDescription=True, links=2, activated=True, masked=True)
