"""Exercise the capture guest draft on an isolated, disposable Android 17 development VM."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, nullcontext
from functools import partial
import json
from pathlib import Path
import re
import statistics
import subprocess
import sys
import time

import mirror
from capture_log import CaptureLog, DiagnosisTimeout, diagnosis_deadline
from capture_stream import Capture, performance
from protocol import Engine, Guest, Rejected, require
from transition_report import COLOURS, FIELDS, GREEN, MARGIN_NS, analyse, coverage_ok, startup_sample

APP = "org.local.emulatte.transitions"
SWITCH = "emulatte_lab_capture"
CASES = ["stream", *FIELDS, "web-client", "startup", "overlap", "projection", "source", "unplug", "disable",
         "stale", "stall", "lock", "shade", "toast", "video"]


def source_state(dump, display, unique_id):
    """Read the server's logical displays, including disabled panels."""
    section = re.search(r"Logical Displays: size=(\d+)\s+(.*?)Display Groups: size=", dump, re.S)
    require(section, "Missing logical displays in dumpsys display")
    entries = re.findall(r"(?m)^\s*Display (\d+):\s+mDisplayId=\1\s+"
                         r"mPrimaryDisplayDevice=([^\n]+)\s+mIsEnabled=(true|false)$", section[2])
    panels = {int(key): (device, enabled) for key, device, enabled in entries}
    require(len(panels) == int(section[1]) and 0 in panels, "Incomplete logical display list")
    suffix = f"({unique_id})"
    if display not in panels:
        require(not any(device.endswith(suffix) for device, _ in panels.values()),
                "Source still attached under another ID")
        return "absent"
    device, enabled = panels[display]
    require(device.endswith(suffix), "Source display identity changed")
    return "enabled" if enabled == "true" else "disabled"


def verdict(name, result):
    if result["exposed_frames"]:
        return "FAIL"
    if name == "web-client":
        return "INCONCLUSIVE" if result["client"] == "unknown" else "OBSERVATION"
    if (result.get("timing_coverage") == "inadequate" or result.get("live_reference") == "incomplete"
            or result.get("missing_pixels", 0)):
        return "INCONCLUSIVE"
    if not result.get("valid", True):
        return "FAIL"
    return "OBSERVATION" if name in ("toast", "video") else "PASS"


def evidence(total, untested, live, missing):
    return dict(tested=total - untested, untested=untested,
                timing_coverage="adequate" if coverage_ok(untested, total) else "inadequate",
                live_reference="valid" if live else "incomplete", missing_pixels=missing)


def interrupted(name, folder, error):
    # A late error (including cleanup) must not erase an earlier exposure.
    frames = hits = 0
    for path in folder.rglob("frames.jsonl"):
        with path.open() as stream:
            for line in stream:
                colours = json.loads(line)["hits"]
                frames += 1
                if name != "control":
                    hits += any(name != "surface-control" or colour != "surface" for colour in colours)
    return dict(frames=frames, exposed_frames=hits, error=str(error), live_reference="incomplete",
                timing_coverage="inadequate" if name in (*FIELDS, "startup", "overlap", "projection")
                else "not_applicable")


def save_summary(name, folder, result, status):
    result["exposure"] = ("control" if name == "control" else "observed" if result["exposed_frames"]
                          else "no_frames" if result.get("frames") == 0 else "none_observed")
    result.setdefault("live_reference", "not_applicable")
    result.setdefault("timing_coverage", "not_applicable")
    save(folder / "summary.json", result | dict(status=status))


