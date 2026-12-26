"""Read a synthetic Android window from a separate assistive process."""

import json
import os
from pathlib import Path
import socket
import subprocess

from updates import check

# The joined emoji is the 100th character. Keep the whole title on the header.
SHORT_TITLE = "Revenue " + "a" * 91 + "👩‍💻"
TITLE = SHORT_TITLE + " in dollars"
TEXT = "a👩‍💻e\u0301\r\nRead guide\n"
HEADERS = [["android-3"], ["android-4"]]


def snapshot(sequence, *, headers):
    nodes = [
        dict(id=1, role="window", bounds=[0, 0, 480, 320], children=[2, 7, 8]),
        dict(id=2, role="grid", bounds=[0, 0, 480, 120], children=[3, 4, 5, 6], rows=12, columns=4),
        dict(id=3, role="heading", bounds=[0, 60, 120, 120], children=[], row=2, column=0,
             value="March", header="row"),
        dict(id=4, role="cell", bounds=[120, 0, 360, 60], children=[], row=0, column=1,
             columnSpan=2, label=TITLE, header="column"),
        dict(id=5, role="cell", bounds=[120, 60, 360, 120], children=[], row=2, column=1,
             columnSpan=2, label="42", rowHeader=3, columnHeader=4),
        dict(id=6, role="cell", bounds=[360, 60, 480, 120], children=[], row=2, column=3,
             label="17", rowHeader=3),
        dict(id=7, role="text", bounds=[0, 120, 480, 240], children=[], value=TEXT,
             links=[dict(start=15, end=20, action=1)], actions=[dict(id=1, label="guide")]),
        dict(id=8, role="textField", bounds=[0, 240, 480, 320], children=[], label="Email",
             value="alex", error="Missing domain", actions=["setText"]),
    ]
    if not headers:
        for node in nodes:
            for key in ("header", "rowHeader", "columnHeader"):
                node.pop(key, None)
    return dict(seq=sequence, roots=[1], nodes=nodes, truncated=False)


def check_current(current):
    check(current["table"] == "AXTable" and current["headers"] == HEADERS, current)
    check(current["rowTitle"] == "March" and current["columnTitle"] == TITLE, current)
    span, inside, single = current["cells"]
    check(span == inside, "Both columns must resolve to the same spanning cell")
    check(span["id"] == "android-5" and span["label"] == "42" and span["role"] == "AXCell"
          and span["row"] == [2, 1] and span["column"] == [1, 2] and span["headers"] == HEADERS, span)
    check(single["id"] == "android-6" and single["label"] == "17" and single["role"] == "AXCell"
          and single["row"] == [2, 1] and single["column"] == [3, 1]
          and single["headers"] == [["android-3"], []], single)

    check(current["text"] == TEXT and current["word"] == "guide", current)
    check(current["characters"] == [
        dict(range=[1, 5], text="👩‍💻"), dict(range=[6, 2], text="e\u0301"),
        dict(range=[8, 2], text="\r\n")], current["characters"])
    check(current["lineNumbers"] == [0, 1, 2], current["lineNumbers"])
    check(current["lines"] == [
        dict(range=[0, 10], text="a👩‍💻e\u0301\r\n"), dict(range=[10, 11], text="Read guide\n"),
        dict(range=[21, 0], text="")], current["lines"])
    check(current["boundsUnsupported"], "The guest sent no character geometry")
    check(current["link"] == dict(role="AXLink", title="guide", enabled=True), current["link"])
    field = current["field"]
    check(field["role"] == "AXTextField" and field["label"] == "Email" and field["value"] == "alex"
          and field["help"] == "Missing domain" and field["description"].startswith("invalid ")
          and field["description"].endswith(", Missing domain"), field)


def check_older(current, older):
    # The older image gives us the native role name in the Mac's language.
    # Only header associations and the context they add should change.
    plain = older["cells"][0]["description"]
    check(plain and "March" not in plain and "Revenue" not in plain and "row 3" not in plain, plain)
    span, _, single = current["cells"]
    check(span["description"] == f"{plain}, March, {SHORT_TITLE}, row 3 of 12, column 2 through 3 of 4",
          span["description"])
    check(single["description"] == f"{plain}, March, row 3 of 12, column 4 of 4", single["description"])
    cells = [dict(item, headers=[[], []], description=plain) for item in current["cells"]]
    check(older == dict(current, headers=[[], []], cells=cells), older)


def walk(home, start, running, wait, tool, gone):
    root = Path(__file__).resolve().parents[2]
    scratch = os.environ.get("SWIFT_BUILD_PATH", root / ".build")
    binary = Path(subprocess.check_output(
        ["swift", "build", "--configuration", "release", "--scratch-path", scratch, "--show-bin-path"],
        cwd=root, text=True).strip()) / "AccessibilityWindowProbe"

    # InputView needs a control socket even in a read-only window. No VM,
    # manager session or accessibility grant is involved.
    path = home / "ax.sock"
    with socket.socket(socket.AF_UNIX) as control:
        control.bind(str(path))
        control.listen()
        pid = start("accessibility", binary, path, stdin=subprocess.PIPE)
        with running["accessibility"].stdin as pipe:
            wait("Accessibility window opened", lambda: tool("android-snapshot", pid, 0) == "ready")

            def publish(sequence, *, headers):
                data = snapshot(sequence, headers=headers)
                pipe.write((json.dumps(data) + "\n").encode())
                pipe.flush()
                return json.loads(wait(f"Read Android snapshot {sequence}",
                                       lambda: tool("android-snapshot", pid, sequence)))

            current = publish(1, headers=True)
            check_current(current)
            older = publish(2, headers=False)
            check_older(current, older)
        # EOF tells the probe to close its window and terminate normally.
        gone("accessibility", 5)
    path.unlink()
