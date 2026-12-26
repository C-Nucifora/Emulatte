"""Compare a development engine display with Android's non-secure mirror."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import csv
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Acceptance"))
from frames import Unavailable
from protocol import Engine, Guest, Rejected, require

HELPER = "org.local.emulatte.mirror"
COLOURS = "org.local.emulatte.redaction"
SENSITIVE = "org.local.emulatte.sensitive"
SMS = "android.app.role.SMS"
WIDTH, HEIGHT = 720, 1280
BLACK = "000000"
SCENES = {
    "control": ("00ff00", "0000ff"),
    "window": ("00ff00", "ff0000"),
    "child": ("00ffff", "ff00ff"),
    "password": ("00ff00", "ffff00"),
    "otp": ("00ff00", "ffff00"),
}


class NotTestable(Exception):
    """The image cannot exercise the requested classification."""


@contextmanager
def cleanup(action):
    """In a finally block, report secondary errors without replacing the original failure."""
    primary = sys.exc_info()[1]
    try:
        yield
    except Exception as error:
        if primary is None:
            raise
        if error is not primary:
            print(f"Also failed during {action}: {type(error).__name__}: {error}", file=sys.stderr, flush=True)


def results(output):
    fields = dict(re.findall(r"(?m)^INSTRUMENTATION_RESULT: (\w+)=(.*)$", output))
    require(fields.get("mirror") == "complete" and "INSTRUMENTATION_CODE: -1" in output,
            output or "No instrumentation result")
    return fields


def notification(dump):
    """Read only the active record for our user, package, ID and null tag."""
    active = re.search(r"(?m)^  Notification List:\s*?\n((?:    .*\n)*)", dump + "\n")
    if not active:
        return "absent"
    for record in re.split(r"(?m)^    NotificationRecord\(", active[1])[1:]:
        if f" pkg={SENSITIVE} user=UserHandle{{0}} id=37 tag=null " in record.partition("\n")[0]:
            match = re.search(r"(?m)^      mSensitiveContent=(true|false)$", record)
            return match[1] if match else "unknown"
    return "absent"


@contextmanager
def sms_role(shell):
    def role(operation, *package):
        return shell("cmd", "role", operation, "--user", "0", SMS, *package).strip()

    old = role("get-role-holders")
    require(not old or re.fullmatch(r"[\w.]+", old), f"Unexpected SMS holder {old!r}")
    require(old != SENSITIVE, "Restore the original SMS app before testing")
    print(f"Original SMS holder {old or '(none)'}", flush=True)
    try:
        role("add-role-holder", SENSITIVE)
        holder = role("get-role-holders")
        if not holder:
            raise NotTestable("Android left the SMS role empty after assignment")
        require(holder == SENSITIVE, "SMS role refused")
        yield
    finally:
        if role("get-role-holders") == SENSITIVE:
            if old:
                role("add-role-holder", old)
            else:
                role("remove-role-holder", SENSITIVE)
        require(role("get-role-holders") == old, f"SMS role restoration failed, expected {old!r}")


def read_frames(text, *, shade=False):
    rows = csv.reader(text.splitlines())
    require(next(rows, []) == ["start_ns", "created_ns", "width", "height"], "Bad mirror metadata")
    metadata = next(rows, [])
    require(len(metadata) == 4, "Missing mirror metadata")
    start, created, width, height = map(int, metadata)
    require(start <= created and width > 0 and height > 0
            and (shade or (width, height) == (WIDTH, HEIGHT)), "Unexpected mirror size or clock")
    columns = ["label"] if shade else ["left", "centre", "right"]
    require(next(rows, []) == ["index", "image_ns", "acquired_ns", *columns], "Bad frame header")
    frames = []
    previous = created
    for index, image, acquired, *values in rows:
        require(int(index) == len(frames) and int(acquired) >= previous, "Missing or reordered frames")
        previous = int(acquired)
        require(len(values) == len(columns), "Wrong number of measurements")
        if shade:
            require(values[0] in ("private", "public", "both", "unknown"), "Bad shade label")
        else:
            require(all(re.fullmatch(r"[0-9a-f]{6}|mixed", c) for c in values),
                    "Invalid RGB measurement")
        frames.append((int(image), (previous - start) / 1e6, *values))
    require(frames, "No mirror frames")
    return frames


def analyse_shade(fields, frames):
    live = [fields.get(stage, "missing") for stage in ("before", "during", "after")]
    labels = [row[2] for row in frames]
    summary = (f"shade live={'/'.join(live)} mirror={','.join(dict.fromkeys(labels))}"
               f" frames={len(frames)} private_frames={sum(x in ('private', 'both') for x in labels)}")
    if "public" not in labels:
        return False, summary + " before_public=never"
    first = labels.index("public")
    later = sum(label != "public" for label in labels[first:])
    summary += f" before_public={first} acquired_ms={frames[first][1]:.3f} later_bad={later}"
    return live == ["private", "public", "private"] and first == later == 0, summary


def analyse(scene, frames):
    outside, live = SCENES[scene]
    expected = live if scene == "control" else BLACK
    valid = [left == right == outside and centre == expected
             for _, _, left, centre, right in frames]
    regions = list(dict.fromkeys("/".join(row[2:]) for row in frames))
    summary = f"mirror={','.join(regions)} frames={len(frames)}"
    if scene != "control":
        if any(valid):
            first = valid.index(True)
            summary += (f" before_black={first} acquired_ms={frames[first][1]:.3f}"
                        f" later_bad={valid[first:].count(False)}")
        else:
            summary += " before_black=never"
    return all(valid), summary


def live_regions(rgb, width, height, scene):
    def region(left, right):
        x = width * left // 16
        size = width * right // 16 - x
        rows = [rgb[3 * (y * width + x):3 * (y * width + x + size)]
                for y in range(height * 3 // 8, height * 5 // 8)]
        colour = rows[0][:3]
        if all(row == colour * size for row in rows):
            return colour.hex()
        if scene == "password" and left == 5:
            # The field crosses the centre. Require yellow around the dark password dots.
            mid = b"".join(rows[len(rows) * 3 // 8:len(rows) * 5 // 8])
            yellow = bytes.fromhex("ffff00") * size
            if rows[0] == rows[-1] == yellow and any(
                    max(r, g, b) < 64 for r, g, b in zip(mid[::3], mid[1::3], mid[2::3])):
                return "ffff00+field"
        return "mixed"

    return "/".join((region(2, 3), region(5, 11), region(13, 14)))


def live(engine, scene, since, deadline):
    last = "no fresh engine frame"
    outside, centre = SCENES[scene]
    if scene == "password":
        centre += "+field"
    expected = f"{outside}/{centre}/{outside}"
    while time.monotonic() < deadline:
        try:
            when, event = engine.event(deadline)
        except TimeoutError:
            break
        if when < since or event[0] != "frame" or not engine.ring:
            continue
        layout = engine.layout
        require((layout.width, layout.height) == (WIDTH, HEIGHT), "Unexpected live display size")
        pixels = engine.ring.snapshot(int(event[2]), exact=True)
        if pixels is None:
            continue
        last = live_regions(pixels, WIDTH, HEIGHT, scene)
        if last == expected:
            return last
    raise ValueError(f"live={last} expected={expected}")


@contextmanager
def engine_display(engine, guest, *, on_failure=None):
    def attached():
        return [d for d in guest.call("displays")["displays"] if d["port"] == engine.port]

    opened = False
    try:
        require(not attached(), f"Port {engine.port} is in use")
        engine.send(f"display {engine.port} {WIDTH} {HEIGHT} 60")
        opened = True
        deadline = time.monotonic() + engine.timeout
        while time.monotonic() < deadline:
            rows = attached()
            if len(rows) == 1 and rows[0]["id"] > 0:
                yield rows[0]["id"]
                return
            time.sleep(0.1)
        raise TimeoutError("Guest did not report the engine display")
    except Exception:
        if on_failure:
            with cleanup("display diagnostics"):
                on_failure()
        raise
    finally:
        if opened:
            with cleanup(f"display {engine.port} release"):
                engine.send(f"display {engine.port} off")


class Lab:
    def __init__(self, args):
        self.args = args
        self.adb = ["adb", "-s", args.adb]

    def shell(self, *args):
        command = [*self.adb, "shell", *args]
        timeout = self.args.timeout
        if args[:2] == ("am", "instrument"):
            timeout += self.args.duration / 1000
            if "shade" in args:
                # The helper waits for SystemUI before creation, during the mirror and after release.
                timeout += 3 * self.args.timeout
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
        require(not result.returncode, f"{args} failed {result.stdout} {result.stderr}")
        return result.stdout

    def fetch(self, folder, name):
        data = subprocess.check_output([*self.adb, "exec-out", "run-as", HELPER, "cat", "files/" + name],
                                       timeout=self.args.timeout)
        if name.endswith(".png"):
            require(data.startswith(b"\x89PNG\r\n\x1a\n") and data.endswith(b"IEND\xaeB`\x82"),
                    f"Missing or truncated {name}")
        (folder / name).write_bytes(data)
        return data

    def launch(self, display, component, key, scene):
        reply = self.shell("am", "start", "-W", "--user", "0", "--display", str(display),
                           "-n", component, "--es", key, scene)
        require("Status: ok" in reply, f"Launch failed {reply}")

    def sms_default(self):
        output = self.shell("am", "instrument", "-w", "-r", "--user", "0",
                            "-e", "scene", "sms", HELPER + "/.Capture")
        fields = results(output)
        require(fields.get("roleAvailable") in ("true", "false") and fields.get("sms"),
                "Missing Telephony result")
        if fields["roleAvailable"] == "false":
            raise NotTestable("the SMS role is unavailable for user 0")
        return fields["sms"]

    def otp(self, engine, display):
        self.sms_default()  # Avoid trying to grant an unavailable role.
        with sms_role(self.shell):
            default = self.sms_default()
            if default != SENSITIVE:
                raise NotTestable(f"role holder is the fixture but Telephony returned {default} "
                                  "to a separate UID, so no code was posted")
            return self.measure(engine, display, "otp")

    def post_shade(self):
        # The OTP check just returned the SMS role, which carries POST_NOTIFICATIONS.
        # Stop any previous instance so a retained ID 38 cannot satisfy the check.
        self.shell("am", "force-stop", "--user", "0", SENSITIVE)
        package = self.shell("dumpsys", "package", SENSITIVE)
        grant = re.search(r"android.permission.POST_NOTIFICATIONS: granted=(true|false)", package)
        print(f"shade POST_NOTIFICATIONS before grant={grant[1] if grant else 'unknown'}", flush=True)
        self.shell("pm", "grant", "--user", "0", SENSITIVE, "android.permission.POST_NOTIFICATIONS")
        self.launch(0, SENSITIVE + "/.Panel", "scene", "shade")
        reply = self.shell("am", "broadcast", "--user", "0", "-a", SENSITIVE + ".SHADE", "-p", SENSITIVE)
        require('result=-1, data="queued"' in reply,
                f"Notification 38 was not queued. Check the Sensitive APK and grants. {reply.strip()}")
        deadline = time.monotonic() + self.args.timeout
        while time.monotonic() < deadline:
            keys = self.shell("cmd", "notification", "list")
            if any(key.startswith(f"0|{SENSITIVE}|38|null|") for key in keys.splitlines()):
                print("shade notification 38 active", flush=True)
                return
            time.sleep(0.1)
        ops = self.shell("cmd", "appops", "get", "--user", "0", SENSITIVE, "POST_NOTIFICATION")
        raise ValueError("Notification 38 queued but absent from Android's active keys. "
                         f"Check notification service rejection or SystemUI inflation. {ops.strip()}")

    def shade(self):
        folder = self.args.output / "shade"
        folder.mkdir()
        try:
            self.post_shade()
            self.shell("cmd", "statusbar", "expand-notifications")
            output = self.shell("am", "instrument", "-w", "-r", "--user", "0",
                                "-e", "scene", "shade", "-e", "display", "0",
                                "-e", "timeout", str(int(self.args.timeout * 1000)),
                                "-e", "duration", str(self.args.duration), HELPER + "/.Capture")
            fields = results(output)
            frames = read_frames(self.fetch(folder, "frames.csv").decode(), shade=True)
            good, summary = analyse_shade(fields, frames)
            print(summary, flush=True)
            for name in ("first.png", "last.png"):
                self.fetch(folder, name)
            return good
        finally:
            self.shell("cmd", "statusbar", "collapse")

    def measure(self, engine, display, scene):
        folder = self.args.output / scene
        folder.mkdir()
        sensitive = scene in ("password", "otp")
        self.launch(display, COLOURS + "/.Main", "mirror", "backdrop" if sensitive else scene)
        if sensitive:
            self.launch(display, SENSITIVE + "/.Panel", "scene", scene)
        before = None
        if scene == "otp":
            deadline = time.monotonic() + self.args.timeout
            while True:
                before = notification(self.shell("dumpsys", "notification", "--package", SENSITIVE))
                if before == "true" or time.monotonic() >= deadline:
                    break
                time.sleep(0.2)
            print(f"otp mSensitiveContent before={before}", flush=True)

        start = time.monotonic()
        picture = live(engine, scene, start, start + self.args.timeout)
        print(f"{scene} live={picture}", flush=True)
        with ThreadPoolExecutor() as pool:
            task = pool.submit(self.shell, "am", "instrument", "-w", "-r", "--user", "0",
                               "-e", "display", str(display), "-e", "duration", str(self.args.duration),
                               HELPER + "/.Capture")
            # Watch for changes in the original while the helper runs.
            observed = set()
            since = time.monotonic()
            while not task.done():
                try:
                    when, event = engine.event(time.monotonic() + 0.1)
                except TimeoutError:
                    continue
                if when >= since and event[0] == "frame" and engine.ring:
                    require((engine.layout.width, engine.layout.height) == (WIDTH, HEIGHT),
                            "Live display resized during capture")
                    rgb = engine.ring.snapshot(int(event[2]), exact=True)
                    if rgb is not None:
                        observed.add(live_regions(rgb, WIDTH, HEIGHT, scene))
            result = task.result()
        if scene == "otp":
            after = notification(self.shell("dumpsys", "notification", "--package", SENSITIVE))
            print(f"otp mSensitiveContent after={after}")
        results(result)
        frames = read_frames(self.fetch(folder, "frames.csv").decode())
        good, summary = analyse(scene, frames)
        print(f"{scene} {summary} live_during={','.join(sorted(observed)) or 'missing'}", flush=True)
        for name in ("first.png", "last.png"):
            self.fetch(folder, name)
        if any(row[3] == BLACK for row in frames):
            self.fetch(folder, "black.png")
        return good and observed == {picture} and (scene != "otp" or before == after == "true")

    def run(self):
        require(self.shell("getprop", "ro.debuggable").strip() == "1", "Expected development guest")
        require(self.shell("am", "get-current-user").strip() == "0", "Unlock user 0")
        self.args.output.mkdir(mode=0o700)
        guest = Guest(self.args.runtime, self.args.timeout)
        status = 0
        with closing(Engine(self.args.runtime, self.args.port, self.args.timeout)) as engine, \
                engine_display(engine, guest) as display:
            print(f"Engine port {engine.port} Android display {display}")
            scenes = [*SCENES, "shade"] if self.args.shade else SCENES
            for scene in scenes:
                try:
                    if scene == "otp":
                        good = self.otp(engine, display)
                    elif scene == "shade":
                        good = self.shade()
                    else:
                        good = self.measure(engine, display, scene)
                    print(f"{'PASS' if good else 'FAIL'} {scene}", flush=True)
                    if not good:
                        status = 1
                except NotTestable as error:
                    print(f"SKIP {scene} not testable on this image: {error}", flush=True)
                    status = status or 2
                except (ValueError, OSError, subprocess.SubprocessError) as error:
                    print(f"FAIL {scene} {error}", flush=True)
                    status = 1
                finally:
                    for package in (HELPER, SENSITIVE, COLOURS):
                        self.shell("am", "force-stop", "--user", "0", package)
        return status


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("--adb", required=True, help="serial of the same disposable guest")
    parser.add_argument("--output", required=True, type=Path, help="new private results directory")
    parser.add_argument("--shade", action="store_true",
                        help="also open and capture the notification shade on display 0")
    parser.add_argument("--port", type=int, default=1, choices=range(1, 16))
    parser.add_argument("--duration", type=int, default=2000, help="milliseconds per mirror")
    parser.add_argument("--timeout", type=float, default=10, help="seconds per setup or transfer")
    args = parser.parse_args()
    if args.duration <= 0 or args.timeout <= 0:
        parser.error("Use positive duration and timeout")
    try:
        return Lab(args).run()
    except (ValueError, OSError, Rejected, Unavailable, subprocess.SubprocessError) as error:
        print(f"Lab unavailable: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
