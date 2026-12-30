"""Shared launch observations for the acceptance and compatibility runners."""

from collections import namedtuple
import json
import math
from pathlib import Path
import re
import subprocess
import time

from activity_history import history_entries
from protocol import require


VISIBLE_SECONDS = 0.15
PAUSE_SECONDS = 0.1
CONTRAST = 24
Baseline = namedtuple("Baseline", "ring sequence rgb")


def oriented_size(size, package, app=None):
    """Use the pinned manifest's orientation tags. Leave flexible apps alone."""
    if app is None:
        manifest = Path(__file__).resolve().parents[1] / "Compatibility" / "apps.json"
        apps = json.loads(manifest.read_text(encoding="utf-8"))["apps"]
        app = next((item for item in apps if item["package_name"] == package), {})
    tags = app.get("exercises", [])
    landscape, portrait = "landscape_only" in tags, "portrait_only" in tags
    require(not (landscape and portrait), f"Conflicting orientations for {package}")
    if landscape or portrait:
        return tuple(sorted(size, reverse=landscape))
    return size


def check_pause(engine):
    start = time.monotonic()
    try:
        engine.send("pause")
        engine.wait("paused", start)
        time.sleep(PAUSE_SECONDS)
    finally:
        resume = time.monotonic()
        engine.send("resume")
    reported = int(engine.wait("resumed", resume)[1])
    elapsed = (time.monotonic() - start) * 1000
    require(PAUSE_SECONDS * 1000 - 1 <= reported <= elapsed + 1,
            f"Expected a 100 ms hold within {elapsed:.1f} ms, got {reported} ms")
    return f"Engine reported {reported} ms paused"


def adb(args, *command):
    result = subprocess.run(["adb", "-s", args.adb, *command], capture_output=True,
                            timeout=args.timeout, text=True, errors="replace")
    require(result.returncode == 0, result.stderr.strip() or result.stdout.strip() or "adb failed")
    return result.stdout.strip()


def displayed_ms(output, package):
    """Use the first launch of this exact package after the guest time marker."""
    pattern = re.compile(r"\bDisplayed " + re.escape(package)
                         + r"/\S+?(?: for user 0)?: \+(?:(\d+)m(?!s))?(?:(\d+)s)?(?:(\d+)ms)?(?=\s|$)")
    for line in output.splitlines():
        match = pattern.search(line)
        if match and any(match.groups()):
            minutes, seconds, millis = map(int, match.groups("0"))
            return (minutes * 60 + seconds) * 1000 + millis


class LaunchLog:
    """Keep adb optional. A lost diagnostic must not suppress the frame check."""

    def __init__(self, args):
        self.args = args
        self.error = None
        self.since = None
        if args.adb:
            self.since = self.read("shell", "date", "+%s.%N")

    def read(self, *command):
        try:
            return adb(self.args, *command)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            self.error = str(error)

    def finish(self, package, timings):
        android = None
        if self.since:
            # Android 17 writes ActivityTaskManager's Displayed lines to main.
            lines = self.read("logcat", "-b", "system", "-b", "main", "-d", "-T", self.since, "-v", "brief",
                              "ActivityTaskManager:I", "ActivityManager:I", "*:S")
            android = displayed_ms(lines or "", package)
        timings["displayed_ms"] = android
        timings["draw_ms"] = android if android is not None else timings["frame_draw_ms"]
        if self.error:
            timings["displayed_error"] = self.error


def drain_events(engine):
    """Process layouts and frames already queued, without waiting for a new one."""
    until = time.monotonic()
    while not engine.events.empty():
        when, _ = engine.event(until)
        if when >= until:
            break


def baseline(engine):
    # A display may publish nothing until the first launch.
    drain_events(engine)
    ring = engine.ring
    if not ring:
        return None
    sequence = ring.sequence
    if sequence:
        return Baseline(ring, sequence, ring.snapshot(sequence, exact=True))


def _has_pair(channel, width, low, high):
    """Two touching pixels in the given range, including diagonal strokes."""
    mask = channel.translate(bytes(low) + b"\1" * (high - low + 1) + bytes(255 - high))
    # Each matching pixel sets one bit per byte. Shift whole rows by one
    # pixel to check neighbours without wrapping across the cropped edges.
    hit = mask.find(b"\1")
    while hit >= 0:
        start = hit - hit % width
        row = int.from_bytes(mask[start:start + width], "little")
        below = int.from_bytes(mask[start + width:start + 2 * width], "little")
        if row & (row << 8 | below | below << 8 | below >> 8):
            return True
        hit = mask.find(b"\1", start + width)
    return False


