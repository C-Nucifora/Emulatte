"""Read Android partition notice indexes from release images and target files."""

import re
from xml.etree import ElementTree as ET

# The 2009 SDK agreement in the notice index of build 17174557.
SDK = "8eda4f979e4e6ebc26ec47fc5e8cbf9a"


def index(raw):
    """Keep the index readable when upstream licence bodies contain non-XML bytes."""
    strict = True
    try:
        doc = ET.fromstring(raw)
    except ET.ParseError:
        # Build 17174557 has form feeds and invalid UTF-8 in licence bodies.
        # Tolerate these only inside the text, never in a path or content ID.
        strict = False
        def readable(match):
            body = match[2].replace(b"\f", b" ").decode("utf-8", errors="replace")
            return match[1] + body.encode("utf-8") + b"]]>"

        # The producer may split one body across adjacent CDATA sections.
        body = rb'(<file-content\b[^>]*>[ \t\r\n]*<!\[CDATA\[)(.*?)\]\]>(?!<!\[CDATA\[)'
        clean = re.sub(body, readable, raw, flags=re.DOTALL)
        doc = ET.fromstring(clean)
    if doc.tag != "licenses" or any(t.tag not in ("file-name", "file-content") for t in doc):
        raise ValueError("unrecognised notice index")
    if any(len(t) or not t.get("contentId", "").strip() for t in doc):
        raise ValueError("nested entry or missing content ID in notice index")
    paths = {}
    for item in doc.findall("file-name"):
        if not item.text or not item.text.startswith("/"):
            raise ValueError("incomplete file-name in notice index")
        paths.setdefault(item.text, set()).add(item.attrib["contentId"])
    bodies = {item.attrib["contentId"] for item in doc.findall("file-content") if (item.text or "").strip()}
    return strict, paths, bodies
