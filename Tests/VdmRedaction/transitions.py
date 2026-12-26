"""Exercise the capture guest draft on an isolated, disposable Android 17 development VM."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import json
from pathlib import Path
import statistics
import subprocess
import sys
import time

import mirror
from capture_stream import Capture, performance
from protocol import Engine, Guest, Rejected, require
from transition_report import COLOURS, GREEN, SCENES, analyse

APP = "org.local.emulatte.transitions"
SWITCH = "emulatte_lab_capture"
CASES = ["stream", *SCENES, "overlap", "projection", "source", "stale", "stall", "lock", "shade", "toast", "video"]


def save(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def wait_for(fn, timeout, reason):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = fn()
        if value:
            return value
        time.sleep(0.05)
    raise TimeoutError(reason)


def live_colour(engine, deadline):
    while time.monotonic() < deadline:
        _, event = engine.event(deadline)
        if event[0] == "frame" and engine.ring:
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

    def row(self, port):
        return next((row for row in self.guest.call("displays")["displays"]
                     if row["port"] == port), None)

    def component(self, display, name):
        self.launch(display, APP + "/." + name, "lab", name)

    def file(self, name, *command):
        return self.shell("run-as", APP, *(command or ("cat",)), "files/" + name).strip()

    def await_colour(self, engine, expected):
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            if live_colour(engine, deadline) == expected:
                return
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

    def overlap(self, capture, folder):
        # B starts first. A is an independent lab mirror, not a second guest session.
        with closing(Engine(self.args.runtime, self.args.other, self.timeout)) as engine, \
                mirror.engine_display(engine, self.guest) as display:
            self.component(display, "Other")
            self.await_colour(engine, COLOURS["other"])
            args = dict(capture.request, display=display, uniqueID=self.row(engine.port)["uniqueID"])
            require(self.denied(**args) == "busy", "Concurrent guest capture accepted")
            start = len(capture.frames)
            output = self.shell("am", "instrument", "-w", "-r", "--user", "0",
                                "-e", "display", str(display), "-e", "duration", "2000",
                                mirror.HELPER + "/.Capture")
            mirror.results(output)
            data = self.fetch(folder, "frames.csv").decode()
            frames = mirror.read_frames(data)
            require(any(centre == COLOURS["other"].hex() for _, _, _, centre, _ in frames),
                    "A did not capture its control")
            require(any(frames[0][0] <= f.image_ns <= frames[-1][0] for f in capture.frames[start:]),
                    "No B frame while A was active")

    def projection(self, capture):
        print("Approve sharing the entire disposable screen on display 0.", flush=True)
        self.component(0, "Share")

        def started():
            status = self.file("projection")
            require(status != "denied", "Operator declined screen sharing")
            return status == "active"

        wait_for(started, self.args.consent, "No active MediaProjection")
        count = len(capture.frames)
        capture.wait(lambda: len(capture.frames) > count)
        require(self.file("projection") == "active", "Projection ended before overlap")
        self.shell("am", "broadcast", "-a", APP + ".STOP", "-p", APP)
        wait_for(lambda: self.file("projection") == "stopped", self.timeout, "Projection did not end")

    def transitions(self, engine, capture, scene, folder):
        if scene == "overlap":
            self.overlap(capture, folder)
        elif scene == "projection":
            self.projection(capture)
        kind = scene if scene in SCENES else "password"
        count = self.args.cycles if scene in SCENES else 1
        hold = self.args.hold
        reply = self.shell("am", "broadcast", "-a", APP + ".RUN", "-p", APP, "--es", "scene", kind,
                           "--ei", "count", str(count), "--ei", "hold", str(hold))
        require("result=-1" in reply, f"Fixture did not start: {reply}")
        deadline = time.monotonic() + 3600
        live = []
        last = None
        check_at = time.monotonic() + count * hold * 2 / 1000
        while time.monotonic() < deadline:
            if capture.task.done():
                capture.task.result()
                raise ValueError("Stream ended during transitions")
            if time.monotonic() >= check_at:
                if self.file("events", "tail", "-n", "1").endswith(" done"):
                    break
                check_at = time.monotonic() + 1
            colour = live_colour(engine, min(deadline, time.monotonic() + self.timeout))
            if colour in (COLOURS[kind], GREEN) and colour != last:
                live.append((time.monotonic_ns(), colour.hex()))
                last = colour
            time.sleep(hold / 8000)
        else:
            raise TimeoutError("Transition journal incomplete")
        journal = self.file("events")
        (folder / "events.txt").write_text(journal + "\n")
        save(folder / "live.json", live)
        done = int(journal.splitlines()[-1].split()[0])
        capture.wait(lambda: capture.frames[-1].image_ns >= done)
        rows = analyse(kind, count, journal, capture.frames)
        save(folder / "cycles.json", rows)
        latencies = [r["first_black_ms"] for r in rows if r["first_black_ms"] is not None]
        visible = sum(value == COLOURS[kind].hex() for _, value in live)
        missing = sum(not (r["redacted_after_draw"] and r["cleared"]) for r in rows)
        return dict(cycles=count, live_shows=visible, incomplete=missing,
                    first_black_ms_max=max(latencies, default=None),
                    first_black_ms_median=statistics.median(latencies) if latencies else None,
                    valid=visible == count and missing == 0)

    def source(self, engine, folder):
        reports = []
        with closing(Engine(self.args.runtime, 0, self.timeout)) as primary, \
                closing(Engine(self.args.runtime, self.args.other, self.timeout)) as other, \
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
                require(original and original[0] in ("free", "lock"), "Unknown rotation state")
                try:
                    turn = self.capture(folder / f"rotate-{cycle}")
                    with turn.running():
                        turn.wait(lambda: len(turn.frames) >= 3 and turn.frames[-1].region == "clear")
                        self.sampling.set()
                        angle = (row["rotation"] + 90) % 360
                        self.shell(*rotation, "lock", str(angle // 90))
                        wait_for(lambda: self.row(engine.port)["rotation"] == angle, self.timeout,
                                 "Guest did not rotate")
                        turn.task.result(timeout=self.timeout)
                finally:
                    self.shell(*rotation, *original)
                wait_for(lambda: self.row(engine.port)["rotation"] == row["rotation"], self.timeout,
                         "Guest did not restore rotation")
                lost = self.capture(folder / f"remove-{cycle}")
                with lost.running():
                    lost.wait(lambda: len(lost.frames) >= 3 and lost.frames[-1].region == "clear")
                    self.await_colour(primary, COLOURS["primary"])
                    self.await_colour(other, COLOURS["other"])
                    engine.send(f"display {engine.port} off")
                    wait_for(lambda: self.row(engine.port) is None, self.timeout, "Source still attached")
                    engine.send(f"display {engine.port} {mirror.WIDTH} {mirror.HEIGHT} 60")
                    wait_for(lambda: self.row(engine.port), self.timeout, "Source not reattached")
                    lost.task.result(timeout=self.timeout)
                reports += [turn.report(), lost.report()]
                save(folder / "changes.json", reports)
                print(f"source {cycle} rotate/remove exposures="
                      f"{reports[-2]['exposed_frames']}/{reports[-1]['exposed_frames']}", flush=True)
                self.shell("am", "force-stop", APP)
        return dict(changes=len(reports), exposed_frames=sum(r["exposed_frames"] for r in reports),
                    fps=[r["fps"] for r in reports], mb_s=[r["mb_s"] for r in reports])

    def peek(self, expected):
        output = self.shell("am", "instrument", "-w", "-r", "--user", "0", "-e", "scene", "peek",
                            "-e", "label", expected, "-e", "timeout", str(int(self.timeout * 1000)),
                            mirror.HELPER + "/.Capture")
        require(mirror.results(output).get("label") == expected, "Missing " + expected + " shade label")

    def pause_reader(self, capture, lock):
        capture.wait(capture.paused.is_set)
        if lock:
            self.shell("input", "keyevent", "KEYCODE_SLEEP")
        else:
            time.sleep(self.args.stall_seconds)
            if self.args.stall_seconds < 5:
                capture.resume.set()
                capture.wait(lambda: len(capture.frames) >= 6)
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
        capture.task.result(timeout=self.timeout)
        require(capture.partial and capture.partial.startswith("pixels "),
                "No mid-frame EOF observed. Transport may have buffered the whole frame")
        if lock:
            require(len(capture.frames) == 3,
                    "Frame four completed despite the pause. Mid-frame lock is unverified")

    def check(self, name, engine, folder):
        if name == "source":
            return self.source(engine, folder)
        if name == "stale":
            old = self.capture(folder / "previous")
            with old.running():
                pass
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
            capture.wait(lambda: any(f.region == "clear" for f in capture.frames))
            self.sampling.set()
            if name == "stream":
                end = time.monotonic() + self.args.seconds
                while time.monotonic() < end:
                    require(not capture.task.done(), "Premature EOF during throughput check")
                    time.sleep(0.05)
                extra["valid"] = all(f.region == "clear" for f in capture.frames)
            elif name in SCENES or name in ("overlap", "projection"):
                extra = self.transitions(engine, capture, name, folder)
            elif name in ("stall", "lock"):
                self.pause_reader(capture, name == "lock")
                if name == "stall":
                    extra["stall_seconds"] = self.args.stall_seconds
            elif name == "stale":
                old.stop()
                before = len(capture.frames)
                capture.wait(lambda: len(capture.frames) > before + 2)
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
                capture.wait(lambda: len(capture.frames) >= 3)
                require(not capture.task.done(), "Capture ended before stop")
        if name == "shade":
            self.peek("private")
        return capture.report() | extra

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
            for name in self.args.cases:
                folder = self.args.output / name
                folder.mkdir()
                try:
                    with closing(Engine(self.args.runtime, self.args.port, self.timeout)) as engine, \
                            mirror.engine_display(engine, self.guest) as display:
                        self.component(display, "Target")
                        self.await_colour(engine, GREEN)
                        with performance(self, folder) as samples:
                            result = self.check(name, engine, folder)
                        editor = [s["commit_ms"] for s in samples if s["editor"]]
                        idle = [s["commit_ms"] for s in samples if not s["editor"]]
                        result.update(pss_kib_max=max(s["pss_kib"] for s in samples),
                                      commit_ms_max=max(editor, default=None),
                                      idle_ms_max=max(idle, default=None), editor_samples=len(editor))
                        save(folder / "summary.json", result)
                        passed = result.get("valid", True) and not result["exposed_frames"]
                        print("PASS" if passed else "FAIL", name, json.dumps(result), flush=True)
                        failed |= not passed
                except mirror.NotTestable as error:
                    print("SKIP", name, error, flush=True)
                    skipped = True
                except (OSError, Rejected, ValueError, KeyError, subprocess.SubprocessError,
                        mirror.Unavailable) as error:
                    print("FAIL", name, error, flush=True)
                    failed = True
                finally:
                    if name == "shade":
                        self.shell("cmd", "statusbar", "collapse")
                    for package in (APP, mirror.HELPER, mirror.SENSITIVE):
                        self.shell("am", "force-stop", "--user", "0", package)
        finally:
            self.shell("settings", "delete", "global", SWITCH)
            require(self.shell("settings", "get", "global", SWITCH).strip() == "null",
                    "Remove emulatte_lab_capture manually")
        return 1 if failed else 2 if skipped else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("--adb", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cases", nargs="+", choices=CASES, default=list(SCENES))
    parser.add_argument("--port", type=int, choices=range(1, 16), default=1)
    parser.add_argument("--other", type=int, choices=range(1, 16), default=2)
    parser.add_argument("--cycles", type=int, default=200)
    parser.add_argument("--losses", type=int, default=50)
    parser.add_argument("--hold", type=int, default=400, help="milliseconds each on and off")
    parser.add_argument("--seconds", type=float, default=10, help="duration of the stream case")
    parser.add_argument("--stall-seconds", type=float, default=6, help="pause in the stall case")
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--consent", type=float, default=60, help="seconds for projection consent")
    args = parser.parse_args()
    if (min(args.seconds, args.stall_seconds, args.timeout, args.consent, args.cycles, args.losses, args.hold) <= 0
            or args.port == args.other or len(set(args.cases)) != len(args.cases)):
        parser.error("Use positive timings and counts, different ports and distinct cases")
    if "lock" in args.cases and args.cases[-1] != "lock":
        parser.error("Run lock last. Unlock manually afterwards")
    # The existing helper's instrumentation timeout includes the duration of mirror A.
    args.duration = 2000
    try:
        return Lab(args).run()
    except (OSError, Rejected, ValueError, KeyError, subprocess.SubprocessError, mirror.Unavailable) as error:
        print(f"Lab unavailable: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