def has_content(layout, rgb):
    """Ignore edge bars, grey transitions and isolated bright or dark pixels."""
    width, height = layout.width, layout.height
    x, y = width // 10, height // 10
    stride = width - 2 * x
    if stride * (height - 2 * y) < 4:
        return False
    for offset in range(3):
        channel = b"".join(rgb[(row * width + x) * 3 + offset:((row + 1) * width - x) * 3:3]
                           for row in range(y, height - y))
        # Start near the background even if the first pixel is noise. The
        # corner only guides the search. Both checks use the whole channel.
        shade = sorted(channel[:2] + channel[stride:stride + 2])[1]
        # A flat transition plus one outlier cannot supply two contrasting pairs.
        start = min(shade, 256 - CONTRAST)
        if len(channel.translate(None, bytes(range(start, start + CONTRAST)))) < 2:
            continue
        # Raise the cutoff until a dark pair fits, or lower it if no light
        # pair is at least CONTRAST levels brighter.
        low, high = 0, 255 - CONTRAST
        level = min(shade, high)
        while low <= high:
            if not _has_pair(channel, stride, 0, level):
                low = level + 1
            elif not _has_pair(channel, stride, level + CONTRAST, 255):
                high = level - 1
            else:
                return True
            level = (low + high) // 2
    return False


def _sustained(visible, until):
    # The event timestamp and the sum can round to adjacent floats at 150 ms.
    return visible is not None and math.nextafter(until, math.inf) >= visible + VISIBLE_SECONDS


def observe(engine, start, before, row, seconds, *, size=None, final_window=None):
    """Time the start of sustained content, even if the engine deduplicates frames.

    A final window requests a full compatibility sample. Other callers can
    return once content persists. Return the last readable layout even if
    its replacement has no readable pixels yet.
    """
    # A bare RGB reference has no known publication sequence.
    initial_ring, published, before = before if isinstance(before, Baseline) else (None, 0, before)
    end = start + seconds
    last = last_readable_layout = visible = None
    changing = False
    missed = False
    row.update(first_rgb_change_ms=None, first_change_ms=None, frame_draw_ms=None, frames=None)
    if final_window is not None:
        row["visible_since_ms"] = None
    while True:
        deadline = end
        if final_window is None and visible is not None:
            deadline = min(end, visible + VISIBLE_SECONDS)
        try:
            when, event = engine.event(deadline)
        except TimeoutError:
            when, event = deadline, None
        if _sustained(visible, min(when, end)):
            if row["frame_draw_ms"] is None:
                row["first_change_ms"] = row["frame_draw_ms"] = round((visible - start) * 1000, 3)
            if final_window is None:
                break
        if event is None or when >= end:
            break
        if event[0] in ("frames", "frames-off"):
            # A silent producer may still be showing its last frame. A retired
            # layout is gone, so its pixels cannot complete a visibility interval.
            if when < start and (event[0] == "frames-off" or engine.ring is not initial_ring):
                before = None
            visible = None
            if event[0] == "frames":
                last = None
                changing = False
            continue
        if event[0] != "frame" or not engine.ring:
            continue
        current = engine.layout
        if size and (current.width, current.height) != size:
            continue
        sequence = int(event[2])
        # The event stream can lag behind the ring. A notification for an
        # already published frame cannot roll back the baseline or start a draw.
        # The generation and name alone can both repeat after a reboot.
        if sequence <= published and engine.ring is initial_ring:
            continue
        rgb = engine.ring.snapshot(sequence, exact=True)
        if when < start:
            # The display can change between baseline() and the launch request.
            if rgb is not None:
                before = rgb
            continue
        if rgb is None:
            # An overwritten slot might have held a blank frame. Even if the
            # same picture returns it must now earn a fresh interval.
            visible = None
            missed = True
            continue
        if not missed and rgb == last:
            continue
        missed = False
        if (final_window is not None and when >= end - final_window
                and last is not None and rgb != last):
            changing = True
        last, last_readable_layout = rgb, current
        solid = rgb.count(rgb[:3]) == len(rgb) // 3
        if row["first_rgb_change_ms"] is None and (rgb != before if before is not None else not solid):
            row["first_rgb_change_ms"] = round((when - start) * 1000, 3)
        if solid or rgb == before or not has_content(current, rgb):
            visible = None
        elif visible is None:
            visible = when
    if last is not None:
        if not _sustained(visible, end):
            row["frames"] = "blank" if solid else "transition"
        else:
            row["frames"] = "changing" if changing else "stable"
            # A splash can earn a draw time, disappear, then give way to the app much later.
            if final_window is not None:
                row["visible_since_ms"] = round((visible - start) * 1000, 3)
    return last_readable_layout, last


