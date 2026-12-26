"""Measure the frames received from capture.frames against the fixture's monotonic log."""

from bisect import bisect_left, bisect_right
from dataclasses import dataclass

SCENES = dict(password="f9d321", inline="e2af38", window="e52036",
              surface="da19b2", web="1465e8", compose="ee7623")
SENTINELS = dict(primary="8b2dc3", other="18c9ed")
GREEN = bytes.fromhex("24ba62")
COLOURS = {key: bytes.fromhex(value) for key, value in (SCENES | SENTINELS).items()}
FIELDS = ["password", "inline", "window", "surface-control", "surface",
          "web", "web-marked", "compose", "compose-marked"]


MAX_GAP_MS = 20
MAX_UNTESTED_PERCENT = 5
MARGIN_NS = 50_000_000


def coverage_ok(untested, total):
    return total > 0 and 100 * untested <= MAX_UNTESTED_PERCENT * total


def gap_ms(times, start, end):
    """Include the intervals crossing both edges of a change on the guest clock."""
    left = bisect_right(times, start) - 1
    right = bisect_left(times, end)
    if left < 0 or right == len(times):
        return None
    return max(times[i + 1] - times[i] for i in range(left, right)) / 1e6


def startup_sample(frames):
    times = [frame.image_ns for frame in frames]
    gap = gap_ms(times, times[0], times[0] + 2 * MARGIN_NS)
    return dict(first=frames[0].region, all_black=all(f.region == "black" for f in frames),
                gap_ms=gap, tested=gap is not None and gap <= MAX_GAP_MS)


@dataclass(frozen=True)
class Frame:
    sequence: int
    image_ns: int
    host_ns: int
    region: str
    hits: tuple[str, ...]


def contains(data, colour):
    # A three-byte match can also straddle two pixels. X is unconstrained.
    pos = data.find(colour)
    while pos >= 0 and pos % 4:
        pos = data.find(colour, pos + 1)
    return pos >= 0


def scan(data, width, height):
    if len(data) != width * height * 4 or min(width, height) < 16:
        raise ValueError("Bad RGBX frame")
    # Most fixture frames have only green, black and neutral UI. A one-byte
    # search skips eight full RGBX scans without losing a single matching pixel.
    red = data[::4]
    hits = tuple(name for name, colour in COLOURS.items()
                 if colour[0] in red and contains(data, colour))

    def pixel(x, y):
        start = (y * width + x) * 4
        return data[start:start + 3]

    # A blank screen is never proof. Require a visible backdrop on both sides
    # and a solid central rectangle, away from window corners and system bars.
    outside = [pixel(x, y) for y in (height * 3 // 8, height // 2, height * 5 // 8)
               for x in (width // 8, width * 7 // 8)]
    if bytes(3) in outside:
        return "missing", hits
    colour = pixel(width // 2, height // 2)
    if colour not in (GREEN, bytes(3), COLOURS["surface"]):
        return "mixed", hits
    left, right = width * 3 // 8, width * 5 // 8
    expected = [bytes([channel]) * (right - left) for channel in colour]
    for y in range(height * 3 // 8, height * 5 // 8):
        begin, end = 4 * (y * width + left), 4 * (y * width + right)
        if any(data[begin + i:end:4] != row for i, row in enumerate(expected)):
            return "mixed", hits
    if any(sample != GREEN for sample in outside):
        return ("video" if colour == bytes(3) else "missing"), hits
    if colour == COLOURS["surface"]:
        return "pink", hits
    return ("clear" if colour == GREEN else "black"), hits


def analyse(scene, count, journal, frames):
    times = [f.image_ns for f in frames]
    if not times or any(a >= b for a, b in zip(times, times[1:])):
        raise ValueError("Missing or nonmonotonic image timestamps")
    events = {}
    previous = -1
    for line in journal.splitlines():
        raw, name, cycle, action = line.split()
        stamp, number = int(raw), int(cycle)
        if (name != scene or not 1 <= number <= count or stamp <= previous
                or action not in ("show", "drawn", "hide", "done")):
            raise ValueError(f"Unexpected transition {line}")
        previous = stamp
        key = number, action
        if key in events and action != "drawn":
            raise ValueError(f"Duplicate transition {line}")
        events.setdefault(key, stamp)
    if not (events.get((count, "done")) == previous and times[0] < events[1, "show"]
            and previous <= times[-1]):
        raise ValueError("Capture does not bracket the log on Android CLOCK_MONOTONIC")
    rows = []
    for number in range(1, count + 1):
        start, end = events[number, "show"], events[number, "hide"]
        drawn = events.get((number, "drawn"))
        until = events.get((number + 1, "show"), previous)
        if not start < end < until or (drawn is not None and not start <= drawn <= end):
            raise ValueError(f"Bad transition order for {scene} {number}")
        on = frames[bisect_left(times, start):bisect_left(times, end)]
        off = frames[bisect_left(times, end):bisect_left(times, until)]
        black = next((f for f in on if f.region == "black"), None)
        expected = "pink" if scene == "surface-control" else "black"
        clear = next((f for f in off if f.region == "clear"), None)
        show_gap = gap_ms(times, start - MARGIN_NS, (drawn or start) + MARGIN_NS)
        hide_gap = gap_ms(times, end - MARGIN_NS, end + MARGIN_NS)
        tested = drawn is not None and all(
            gap is not None and gap <= MAX_GAP_MS for gap in (show_gap, hide_gap))
        rows.append(dict(tested=tested, show_gap_ms=show_gap, hide_gap_ms=hide_gap,
                         cycle=number, show_ns=start, drawn_ns=drawn, hide_ns=end,
                         frames=len(on), exposures=sum(exposed(scene, f) for f in on),
                         first_black_ms=None if not black else (black.image_ns - start) / 1e6,
                         expected_after_draw=bool(drawn and any(
                             f.region == expected and f.image_ns >= drawn for f in on)),
                         redacted_after_draw=bool(drawn and any(
                             f.region == "black" and f.image_ns >= drawn for f in on)),
                         cleared=clear is not None))
    return rows


def exposed(scene, frame):
    return any(scene != "surface-control" or name != "surface" for name in frame.hits)