def save(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


@contextmanager
def engine_connection(runtime, port, timeout):
    engine = Engine(runtime, port, timeout)
    try:
        yield engine
    finally:
        with mirror.cleanup(f"engine port {port} close"):
            engine.close()


def wait_for(fn, timeout, reason):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = fn()
        if value:
            return value
        time.sleep(0.05)
    raise TimeoutError(reason)


def live_colour(engine, deadline, since=0):
    while time.monotonic() < deadline:
        when, event = engine.event(deadline)
        if when >= since and event[0] == "frame" and engine.ring:
            rgb = engine.ring.snapshot(int(event[2]), exact=True)
            if rgb is None:
                continue
            w, h = engine.layout.width, engine.layout.height
            i = 3 * (w * (3 * h // 8) + w // 2)
            return bytes(rgb[i:i + 3])
    raise TimeoutError("No current live frame")


class Lab(mirror.Lab):
    def __init__(self, args):
        super().__init__(args)
        self.guest = Guest(args.runtime, args.timeout)
        self.timeout = args.timeout
        self.trace = CaptureLog()

    def row(self, port):
        return next((row for row in self.guest.call("displays")["displays"]
                     if row["port"] == port), None)

    def component(self, display, name):
        self.launch(display, APP + "/." + name, "lab", name)

    def file(self, name, *command):
        return self.shell("run-as", APP, *(command or ("cat",)), "files/" + name).strip()

    def await_colour(self, engine, expected, *, fresh=False):
        since = time.monotonic() if fresh else 0
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            if live_colour(engine, deadline, since) == expected:
                return time.monotonic_ns()
        raise ValueError(f"Missing live colour {expected.hex()} on port {engine.port}")

    def capture(self, folder, pause=False):
        row = self.row(self.args.port)
        require(row and row["id"] > 0, "Missing secondary source")
        folder.mkdir(exist_ok=True)
        return Capture(self.guest, row, folder, 3_600_000, pause, self.args.stall_seconds)

    def denied(self, **request):
        try:
            self.guest.call("capture.frames", **request)
        except Rejected as error:
            return error.code
        raise ValueError("Unexpected capture grant")

    def begin(self, scene, count=1):
        reply = self.shell("am", "broadcast", "-a", APP + ".RUN", "-p", APP, "--es", "scene", scene,
                           "--ei", "count", str(count), "--ei", "hold", str(self.args.hold))
        require("result=-1" in reply, f"Fixture did not start: {reply}")

    def control(self, folder):
        capture = self.capture(folder)
        self.trace.host("requesting_stream")
        with capture.running():
            self.trace.host("first_frame_received")
            capture.wait(lambda: capture.frames[-1].region == "clear", "clear mirror before palette")
            self.trace.host("mirror_clear")
            self.begin("control")
            self.trace.host("palette_requested")
            try:
                capture.wait(lambda: any(frame.hits == tuple(COLOURS) for frame in capture.frames),
                             "all eight colours together in one frame")
            except TimeoutError as error:
                seen = sorted({hit for frame in capture.frames for hit in frame.hits})
                raise ValueError(f"{error}, saw {seen}") from error
            self.trace.host("palette_detected")
        self.trace.host("stream_stopped")
        # These hits are intentional. Keep them separate from the exposure count.
        return dict(detected=sorted(COLOURS), exposed_frames=0)

    def startup(self, engine, folder):
        self.begin("startup")
        wait_for(lambda: " drawn" in self.file("events"), self.timeout, "Password never drew")
        (folder / "events.txt").write_text(self.file("events") + "\n")
        samples = []
        for number in range(1, self.args.cycles + 1):
            before = self.await_colour(engine, COLOURS["password"])
            capture = self.capture(folder / f"start-{number}")
            with capture.running():
                self.sampling.set()
                during = self.await_colour(engine, COLOURS["password"])
                capture.wait(lambda: capture.frames[-1].image_ns - capture.frames[0].image_ns
                             >= 2 * MARGIN_NS, f"{2 * MARGIN_NS / 1e6:g} ms of startup frames")
                require(not capture.task.done(), "Startup ended before stop")
            row = capture.report() | startup_sample(capture.frames)
            row.update(live_before_host_ns=before, live_during_host_ns=during)
            samples.append(row)
            save(folder / "starts.json", samples)
            print(f"startup {number} first={row['first']} exposed={row['exposed_frames']} "
                  f"gap_ms={row['gap_ms']}", flush=True)
        untested = sum(not row["tested"] for row in samples)
        missing = sum(not row["all_black"] for row in samples)
        return dict(starts=len(samples), **evidence(len(samples), untested, True, missing),
                    first_nonblack=sum(row["first"] != "black" for row in samples),
                    exposed_frames=sum(row["exposed_frames"] for row in samples),
                    valid=coverage_ok(untested, len(samples)) and all(row["all_black"] for row in samples))

    def require_unavailable(self):
        row = self.row(self.args.port)
        code = self.denied(display=row["id"], uniqueID=row["uniqueID"], durationMs=3_600_000)
        require(code == "unavailable", f"Expected unavailable with sharing active, got {code}")

    def display_failure(self, folder):
        # Capture both views before engine_display turns off the port. Do not retain a full dump.
        for name, read in (("server", lambda: self.shell("dumpsys", "display")),
                           ("guest", lambda: self.guest.call("displays")["displays"])):
            with mirror.cleanup(name + " display diagnostics"):
                state = read()
                if name == "server":
                    state = [line.strip() for line in state.splitlines() if line.strip().startswith(
                        ("Logical Displays:", "mDisplayId=", "mPrimaryDisplayDevice=", "mIsEnabled="))]
                save(folder / (name + "-displays.json"), state)

    def overlap_trials(self, engine, folder):
        with engine_connection(self.args.runtime, self.args.other, self.timeout) as other, \
                mirror.engine_display(other, self.guest, on_failure=lambda: self.display_failure(folder)) as display:
            row = self.row(other.port)
            require(row and row["id"] == display and row["uniqueID"], "Missing other display identity")
            self.component(display, "Other")
            share = partial(self.overlap, engine=other, display=display, unique_id=row["uniqueID"])
            return self.sharing(engine, "overlap", folder, share)

    def overlap(self, capture, folder, *, engine, display, unique_id):
        def verify():
            row = self.row(engine.port)
            require(row and (row["id"], row["uniqueID"]) == (display, unique_id),
                    "Other display disappeared or changed identity")
            require(source_state(self.shell("dumpsys", "display"), display, unique_id) == "enabled",
                    "Other display is not enabled")

        verify()
        self.await_colour(engine, COLOURS["other"], fresh=True)

        def active():
            return "overlap-active" in self.shell("run-as", mirror.HELPER, "ls", "files").split()

        self.shell("run-as", mirror.HELPER, "rm", "-f", "files/overlap-active")
        if capture:
            args = dict(capture.request, display=display, uniqueID=unique_id)
            require(self.denied(**args) == "busy", "Concurrent guest capture accepted")
            start = len(capture.frames)
        with ThreadPoolExecutor() as pool:
            task = pool.submit(self.shell, "am", "instrument", "-w", "-r", "--user", "0",
                               "-e", "display", str(display), "-e", "duration", "2000",
                               "-e", "scene", "overlap", mirror.HELPER + "/.Capture")
            if not capture:
                wait_for(active, self.timeout, "Independent mirror never produced a frame")
                self.require_unavailable()
                require(active(), "Independent mirror ended before refusal")
            mirror.results(task.result())
        frames = mirror.read_frames(self.fetch(folder, "frames.csv").decode())
        require(any(centre == COLOURS["other"].hex() for _, _, _, centre, _ in frames),
                "Independent mirror did not capture its control")
        if capture:
            require(any(frames[0][0] <= f.image_ns <= frames[-1][0] for f in capture.frames[start:]),
                    "No guest frame during overlap")
        verify()

    def projection(self, capture, _folder):
        print("Approve sharing the entire disposable screen on display 0.", flush=True)
        self.component(0, "Share")

        def started():
            status = self.file("projection")
            require(status != "denied", "Operator declined screen sharing")
            return status == "active"

        wait_for(started, self.args.consent, "No active MediaProjection")
        try:
            if capture:
                count = len(capture.frames)
                capture.wait(lambda: len(capture.frames) > count, "a guest frame during MediaProjection")
            else:
                self.require_unavailable()
            require(started(), "Projection ended before overlap")
        finally:
            with mirror.cleanup("MediaProjection stop"):
                self.shell("am", "broadcast", "-a", APP + ".STOP", "-p", APP)
                wait_for(lambda: self.file("projection") == "stopped", self.timeout, "Projection did not end")

    def sharing(self, engine, name, folder, share):
        reports = []
        for number in range(1, self.args.repeats + 1):
            trial = folder / f"trial-{number}"
            trial.mkdir()
            print(f"{name} {number} guest first", flush=True)
            capture = self.capture(trial)
            with capture.running():
                capture.wait(lambda: capture.frames[-1].region == "clear", f"clear mirror before {name}")
                self.sampling.set()
                share(capture, trial)
                change = self.transitions(engine, capture, "password", trial, count=1)
                require(not capture.task.done(), "Guest capture ended before stop")
            print(f"{name} {number} share first", flush=True)
            reverse = trial / "share-first"
            reverse.mkdir()
            with self.trace.share_first(self) as refusal:
                share(None, reverse)
            print(f"{name} {number} expected unavailable after={refusal['after']} "
                  f"reason={refusal['reason']}", flush=True)
            reports.append(capture.report() | change | dict(share_first="unavailable", refusal=refusal))
            save(folder / "trials.json", reports)
        untested = sum(r["untested"] for r in reports)
        live = all(r["live_reference"] == "valid" for r in reports)
        missing = sum(r["missing_pixels"] for r in reports)
        return dict(trials=len(reports), **evidence(len(reports), untested, live, missing),
                    exposed_frames=sum(r["exposed_frames"] for r in reports),
                    valid=coverage_ok(untested, len(reports)) and all(r["complete"] for r in reports))

    def transitions(self, engine, capture, kind, folder, count):
        hold = self.args.hold
        capture.wait(lambda: capture.frames[-1].image_ns - capture.frames[0].image_ns >= MARGIN_NS,
                     f"{MARGIN_NS / 1e6:g} ms of frames before {kind}")
        self.begin(kind, count)
        deadline = time.monotonic() + 3600
        live = []
        marker = COLOURS[kind.partition("-")[0]]
        visible = 0
        showing = False
        check_at = time.monotonic() + count * hold * 2 / 1000
        try:
            while time.monotonic() < deadline:
                if capture.task.done():
                    capture.task.result()
                    raise ValueError("Stream ended during transitions")
                if time.monotonic() >= check_at:
                    if self.file("events", "tail", "-n", "1").endswith(" done"):
                        break
                    check_at = time.monotonic() + 1
                colour = live_colour(engine, min(deadline, time.monotonic() + self.timeout))
                live.append((time.monotonic_ns(), colour.hex()))
                if colour == marker and not showing:
                    visible += 1
                    showing = True
                elif colour == GREEN:
                    showing = False
                time.sleep(hold / 8000)
            else:
                raise TimeoutError("Transition journal incomplete")
        finally:
            with mirror.cleanup("live samples"):
                save(folder / "live.json", live)
        journal = self.file("events")
        (folder / "events.txt").write_text(journal + "\n")
        done = int(journal.splitlines()[-1].split()[0])
        capture.wait(lambda: capture.frames[-1].image_ns >= done, f"{kind} frame at or after done_ns={done}")
        rows = analyse(kind, count, journal, capture.frames)
        save(folder / "cycles.json", rows)
        latencies = [r["first_black_ms"] for r in rows if r["first_black_ms"] is not None]
        missing = sum(not (r["expected_after_draw"] and r["cleared"]) for r in rows)
        untested = sum(not row["tested"] for row in rows)
        complete = visible == count and missing == 0
        return dict(cycles=count, live_shows=visible, incomplete=missing,
                    **evidence(count, untested, visible == count, missing),
                    complete=complete,
                    first_black_ms_max=max(latencies, default=None),
                    first_black_ms_median=statistics.median(latencies) if latencies else None,
                    valid=complete and coverage_ok(untested, count))

    def restore_rotation(self, port, row, rotation, original):
        def restored():
            current = self.row(port)
            require(current and (current["id"], current["uniqueID"]) == (row["id"], row["uniqueID"]),
                    "Source changed during rotation")
            return current["rotation"] == row["rotation"]

        # Thaw keeps the last user angle, even on a secondary display without a sensor.
        if original == ["free"]:
            try:
                self.shell(*rotation, "lock", str(row["rotation"] // 90))
                wait_for(restored, self.timeout, "Guest did not restore angle before thaw")
            finally:
                with mirror.cleanup("restore free rotation"):
                    self.shell(*rotation, "free")
        else:
            self.shell(*rotation, *original)
        wait_for(restored, self.timeout, "Guest did not restore rotation")
        require(self.shell(*rotation).split() == original, "Guest did not restore rotation mode")

    def source(self, engine, folder):
        reports = []
        with engine_connection(self.args.runtime, 0, self.timeout) as primary, \
                engine_connection(self.args.runtime, self.args.other, self.timeout) as other, \
                mirror.engine_display(other, self.guest) as other_id:
            for cycle in range(1, self.args.losses + 1):
                # Keep the opposite colours visible while the captured source changes.
                self.component(0, "Primary")
                self.component(other_id, "Other")
                self.await_colour(primary, COLOURS["primary"])
                self.await_colour(other, COLOURS["other"])
                row = self.row(engine.port)
                self.component(row["id"], "Target")
                self.await_colour(engine, GREEN)
                rotation = ("wm", "user-rotation", "-d", str(row["id"]))
                original = self.shell(*rotation).strip().split()
                require(original == ["free"] or (len(original) == 2 and original[0] == "lock"
                        and original[1] in ("0", "1", "2", "3")), "Unknown rotation state")
                try:
                    turn = self.capture(folder / f"rotate-{cycle}")
                    with turn.running():
                        turn.wait(lambda: len(turn.frames) >= 3 and turn.frames[-1].region == "clear",
                                  "three frames ending clear before rotation")
                        self.sampling.set()
                        angle = (row["rotation"] + 90) % 360
                        self.shell(*rotation, "lock", str(angle // 90))
                        wait_for(lambda: self.row(engine.port)["rotation"] == angle, self.timeout,
                                 "Guest did not rotate")
                        turn.wait_end("EOF after rotation")
                finally:
                    with mirror.cleanup("rotation restore"):
                        self.restore_rotation(engine.port, row, rotation, original)
                lost = self.capture(folder / f"remove-{cycle}")
                with lost.running():
                    lost.wait(lambda: len(lost.frames) >= 3 and lost.frames[-1].region == "clear",
                              "three frames ending clear before removal")
                    self.await_colour(primary, COLOURS["primary"])
                    self.await_colour(other, COLOURS["other"])
                    engine.send(f"display {engine.port} off")
                    wait_for(lambda: self.row(engine.port) is None, self.timeout, "Source still attached")
                    engine.send(f"display {engine.port} {mirror.WIDTH} {mirror.HEIGHT} 60")
                    wait_for(lambda: self.row(engine.port), self.timeout, "Source not reattached")
                    lost.wait_end("EOF after removal and reattachment")
                reports += [turn.report(), lost.report()]
                save(folder / "changes.json", reports)
                print(f"source {cycle} rotate/remove exposures="
                      f"{reports[-2]['exposed_frames']}/{reports[-1]['exposed_frames']}", flush=True)
                self.shell("am", "force-stop", APP)
        return dict(changes=len(reports), exposed_frames=sum(r["exposed_frames"] for r in reports),
                    fps=[r["fps"] for r in reports], mb_s=[r["mb_s"] for r in reports])

    def restore_source(self, engine, name, display):
        if name == "disable":
            self.shell("cmd", "display", "enable-display", str(display))
        else:
            engine.send(f"display {engine.port} {mirror.WIDTH} {mirror.HEIGHT} 60")

        def restored():
            row = self.row(engine.port)
            return row and source_state(self.shell("dumpsys", "display"), row["id"], row["uniqueID"]) == "enabled"

        wait_for(restored, self.timeout, "Source not restored")

    def loss(self, engine, primary, name, folder):
        capture = self.capture(folder)
        display = capture.request["display"]
        unique_id = capture.request["uniqueID"]
        expected = "disabled" if name == "disable" else "absent"
        record = dict(display=display, uniqueID=unique_id, natural_eof=False)

        def observed():
            state = source_state(self.shell("dumpsys", "display"), display, unique_id)
            record["observed"] = state
            return state == expected

        try:
            with capture.running():
                capture.wait(lambda: len(capture.frames) >= 3 and capture.frames[-1].region == "clear",
                             f"three frames ending clear before {name}")
                require(source_state(self.shell("dumpsys", "display"), display, unique_id) == "enabled",
                        "Source was not enabled before " + name)
                record["primary_before_ns"] = self.await_colour(primary, COLOURS["primary"], fresh=True)
                require(not capture.task.done(), "Premature EOF before " + name)
                record["command_ns"] = time.monotonic_ns()
                if name == "disable":
                    self.shell("cmd", "display", "disable-display", str(display))
                else:
                    engine.send(f"display {engine.port} off")
                wait_for(observed, self.timeout, f"Display {display} never became {expected}")
                capture.wait_end("EOF after " + name)
                record["natural_eof"] = True
                record["primary_after_ns"] = self.await_colour(primary, COLOURS["primary"], fresh=True)
                require(observed(), "Unexpected source state after EOF")
        finally:
            try:
                with mirror.cleanup("source loss report"):
                    if capture.frames:
                        record.update(capture.report())
                        record["primary_frames"] = record["colours"].get("primary", 0)
                    save(folder / "loss.json", record)
                    if capture.frames:
                        print(f"{folder.name} {name} primary_frames={record['primary_frames']} "
                              f"exposed_frames={record['exposed_frames']}", flush=True)
            finally:
                if "command_ns" in record:
                    with mirror.cleanup("source restore"):
                        self.restore_source(engine, name, display)
        return record

    def fallback(self, engine, name, folder):
        reports = []
        with engine_connection(self.args.runtime, 0, self.timeout) as primary:
            self.component(0, "Primary")
            for number in range(1, self.args.losses + 1):
                if number > 1:
                    self.component(self.row(engine.port)["id"], "Target")
                self.await_colour(engine, GREEN, fresh=True)
                reports.append(self.loss(engine, primary, name, folder / f"trial-{number}"))
        return dict(trials=len(reports), primary_frames=sum(r["primary_frames"] for r in reports),
                    exposed_frames=sum(r["exposed_frames"] for r in reports))

    def peek(self, expected):
        output = self.shell("am", "instrument", "-w", "-r", "--user", "0", "-e", "scene", "peek",
                            "-e", "label", expected, "-e", "timeout", str(int(self.timeout * 1000)),
                            mirror.HELPER + "/.Capture")
        require(mirror.results(output).get("label") == expected, "Missing " + expected + " shade label")

    def pause_reader(self, capture, lock):
        capture.wait(capture.paused.is_set, "reader pause 4096 bytes into frame four")
        if lock:
            self.shell("input", "keyevent", "KEYCODE_SLEEP")
        else:
            time.sleep(self.args.stall_seconds)
            if self.args.stall_seconds < 5:
                capture.resume.set()
                capture.wait(lambda: len(capture.frames) >= 6, "frame six after short stall")
                require(not capture.task.done(), "Short stall ended the stream")
                return
        # An invalid identity probes the lease without creating a new mirror.
        probe = dict(capture.request, uniqueID="wrong-display")

        def released():
            code = self.denied(**probe)
            return code if code != "busy" else None

        code = wait_for(released, self.timeout, "Guest retained capture after lock or stall")
        require(code == ("locked" if lock else "refused"), f"Unexpected denial {code}")
        capture.resume.set()
        capture.wait_end("EOF after lock" if lock else "EOF after reader stall")
        require(capture.partial and capture.partial.startswith("pixels "),
                "No mid-frame EOF observed. Transport may have buffered the whole frame")
        if lock:
            require(len(capture.frames) == 3,
                    "Frame four completed despite the pause. Mid-frame lock is unverified")

    def check(self, name, engine, folder):
        if name == "startup":
            return self.startup(engine, folder)
        if name == "overlap":
            return self.overlap_trials(engine, folder)
        if name == "projection":
            return self.sharing(engine, name, folder, self.projection)
        if name == "source":
            return self.source(engine, folder)
        if name == "stale":
            old = self.capture(folder / "previous")
            with old.running():
                pass
            require(not any(f.hits for f in old.frames), "Exposure in the previous session")
        if name == "toast":
            print("Watch both displays for a sensitive content toast now.", flush=True)
        if name == "shade":
            self.post_shade()
            self.shell("cmd", "statusbar", "expand-notifications")
            self.peek("private")
            self.shell("cmd", "statusbar", "collapse")
        extra = {}
        capture = self.capture(folder, name in ("stall", "lock"))
        with capture.running():
            capture.wait(lambda: any(f.region == "clear" for f in capture.frames), f"clear mirror before {name}")
            self.sampling.set()
            if name == "stream":
                end = time.monotonic() + self.args.seconds
                while time.monotonic() < end:
                    require(not capture.task.done(), "Premature EOF during throughput check")
                    time.sleep(0.05)
                extra["valid"] = all(f.region == "clear" for f in capture.frames)
            elif name in FIELDS:
                extra = self.transitions(engine, capture, name, folder, self.args.cycles)
            elif name in ("stall", "lock"):
                self.pause_reader(capture, name == "lock")
                if name == "stall":
                    extra["stall_seconds"] = self.args.stall_seconds
            elif name == "stale":
                old.stop()
                before = len(capture.frames)
                capture.wait(lambda: len(capture.frames) > before + 2, "three frames after stale stop")
                require(old.token != capture.token, "Reused session token")
            elif name == "shade":
                self.shell("cmd", "statusbar", "expand-notifications")
                self.peek("public")
            elif name == "toast":
                extra["toast"] = input("Sensitive content toast at start? [yes/no/unknown] ").strip()
                if extra["toast"] not in ("yes", "no"):
                    raise mirror.NotTestable("Toast was not observed reliably")
            elif name == "video":
                extra = self.video(capture, engine)
            if name not in ("stall", "lock"):
                capture.wait(lambda: len(capture.frames) >= 3, f"three complete {name} frames before stop")
                require(not capture.task.done(), "Capture ended before stop")
        if name == "shade":
            self.peek("private")
        return capture.report(name) | extra

    def video(self, capture, engine):
        print(f"Play the approved protected test clip on display {capture.request['display']}. "
              "Keep bright controls visible on both sides of the video.", flush=True)
        if input("Secure decoder and protected output confirmed? [yes/skip] ").strip() != "yes":
            raise mirror.NotTestable("No confirmed protected video source")
        start = len(capture.frames)
        samples = []
        end = time.monotonic() + 3
        while time.monotonic() < end:
            samples.append(live_colour(engine, end + self.timeout))
        frames = capture.frames[start:]
        require(len(set(samples)) > 1 and GREEN not in samples and len(frames) > 1,
                "Need moving live video and corresponding mirror frames")
        return dict(video_frames=len(frames), valid=all(f.region in ("video", "black") for f in frames))

    def measure(self, name, engine, folder):
        if name == "control":
            return self.control(folder)
        if name == "web-client":
            self.begin(name)

            def read():
                result = json.loads(self.file("web-client.json"))
                save(folder / "web-client.json", result)
                return result if result["stage"] == "done" else None

            try:
                result = wait_for(read, self.timeout + self.args.hold / 1000, "No fullscreen round trip")
            except TimeoutError:
                result = json.loads((folder / "web-client.json").read_text())
                result["client"] = "unknown"
            require(result["client"] in ("present", "absent", "unknown"), "Unexpected WebView diagnostic")
            return dict(result, frames=0, exposed_frames=0)
        # A missing source cannot host the performance sampler's text connection.
        if name in ("unplug", "disable"):
            return self.fallback(engine, name, folder)
        with performance(self, folder) as samples:
            result = self.check(name, engine, folder)
        editor = [s["commit_ms"] for s in samples if s["editor"]]
        idle = [s["commit_ms"] for s in samples if not s["editor"]]
        result.update(pss_kib_max=max(s["pss_kib"] for s in samples),
                      commit_ms_max=max(editor, default=None),
                      idle_ms_max=max(idle, default=None), editor_samples=len(editor))
        return result

    def run(self):
        require(self.shell("getprop", "ro.debuggable").strip() == "1"
                and self.shell("am", "get-current-user").strip() == "0", "Use a userdebug guest, user 0")
        require(self.row(0), "No primary engine display")
        require(self.shell("settings", "get", "global", SWITCH).strip() == "null",
                "Clear the previous lab switch before starting")
        self.args.output.mkdir(mode=0o700)
        failed = skipped = False
        try:
            self.shell("settings", "put", "global", SWITCH, "1")
            require(self.shell("settings", "get", "global", SWITCH).strip() == "1",
                    "Could not set lab switch")
            require(self.denied(display=0, uniqueID=self.row(0)["uniqueID"], durationMs=1000)
                    == "refused", "Display 0 was not refused")
            diagnose = self.args.cases == ["diagnose"]
            for name in (["control"] if diagnose else ["control", *self.args.cases]):
                folder = self.args.output / name
                folder.mkdir()
                self.trace = CaptureLog()
                try:
                    with self.trace.collect(self, folder), \
                            engine_connection(self.args.runtime, self.args.port, self.timeout) as engine, \
                            mirror.engine_display(engine, self.guest) as display:
                        self.trace.host("display_open")
                        self.component(display, "Target")
                        self.trace.host("target_launched")
                        self.await_colour(engine, GREEN)
                        self.trace.host("live_green")
                        result = self.measure(name, engine, folder)
                    if diagnose:
                        require(self.trace.complete(), "Incomplete startup trace. Check logcat and both debug builds")
                    status = verdict(name, result)
                    save_summary(name, folder, result, status)
                    print(status, name, json.dumps(result), flush=True)
                    if status == "FAIL" or diagnose:
                        print(self.trace.summary(), flush=True)
                    failed |= status == "FAIL"
                    skipped |= status in ("OBSERVATION", "INCONCLUSIVE")
                except mirror.NotTestable as error:
                    result = interrupted(name, folder, error)
                    status = "FAIL" if result["exposed_frames"] else "SKIP"
                    save_summary(name, folder, result, status)
                    print(status, name, json.dumps(result), flush=True)
                    failed |= status == "FAIL"
                    skipped |= status == "SKIP"
                except (OSError, Rejected, ValueError, KeyError, subprocess.SubprocessError,
                        mirror.Unavailable) as error:
                    print("FAIL", name, error, self.trace.summary(), flush=True)
                    with mirror.cleanup("partial evidence"):
                        result = interrupted(name, folder, error)
                        save_summary(name, folder, result, "FAIL")
                        print("Partial evidence", name, json.dumps(result), flush=True)
                    failed = True
                finally:
                    if name == "shade":
                        with mirror.cleanup("shade collapse"):
                            self.shell("cmd", "statusbar", "collapse")
                    packages = (APP,) if name == "control" else (APP, mirror.HELPER, mirror.SENSITIVE)
                    for package in packages:
                        with mirror.cleanup(f"force-stop {package}"):
                            self.shell("am", "force-stop", "--user", "0", package)
                if name == "control" and (failed or skipped):
                    return 1
        finally:
            with mirror.cleanup("emulatte_lab_capture removal and verification"):
                self.shell("settings", "delete", "global", SWITCH)
                require(self.shell("settings", "get", "global", SWITCH).strip() == "null",
                        "Remove emulatte_lab_capture manually")
        return 1 if failed else 2 if skipped else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("--adb", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cases", nargs="+", choices=["diagnose", *CASES], default=[*FIELDS, "startup"])
    parser.add_argument("--port", type=int, choices=range(1, 16), default=1)
    parser.add_argument("--other", type=int, choices=range(1, 16), default=2)
    parser.add_argument("--cycles", type=int, default=200)
    parser.add_argument("--repeats", type=int, default=20, help="pairs of sharing orders per case")
    parser.add_argument("--losses", type=int, default=50)
    parser.add_argument("--hold", type=int, default=400, help="milliseconds each on and off")
    parser.add_argument("--seconds", type=float, default=10, help="duration of the stream case")
    parser.add_argument("--stall-seconds", type=float, default=6, help="pause in the stall case")
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--consent", type=float, default=60, help="seconds for projection consent")
    args = parser.parse_args()
    if (min(args.seconds, args.stall_seconds, args.timeout, args.consent, args.cycles,
            args.repeats, args.losses, args.hold) <= 0
            or args.port == args.other or len(set(args.cases)) != len(args.cases)):
        parser.error("Use positive timings and counts, different ports and distinct cases")
    if "diagnose" in args.cases and len(args.cases) != 1:
        parser.error("Run diagnose alone")
    if "lock" in args.cases and args.cases[-1] != "lock":
        parser.error("Run lock last. Unlock manually afterwards")
    # The existing helper's instrumentation timeout includes the duration of mirror A.
    args.duration = 2000
    try:
        lab = Lab(args)
        with diagnosis_deadline() if args.cases == ["diagnose"] else nullcontext():
            return lab.run()
    except DiagnosisTimeout as error:
        print("FAIL diagnose", error, lab.trace.summary(), file=sys.stderr)
        return 1
    except (OSError, Rejected, ValueError, KeyError, subprocess.SubprocessError, mirror.Unavailable) as error:
        print(f"Lab unavailable: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