def app_picture(engine, start, before, size, package, log):
    result = {}
    layout, rgb = observe(engine, start, before, result, engine.timeout, size=size)
    log.finish(package, result)
    require(result["frame_draw_ms"] is not None, f"No sustained app picture: {result}")
    # Reading the event that ended the interval can also retire its ring.
    require(layout is engine.layout and engine.ring is not None,
            "The display changed before the app picture could be confirmed")
    return layout, rgb, result


def permission_for(record, body, package):
    """Tie a resumed permission dialog to the caller on this display."""
    dialog = re.search(r"(?<![\w.])com\.(?:google\.)?android\.(?:permissioncontroller|packageinstaller)"
                       r"/[\w.]*\.GrantPermissionsActivity(?=\s|}|$)", record)
    if not dialog:
        return False
    component = re.escape(dialog[0])
    activity = re.search(r"ActivityRecord\{(\S+)", record)
    task = re.search(r"\bt(\d+)\b", record)
    history = history_entries(body)

    def in_task(entry):
        header = entry.partition("\n")[0]
        return bool(task and re.search(r"^ActivityRecord\{[^}]*\s" + re.escape(package)
                                       + r"/[^\n}]*\bt" + task[1] + r"\b", header))

    # AOSP prints the caller in the activity history. Some builds only
    # include the task number on the dialog and the activity underneath it.
    saw_dialog = False
    for index, entry in enumerate(history):
        header = entry.partition("\n")[0]
        if not re.search(r"\s" + component + r"(?=\s|})", header):
            continue
        if task and not re.search(r"\bt" + task[1] + r"\b", header):
            continue
        saw_dialog = True
        if activity and not header.startswith("ActivityRecord{" + activity[1] + " "):
            continue
        caller = re.search(r"\blaunchedFromPackage=([\w.]+)", entry)
        # Android asks about notifications on behalf of older apps. The
        # system is the caller, so check the activity just under its dialog.
        if re.search(r"\bact=android\.content\.pm\.action\.REQUEST_PERMISSIONS_FOR_OTHER(?=\s|})", entry):
            return bool(caller and caller[1] == "android" and re.search(r"\blaunchedFromUid=1000\b", entry)
                        and index + 1 < len(history) and in_task(history[index + 1]))
        if caller:
            return caller[1] == package
        caller = re.search(r"\bresultTo=ActivityRecord\{[^\n}]*?\b([\w.]+)/", entry)
        if caller:
            return caller[1] == package
        return index + 1 < len(history) and in_task(history[index + 1])
    return not saw_dialog and any(in_task(entry) for entry in history)


def activity_state(dump, display, package):
    # The summary below the last display includes activities from every display.
    dump = re.split(r"(?m)^\s*Resumed activities in task display areas\b", dump, maxsplit=1)[0]
    sections = re.split(r"(?m)^\s*Display #(\d+)\b", dump)
    for number, body in zip(sections[1::2], sections[2::2]):
        if int(number) == display:
            records = re.findall(
                r"(?m)^[ \t]*(?:Resumed|(?:top|m)?ResumedActivity)[ \t]*[:=](.*)$", body)
            resumed = []
            for record in records:
                if record.strip() == "null":
                    continue
                component = re.search(r"\b([\w.]+)/", record)
                require(component, f"Unreadable resumed activity for display {display}")
                if permission_for(record, body, package):
                    return "permission_prompt"
                resumed.append(component[1])
            require(records, f"No resumed activity information for display {display}")
            return "app" if package in resumed else "other"
    raise ValueError(f"No activity dump for display {display}")


def foreground(dump, display, package):
    return activity_state(dump, display, package) == "app"
