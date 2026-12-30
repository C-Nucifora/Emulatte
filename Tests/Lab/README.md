# Emulatte lab tests

The lab app, pacing game and AppSearch check are standalone APKs for
testing. None is an image input. The release audit rejects
`org.local.emulatte.lab` and all packages under `org.local.emulatte.lab.`
even if someone renames or signs the APKs again.

| Fixture | Purpose |
| --- | --- |
| Native EditText, Compose BasicTextField and packaged WebView | Reveal and hide a synthetic password, compare focus and ordinary fields on sign-in and sign-up forms, start sharing with the password already visible, repeat with animation |
| Browser page | Run the same HTML in a separate browser through a temporary adb reverse forwarding rule |
| LazyColumn and web list | Scroll through 1,000 password inputs in five-row steps |
| Nested SurfaceControlViewHosts | Reach a native form two embedding levels below the app window |
| AudioActivity | Play a marked tone, silence, a sweep and sustained audio through the developer engine |
| [AppSearch](#check-appsearch) | Search for the same document across a reboot, then delete it |
| Large tree and file worker | Pause a large snapshot and a write to the lab's zero-filled file during a PIN lock |
| Save checks | Save, cancel, lock, reopen and pass on files in a [shared Mac folder](folder-saves.md). [Check loop recovery and file limits](guest-limits.md) |
| Frame pacing | Compare the same drawing loop in the lab app and a permission-free test game |
| [Game controls](#check-game-controls) | Hold a joystick while tapping a skill and check both fingers lift when the game loses focus |

The only app permission is `android.permission.POST_NOTIFICATIONS`. The lock
case posts public synthetic notifications before, during and after lock.
The worker uses Android's document picker for access to `lab.bin`. It checks
the selected URI and never opens a Mac path. The web page uses no network
resources. WebView loads it from APK assets. The browser uses the same page
served on loopback by the runner.

[Check instance identifiers](instance-identity.md) without starting Android
or installing either APK.

## Check the guest limits

[Guest limits](guest-limits.md) has the manual checks. They break the loop that
serves shared Mac files, also during a save, measure how long about 2,500 views
take to read in one window and in 15, and read a long text and a long table from
the window's accessibility tree without VoiceOver.

## Check Android storage

Use the Mac app and a [development image](../../Android/Image/remix/README.md)
with a 1,180,057,600-byte system image. The headless measurement below passes
its own disk size and skips the app's chooser.

1. [Set up a fresh instance](../../Docs/FirstRun.md#local-engine) with 64 GB.
   After the first boot, open Android **Settings > Storage**. Check the total
   against the table. Expect a few GB used for the system and setup.
2. In the Android shell, run `df -k /data /system`. Add the two values in
   the **1K-blocks** column and multiply by 1,024. Count each mount once.
   The sum must be above half the chosen total and at or below the upper
   bound below. Filesystem metadata can make it smaller than that bound.
3. Check **Storage for apps and data** in **Android Runtime**. Choose
   **Help > Collect Diagnostics** and compare `data-size` in `engine.json`
   with the data file column. The allocated space on this Mac can be much
   smaller. Restart the same instance and check that the size stays put.
4. Repeat with a second fresh instance, choosing 128 GB. An older 64 GiB
   data disk still gives Android a 128 GB total, so check both the ID and
   the disk size.

| Android total | Data file in bytes | Mac capacity | Upper bound for the sum in bytes | Room for system growth in bytes |
| --- | ---: | ---: | ---: | ---: |
| 64 GB | 61,203,283,968 | 61.20 GB | 62,383,341,568 | 1,616,658,432 |
| 128 GB | 125,627,793,408 | 125.63 GB | 126,807,851,008 | 1,192,148,992 |

The [sizing rule](../../Docs/Instances.md#android-storage) leaves at least
1,000,000,000 bytes for system updates before rounding down to whole GiB.
The two ceilings for Android's rounding are 64,000,000,000 and
128,000,000,000 bytes.

## Check AppSearch

Use the same `EmulatteSearch.apk` from the [lab bundle](#collect-binaries-on-a-builder)
on two fresh instances, one for each [AVF build](../../Android/Image/reduced-virt.md).
This standalone app uses the ordinary Android installer and requests no
permissions. It needs neither adb nor a modified guest service. Leave the
other lab APKs out of these instances.

1. In [Installer](../../Docs/Guide/Install.md), choose `EmulatteSearch.apk`.
   Check for `org.local.emulatte.lab.search` and no requested permissions.
   Install it and open **Emulatte Search Check**.
2. Click **Store and search**. Expect `PASS found` and note the random token.
3. Stop the app immediately after it reports success. Choose
   **Android > Stop Android**, start the same instance
   and reopen the app. Click **Search saved token** without storing again.
   Expect `PASS found` with the same token. The app saves the query in its
   private preferences and gets the matching document from Android's index.
4. Click **Delete and verify absence**. Expect `PASS deleted and no matches`.
   Stop and reopen the app. Expect `Store a token to begin.` and a disabled
   **Search saved token** button. Remove the app when done.

## Measure a headless Android guest

Use a quiet Apple silicon Mac with macOS 15 or newer, Python 3.9 or newer and
Android platform-tools 37 or newer on PATH. Close Emulatte and any other
engine. Use a local [developer engine and renderer](../../Tools/Engine/README.md),
a fresh [development image](../../Android/Image/remix/README.md) with the
normal guest service, and the [lab bundle](#collect-binaries-on-a-builder).
Only EmulatteLab.apk is installed. Keep the Mac awake. No window, root access,
screen recording, global adb server or settings change is needed.

Set the paths in one Terminal session. Choose a new results folder under an
existing parent. Preview first. It prints the conditional second boot and the
commands repeated each second without running anything.

```sh
SOURCE='/path/to/Emulatte'
IMAGES='/path/to/development/images'
BUNDLE='/path/to/emulatte-lab'
RESULTS='/path/to/new-private-results'
measure_guest() {
    python3 -B "$SOURCE/Tests/Lab/footprint.py" \
        --engine "$SOURCE/build/Engine/avo-vmm-dev" --renderer "$SOURCE/build/Renderer" \
        --images "$IMAGES" --bundle "$BUNDLE" --output "$RESULTS" "$@"
}
measure_guest --dry-run
```

Run once after checking the paths.

```sh
measure_guest
```

Allow **under 25 minutes** including setup and cleanup. Sampling takes nine
minutes, or fourteen if the engine advertises `return-free-memory`. Work stops
at minute 24 to leave a minute for teardown. A timeout fails the run.
The script times each boot, phase and shutdown. Allow room for one temporary
instance, including the eight system images and a sparse 64 GiB data disk.
The second boot starts from the same images with fresh data and GPU cache.

| Phase | Time | What runs |
| --- | --- | --- |
| idle | 5 min | Home after first boot, before installation |
| app | 2 min | The ordinary native form in LabActivity on display 0, no animation or user input |
| closed | 2 min | Home after force-stopping the app |
| return_idle | 5 min if supported | Fresh boot with `--return-free-memory`, again before installation |

Both boots use 4 vCPUs, 4,096 MiB, a 720 × 1280 display at 60 Hz and gfxstream.
The runner waits for guest service replies, user 0 and boot completion. It
checks the foreground package and awake state at the start and end of each
phase. A sleeping guest or unexpected launcher invalidates the reading. It
never sends periodic input to keep the display awake.

The runner refuses another avo-vmm or avo-vmm-dev process and prints its PID.
Each boot uses its own private folder, foreground adb server and Unix sockets.
USB, mDNS and emulator discovery are disabled. A private relay connects to
this engine's vsock port 5555 or 6520. The runner checks the image fingerprint
before installing anything. It never runs a general adb kill-server command.
The temporary path must fit Darwin's 104-byte Unix socket address.

On completion or interruption the runner stops its own adb and relay, asks
the guest service to shut down, waits for its engine and removes its own
temporary folder. Successful runs require shutdown acknowledgement, engine
exit 0 and a clean process check. An unresponsive child may need termination.
A hard kill or power failure can prevent cleanup.

### Memory results on 26 December 2026

One run of [footprint.py](footprint.py) took 14 minutes 41 seconds on an
M3 Pro with 36 GB of memory and macOS 27.0.1. Only the developer engine
and its Android test workload were running. These are medians for the
engine process.

| Measurement | Result |
| --- | ---: |
| Idle physical footprint | 5,262 MiB |
| Idle resident memory | 3,817 MiB |
| Idle CPU use | 3.0% |
| Idle threads | 54 |
| Open file descriptors at idle | 48 |
| GPU mappings at idle | 29 MiB |
| Physical footprint with the lab app open | 5,398 MiB |
| Idle physical footprint after a fresh boot with `--return-free-memory` | 5,201 MiB |

With the flag on, the engine reported 1,884 MiB returned in total. That
counter can count the same page more than once. The median idle footprint
was 61 MiB lower. Both boots shared the Mac's file cache. This was one run
on one Mac. It can't predict how much memory a second guest would need.

### Read the footprint report

The only result file is `footprint.json` in the new private results folder.
It includes the Mac model, installed RAM, macOS version and build, engine
version and features, guest image details, boot timings and cleanup checks.
The terminal prints a short table. Each phase contains raw samples and
a summary with count, median, nearest-rank 95th percentile and maximum
for each available metric. `return_minus_idle` subtracts the first idle
summary from the second. A negative footprint difference means lower
reported memory with the flag on.

- The sampler targets one observation per second using a monotonic clock.
  Check `missed`, `interval_ms` and `sample_ms` for gaps and observer cost.
  A slow tool can miss a slot. The runner leaves gaps instead of filling them.
- Apple's [footprint](https://keith.github.io/xcode-man-pages/footprint.1.html)
  supplies the current physical footprint in bytes. Darwin proc_pidinfo
  supplies resident bytes, thread and open descriptor counts and cumulative
  processor time. CPU percent divides the change in user plus system time
  by elapsed time. One busy core is 100%. The measurements cover the engine
  process alone. A headless run omits the Mac app and window readback costs.
- [The engine's memory notes](../../Tools/Engine/README.md#free-memory)
  describe double accounting of guest pages on macOS. Footprint and RSS
  cannot predict the cost of adding another instance. The two fresh boots
  also share the Mac's file cache. Look for nonzero `memory.reports` before
  interpreting the comparison. `memory.returned_mib` accumulates returns
  since boot and can count the same page more than once.
- The raw `stats` fields come from control.sock. The pinned engine emits GPU
  resources and mapped MiB separately in its stderr `[gpu]` lines. Its render
  thread checks at five-second intervals and can stay silent when idle. The
  runner carries the last observation forward, with `gpu.age_s` measured
  since the runner first read that line. Before any reading `gpu` is null.
  These are resource counts and whole MiB of guest mappings. They exclude
  other Metal allocations and cannot measure total GPU memory or brief peaks.

Replay the Linux stand-ins without a Mac, image or adb installation.

```sh
python3 -B -m unittest discover -s Tests/Acceptance -p test_lab_footprint.py
```

## Check speaker output

Use the same [headless Mac setup](#measure-a-headless-android-guest), including
platform-tools 37 or newer, a fresh development image and a new private results
directory. Use the **emulatte-lab** artifact from the Android guest workflow at
the same revision. It contains the test-only EmulatteLab.apk with AudioActivity.
Build the developer engine locally on an Apple silicon Mac with the command
below. The Android artifact supplies only the APK. The release engine has no tap.

For the first run, select the Mac’s built-in speakers and mute them. Avoid
AirPlay and aggregate devices. They can report muted while playing or keep
playing buffered sound after a stop. The lab cannot detect either case.
From the repository root, check that this read-only command prints `True`. It starts no guest.

```sh
PYTHONPATH=Tests/Lab python3 -B -c 'from audio import mac_output_muted; print(mac_output_muted())'
```

Keep the Mac muted throughout the run. The runner reads the default output
and its main mute control before boot, before the tone and every half second
through boot, setup, playback and shutdown. It refuses an unmuted or unreadable
device, including a device without a main mute control.

Run headless. To stop early, use Ctrl-C. Force Quit, `kill -9` and `Ctrl-\`
can stop Python and its mute checks while leaving the engine playing.

The watchdog sends SIGKILL to the disposable engine on an unmuted or failed
read, or after 1.5 seconds without a fresh muted sample. It checks for
interrupts and the lab deadline every 100 ms and retries the kill every
100 ms until the engine exits. Scheduling and queued sound can delay silence.

The runner also requires the engine to confirm `AVO_VMM_MUTE=1`. This silences
the Mac queue downstream of the tap. A device can ignore queue volume.
The later `output-mute off` command affects the samples going into the tap
and leaves the Mac queue mute in place.

Set `IMAGES`, `BUNDLE` and `RESULTS` as above.
The script sets the disposable guest's media stream to its maximum to make
the expected sample level reproducible. It never changes Mac volume.

```sh
Tools/Engine/build-avo-vmm.sh --dev
python3 -B Tests/Lab/audio.py \
    --engine "$PWD/build/Engine/avo-vmm-dev" --renderer "$PWD/build/Renderer" \
    --images "$IMAGES" --bundle "$BUNDLE" --output "$RESULTS"
```

Add `--dry-run` to preview the sequence. Allow for guest boot and teardown
plus 78 seconds of playback. The runner uses the footprint case's private
adb connection, isolation checks, cleanup and 24-minute work deadline.
It sends a cold activity start request, then controls the engine over
`control.sock`. It writes `speaker.wav`, `events.json` (host monotonic
nanoseconds) and, on success, `audio.json`. A failed check exits nonzero
and prints the reason. Keep the WAV and event times together for diagnosis.
The files may contain any guest audio played during this run.

The lab enables sound timing for this run. A playback startup report with
a positive `enqueue-error` count from the tone request through shutdown
fails the check, even when the recording sounds continuous. The lab reports
both errors if the recording also fails. An absent report or a dash in
`drained` alone cannot establish that Core Audio rejected a buffer.

| Check | Expected result |
| --- | --- |
| Start | First non-silent buffer accepted by Core Audio within 2 seconds of the host launch request. This lab budget includes adb, activity startup and device opening |
| Opening | 48 kHz stereo S16, 1 kHz for two seconds. Peak 2,048 for the first 100 ms, then 4,096. A marker error over 8 ms fails, so losing one 1,024-frame period fails |
| Gap and sweep | Half a second of silence followed by a half-second sweep from 500 to 2,500 Hz. Check frequency near the beginning, middle and end. Opening recovery can shorten the sustained part of the first note |
| Gain and mute | At 6, 8, 10, 12 and 14 seconds request half, quarter, mute, unmute and unity. Check a second on both channels starting 500 ms after each reply. Mute must yield all zeroes. Unmute must restore quarter level |
| Steady tone | Starting two seconds after the final reply, compare 60 seconds of 997 Hz against one phase and amplitude fit per channel. A missing or repeated 1,024-frame period changes phase. Fail on a sample error above 8% of peak or over 100 ms between submissions |

The opening check compares adjacent cycles of the 1 kHz note in each
channel. It ignores the marker's change in level. The 8% peak error and
100 ms submission limits also apply during the first 1.2 seconds. After
that the engine can skip queued sound once to catch up. A cut of 29
periods leaves about 1,381 ms of tone. With up to 8 ms of marker loss,
the first complete 5 ms window of silence can start at 1,375 ms.
The two channels must start within 8 ms of each other, reach the gap
within 5 ms and show any detectable cut within one cycle of each other.
A cut that removes whole cycles can leave the phase unchanged.

Levels use RMS relative to a sine with peak 4,096. Expect 0, −6.02 and
−12.04 dB at gains 1, 0.5 and 0.25. The ±0.5 dB allowance covers rounding
and small mixer changes, well below the 6 dB steps. The pitch check allows
1 Hz over a second. The sweep uses 40 ms windows and allows 40 Hz for
window alignment. The 8% residual allows small mixer distortion while
detecting phase jumps. A 100 ms submission gap spans more than four normal
periods. These checks measure PCM and submission times, not acoustic latency.

### Capture format and limits

Set `AVO_VMM_OUTPUT_WAV` to a **new file** to use the tap outside the case.
It is off by default. Set it for one invocation only. A development app can
inherit a session-wide setting. The writer uses mode 0600 and refuses an
existing file. On creation it logs the filename and mute setting to stderr.
Capture alone does not silence the speakers.
It captures successful playback enqueues, including lead-in silence, after
instance gain and mute and before Mac rate conversion, queue volume or device
processing. The screen recording ring still contains the original audio.

The speaker worker copies into a preallocated pool of 128 slots of 16 KiB
(2 MiB) without waiting for disk or for a free slot. A separate writer
publishes a readable WAV after each period. The file holds at most 24 MiB
of PCM (about 131 seconds at 48 kHz stereo), 8,192 timing records of 16 bytes
and 60 other bytes. The first limit reached wins. Busy or full slots, larger
periods, format changes and file errors stop capture without stopping sound.
Check engine stderr for `output WAV` errors. Abrupt exit can lose the tail.

Ordinary WAV readers skip the private `avot` chunk between `fmt ` and `data`.
It contains little-endian 32-bit failure and record-count fields followed by
the reserved table. Each entry gives 64-bit host uptime in nanoseconds at
enqueue return, then 32-bit byte offset into PCM and 32-bit length.

Run both Linux suites from the repository root with a fresh engine checkout
at `$ENGINE_TREE` and a scratch directory at `$WORK`.

```sh
git -C "$ENGINE_TREE" show developer:engine/hvf/vmm/src/virtio/sound/wav.rs > "$WORK/wav.rs"
rustc --edition=2024 --test "$WORK/wav.rs" -o "$WORK/wav-tests"
"$WORK/wav-tests"
python3 -B -m unittest discover -s Tests/Acceptance -p test_lab_audio.py
```

### What still needs a listener or loopback

The tap cannot prove the device played those samples. A downstream skip,
a replay of identical samples or a short hardware underrun can escape it.
Use a normal run with the queue test switch unset and a safe listening level.

1. Confirm actual speaker output. Start muted, check for a burst and unmute.
2. Drag the slider rapidly in both directions. Listen for clicks or imbalance.
3. Change to Bluetooth headphones and back, including a device at a different
   sample rate. Check pitch, recovery, switching noise and mute persistence.
4. Sleep and wake the Mac, then pause and resume Android while muted. Listen
   for leaks and verify unmute still works.
5. Record a muted window and play the recording back. Check that it includes
   Android audio and that the live speakers stayed silent.
6. Play different sounds in two instances. Change one instance's volume and
   mute and check the other remains independent.

## Check import dates

Use a fresh, unlocked development guest running this revision.
Do not run this check from Desktop, Documents or Downloads on the Mac
or keep the checkout or test files in those folders. If macOS asks for
folder access, stop and leave the prompt unanswered.
Set `SOURCE` to this checkout, `RUNTIME` to the engine's private socket
directory and `SERIAL` to its adb serial.

Use Python 3 and the checkout's lab client. No packages need installing.
The [fixtures](import-dates/) include two JPEGs with the same EXIF capture
time, a year before the supplied file time. Only the red one has a time
zone. Neither has GPS data. The green PNG request omits `modified` entirely.

```sh
PYTHONPATH="$SOURCE/Tests/Acceptance" python3 -B -S - "$RUNTIME" "$SERIAL" "$SOURCE/Tests/Lab/import-dates" <<'PY'
from argparse import Namespace
from contextlib import ExitStack
from pathlib import Path
import sys
from lab import Lab
from protocol import receive

args = Namespace(runtime=Path(sys.argv[1]), adb=sys.argv[2], timeout=10)
fixtures = Path(sys.argv[3])
with ExitStack() as stack:
    guest = Lab(stack, args).guest
    old = {"modified": 1609556645000}
    for name, fields in [
        ("capture.jpg", old),
        ("no-zone.jpg", old),
        ("plain.png", old),
        ("fresh.png", {}),
        ("text.jpg", {"modified": -1}),
    ]:
        data = (fixtures / name).read_bytes()
        with guest.request("file.import", name="EmulatteDate-" + name, size=len(data),
                           **fields) as (sock, stream):
            sock.sendall(data)
            print(receive(stream)["name"])
PY
adb -s "$SERIAL" shell "content query --uri content://media/external_primary/file --projection _id:_display_name:relative_path:owner_package_name:is_download:is_pending:is_trashed:media_type:mime_type:date_modified:datetaken --where \"_display_name LIKE 'EmulatteDate-%'\""
```

Expect five rows owned by `org.local.emulatte.guest` in `Download/`, each
with `is_download=1`, `is_pending=0` and `is_trashed=0`. Compare the names
with the replies. MediaStore reports modification times in seconds and
capture times in milliseconds.

| Name | Expected type | `date_modified` | `datetaken` |
| --- | --- | ---: | ---: |
| EmulatteDate-capture.jpg | 1, image/jpeg | 1609556645 | 1577934245000 |
| EmulatteDate-no-zone.jpg | 1, image/jpeg | 1609556645 | null |
| EmulatteDate-plain.png | 1, image/png | 1609556645 | null |
| EmulatteDate-fresh.png | 1, image/png | Import time | null |
| EmulatteDate-text.jpg | Android may infer 1, image/jpeg from the suffix | Import time | null |

Check all four images in the photo picker and a gallery with access to
Downloads. The picker should place green at import time, yellow and blue
in January 2021 and red in January 2020. In the file picker's Recents,
expect only green among the four images. The text must keep its name and
bytes. A broken or absent thumbnail is expected.

Trash the blue PNG in Files and check it disappears from the photo picker
and gallery. Restore it, then delete the test files and empty the trash.
Repeat the query and check that no rows remain.

### Remake the import fixtures

The committed images were made on Linux with Pillow 13.0.0. To recreate
them elsewhere, use `Image.new("RGB", (160, 120), color)` and save each
with `optimize=True` and the default quality. Use red for `capture.jpg`,
yellow for `no-zone.jpg`, blue for `plain.png` and green for `fresh.png`.
For both JPEGs, set `DateTimeOriginal` in the EXIF IFD to
`2020:01:02 03:04:05`. Set `OffsetTimeOriginal` to `+00:00` only on
`capture.jpg`. Add no other metadata. Write `plain text` followed by a
single LF byte to `text.jpg`.

## Check game controls

Use a fresh [development guest](install.md) with the matching lab bundle.
Leave the Mac app closed, user 0 unlocked and no app displays attached.
Use the private runtime and adb connection for that guest. Two guests can
have the same build fingerprint. Set `SOURCE` to this checkout.

From the extracted bundle on an Apple silicon Mac, preview the steps,
build the Mac probe and install the test game.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" cases controls --dry-run
swift build --package-path "$SOURCE" --product GameControlsProbe
BIN=$(swift build --package-path "$SOURCE" --show-bin-path)
adb -s "$SERIAL" install -t EmulattePacingGame.apk
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases controls --controls-probe "$BIN/GameControlsProbe"
```

The probe uses the **Movement and Skills** preset. It presses W, advances
the joystick, presses K, then releases K and W in turn. It repeats the
gesture and signals focus loss while both keys are down. Either finger
can lift first. Once both have lifted, the probe sets joystick travel time
to zero and presses W again. That single press must touch the centre
before moving forward. Releasing W must lift the same finger.

The runner waits for the game's touch events between steps. It checks the
display, finger IDs, release order and positions within two display pixels.
It then stops the test game and removes its panel. Discard the guest when
finished.

On 29 December 2026, the old mapping started the last gesture at the
forward position. With the fix, Android 17 reported all 13 events on each
of two successive displays on an M3 Pro. The probe used the Mac app's key
routing, touch mapping and engine connection. It supplied key events and
focus changes directly. Physical keyboard input, switching Mac windows
and how a particular game responds still need separate checks.

## Time taps in game frames

Use the same private development guest setup as for [game controls](#check-game-controls).
Keep the stock guest service and leave all app panels closed. Install
both APKs from the matching lab bundle on a fresh disposable guest.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" cases tap-frames --dry-run
adb -s "$SERIAL" install -t EmulatteLab.apk
adb -s "$SERIAL" install -t EmulattePacingGame.apk
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases tap-frames
```

The runner sends ten centre taps through one engine connection. It repeats
the run with 14 animated lab windows alongside the game. All panels use
720 × 1280 pixels at 60 Hz. The runner waits for the matching game frame
after each lift and spaces presses at least 200 ms apart to span the
background animation's one-second pause. It stops the fixtures it launched
and removes their panels after each run.

The game draws a session marker and tap count on its moving surface.
The reader checks 40 pixels per game frame and saves no images. It needs
no accessibility access. Each background panel must send a fresh frame
between the first and last responses. Only the game panel's pixels are read.

Each `tap-frames` row gives the press spacing in `press_gap_ms`, the time
between sending the press and lift in `down_to_up_ms` and the time from
sending the lift to receiving its first matching engine frame event in
`up_to_frame_ms`. Check `sequence_gaps` and `overtaken` for missed events
and frames already being overwritten. Either can inflate the measured
delay. `background_frames` counts events received per background port.
Mac input processing and on-screen presentation are outside this test.

## Measure frame pacing

Use a disposable, awake development guest with its stock service, user 0
unlocked and automatic pause off. Keep Emulatte closed. Run the developer
engine headlessly with gfxstream and connect adb first. Leave two app ports
free and disconnect other display managers for the whole run. Set `SOURCE`
to this checkout, `RUNTIME` to the private engine socket directory, `SERIAL`
to that guest and `BUNDLE` to the matching extracted
[lab bundle](#collect-binaries-on-a-builder). Check the serial carefully.
Two instances can share a build fingerprint.

Preview without a device. Install both test APKs before every run.
**The runner uninstalls both packages and deletes their app data**, including
any data from earlier lab cases. It needs no guest service replacement,
reboot, accessibility grant or notification grant.

```sh
python3 -B "$SOURCE/Tests/Lab/pacing.py" --dry-run
(
  set -e
  cd "$BUNDLE"
  shasum -a 256 -c SHA256SUMS
  test "$(env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy git -C "$SOURCE" rev-parse HEAD)" = "$(cat source-commit.txt)"
  adb -s "$SERIAL" install -t EmulatteLab.apk
  adb -s "$SERIAL" install -t EmulattePacingGame.apk
)
```

Allow about two minutes. The runner writes only JSON lines to stdout.
Expect **9–12 KiB** for a complete log. It opens no Mac window and saves no
pixels, traces or temporary files. This estimate excludes installation,
uninstallation and the guest's own writes. Android can persist game settings,
including resets, and update app and system data during the run.

```sh
umask 077
python3 -B "$SOURCE/Tests/Lab/pacing.py" --runtime "$RUNTIME" --adb "$SERIAL" > pacing.jsonl
grep '"event": "verdict"' pacing.jsonl
```

The runner chooses two free ports from 1–15 and creates two 320 × 480
panels. The second stays on at 120 Hz. The first runs the same SurfaceView
in the declared game and then the ordinary lab package. Each runs two routes.

1. **Panel** sends `display <port> 320 480 <hz>` at 120, 30, 60 and 120 Hz.
2. **Game** holds the panel at 120 Hz, measures the default, then uses
   adb shell `cmd game set --fps` for 30 and 60 and measures again after
   reset. The runner records Android's non-game refusal and keeps measuring.
   A successful command with unchanged rates means Android ignored it.
   Other command failures stop the run.

Each step skips two reports because logcat can replay a line and Android
can still be switching modes at the next tick. It then measures four full
one-second intervals. The activity logs cumulative Choreographer callbacks and successful
`unlockCanvasAndPost` calls with a monotonic timestamp. Each post changes the
colour. The runner checks the session, category, display ID and control mode,
and reads engine `stats` at the tick boundaries. The target subscription
enables headless readback. Notifications can coalesce, so `engine_frames`
counts the change in `display<port>.published`, with GPU readbacks reported
separately. These are distinct frames available to a window. The test does
not measure Mac presentation, energy use or games with independent render loops.

Check for 16 `step` rows, four `verdict` rows and a final `complete` row.
Compare `panel_hz` (physical mode), `app_hz` (rate reported to the app),
`callbacks_s`, `posts_s` and `engine_fps`. Each `intervals` entry contains
elapsed guest milliseconds, callbacks, posts and published frames.

| Verdict | Evidence at the requested rate, with ±10% tolerance |
| --- | --- |
| caps rendering | Callbacks, posts and engine output all fall to the target. |
| drops frames after rendering | Callbacks and posts stay near baseline while engine output falls to the target. |
| no effect | All three rates stay near baseline. |
| panel didn't change | Android never reported the requested physical mode for the panel step. |

Check `override` in the game steps. A refused request with steady rates
also yields `no effect`. Only `accepted` means Android took the command.

Check `by_fps` before applying a verdict to both targets. A single target
can decide the verdict. The two baseline readings must agree.
A target counts only if its tolerance band lies below both baseline bands,
except for explicit refusals with unchanged rates. A game already running at
60 fps can show a 30 cap while leaving 60 unproven. A null verdict means
mixed evidence, unstable baselines or no measurable headroom. Rerun on an
idle guest. The runner rejects missing ticks and guest and host durations
that disagree by more than 10%. The usual lab timeout is 10 seconds per
command or report. Set `--timeout` for slower guests.

### Clean up after frame pacing

After the developer guest and user checks pass, the runner attempts cleanup
on success, failure and Ctrl-C. It cancels pending panel requests, removes
confirmed panels by port and Android ID, resets the game override and
uninstalls both packages. An adb disconnect can prevent cleanup.

Killing the runner or closing the terminal can skip all cleanup. Reconnect
to the same disposable guest and run the first command below once. Repeat
the second for each remaining test panel. Set `PORT` and `DISPLAY_ID` from
the display rows in `pacing.jsonl`. Check them against the current list with
`python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" displays`.
If only a `creating` row remains, confirm which panel appeared on that port
before removing it. Discard the guest if ownership is uncertain.

```sh
adb -s "$SERIAL" shell 'cmd game reset org.local.emulatte.lab.game; pm uninstall org.local.emulatte.lab.game; pm uninstall org.local.emulatte.lab'
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" remove "$PORT" "$DISPLAY_ID"
```

Replay the socket tests without Android using
`python3 -B -m unittest discover -s Tests/Lab -v`.

## Observe installer access on first boot

Start this **before the first install** on a fresh development guest. There
is no lab APK, engine socket or accessibility connection in this case. Set
`SOURCE` to the checkout and `SERIAL` to the adb serial of the new instance.
When the serial is known in advance, start the command before booting.
For a TCP serial, connect the usual adb transport as soon as it is available.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --adb "$SERIAL" cases installer-appop
```

The runner waits for that serial and checks for a debug build. It reads
`cmd appops get --user 0 org.local.emulatte.guest REQUEST_INSTALL_PACKAGES`
at the first opportunity and through boot completion and user 0 unlock, in
either order. It never wakes or unlocks the guest. A locked guest must unlock
normally for the run to finish. The waits for adb and unlock have no deadline.
Individual reads use the usual `--timeout`. Add `--dry-run` for a preview.

Init runs the script in the background. A grant can arrive after the final
sample. Run the command again on the same boot just before the first
install. Keep both sets of JSON lines. Compare `mode` and `time_ns` in
the two `final` rows. Expect `early-window-missed` on the second run.

The `appop` rows preserve the shell output and describe
what the boot script would do if it saw that output. `early-window-missed`
means adb first observed storage available or user 0 already unlocked.
`installer-evidence` includes the current user, script file context, filtered
logcat and kernel evidence, and the last observed init exit status. Init uses
a temporary `exec` service, so no persistent service status exists. A null
exit status means the record was unavailable. A zero exit can mean the script
skipped the write. `possible_denials` are shell or command denials without a
matching script path or PID. They need correlation with the init timestamps.
The runner neither clears the logs nor requests root.

In `installer-evidence`, `guest_recovery` lists any logcat lines where
`EmulatteGuestService` reported `restarting for expansion file access` or
`could not check expansion file access`. These describe a planned restart
or a failed startup check. Use the `appop` rows to check the mode.

Check `matches` against the samples. An early read error can precede a later
success. `still-default` after a successful exit could mean an unmatched
earlier response or a later reset. A UID override takes precedence over a
package entry. The probe cannot infer a person's answer from `deny`. Android
[changes default to deny before asking](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/PackageInstaller/src/com/android/packageinstaller/v2/model/InstallRepository.kt#1156).
[Only this time](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/PackageInstaller/src/com/android/packageinstaller/v2/model/InstallRepository.kt#1347)
authorises the current session. Both that choice and **Don't allow** can
leave the same persistent mode. Neither permits a future automatic grant.

## Window connections

Use a development engine with its direct named sockets and a fresh guest
service that advertises `window-port`. With no app windows open, run these
independent checks. The first three need no adb or fixture. For
`window-replug`, install the matching lab APK on a disposable guest with
an empty clipboard and allow accessibility. Add `--dry-run` to preview a case.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" cases window-port
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" cases window-display
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" cases window-density
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" cases window-replug --allow-accessibility
```

The checks use the manager connection to verify the build. The lab connects
directly to 5702 and supplies the [engine's byte](../../Android/GuestService/README.md#window-connections)
after the developer engine answers `CONNECT 5702`. This tests the guest only.
On a passed connection the engine must write that byte itself.

1. `window-port` sends bytes 0, 16 and 255. Each must refuse `displays`
   with `unknown operation` and no code. A window needs a lease for discovery.
2. `window-display` uses a temporary panel. It checks manager operations
   including launch and drops are refused even on that panel, and display
   operations reject other panels. Only this panel may appear in the list
   and the first watch event.
3. `window-density` changes the temporary panel's density through the window
   connection, checks the new value, then restores and checks the old one.
4. `window-replug` starts `WindowActivity` on a temporary panel via adb.
   The manager grants accessibility. Through 5702 the runner clicks the
   fixture's copy button, reads the sample clip and clears it. The fixture
   refuses to replace an existing clip. After six idle seconds the runner
   resizes the panel from 720 to 800 pixels wide. The display watch must
   keep the Android ID and the text sent through the original typing
   connection must appear in the focused editor. The runner replaces the
   panel on the same port. Both old streams must end without more data.
   A fresh request must see the new ID and reject the old ID. The row
   reports whether Android reused `uniqueID`. Cleanup stops the lab app.

The runner removes each temporary panel on exit. A killed process cannot
run cleanup. Use `displays` and remove only the test panel by port and
Android ID before repeating a case on the same disposable guest.

## Run one headless session

Allow **6–12 minutes** after installation and reboot on a responsive guest.
This is an estimate. Focus moves need at least 50 seconds, the forms at least
75 seconds and the lists 398 scroll actions. The Mac needs Python 3.9 or newer
and adb. It needs no Android build tools.

All seven cases run headlessly. Leave Emulatte closed and Mac assistive
features off. The earlier VoiceOver or Switch Control prerequisite came from
the Mac app's policy for starting a bridge. This runner connects directly to
the guest with an explicit grant. Android enables its bridge for the session.
The runner uses the engine sockets and adb. It opens no Mac window, captures
no screen and sends no desktop input. The display and input commands below
affect Android only.

Use an otherwise idle, disposable development engine and a fresh stock
`userdebug` or `eng` guest with user 0, **no lock credential**, the default
immediate power-button lock and synthetic data only. Disable automatic pause
and keep other display managers, accessibility sessions, notification mirrors
and folder shares disconnected. The runner checks engine features, guest build
type and adb fingerprint. Check the serial too, since identical builds can
share a fingerprint.

Set `SOURCE` to this repository at the commit in the bundle, `RUNTIME` to
the engine's private socket directory, `SERIAL` to this guest's adb serial and
`BUNDLE` to the extracted `emulatte-lab` artifact.
Preview the session before installation. This prints the steps, conditional
branches, repeated commands and guest PIN script. It needs no running engine
or adb connection. Angle brackets identify values assigned at run time.
The commands below the preview are the actual setup and session.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --adb "$SERIAL" cases --dry-run
```

Run installation as one block so a failed preflight stops it. Allow the
engine to reboot the guest. The wait has no deadline. If the engine exits,
restart that headless instance using the same runtime and serial.

```sh
(
  set -e
  cd "$BUNDLE"
  shasum -a 256 -c SHA256SUMS
  test "$(env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy git -C "$SOURCE" rev-parse HEAD)" = "$(cat source-commit.txt)"
  python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" displays
  test "$(adb -s "$SERIAL" shell am get-current-user)" = 0
  test "$(adb -s "$SERIAL" shell locksettings verify --user 0)" = "Lock credential verified successfully"
  adb -s "$SERIAL" install -t -g EmulatteLab.apk
  adb -s "$SERIAL" install -r --allow-persistent EmulatteGuestService-lab.apk
  adb -s "$SERIAL" reboot
  adb -s "$SERIAL" wait-for-device
  until [ "$(adb -s "$SERIAL" shell getprop sys.boot_completed)" = 1 ]; do sleep 1; done
)
```

The flags below confirm guest accessibility access, temporary notification
access and permission to set and clear a temporary PIN. A revoked grant or
an existing credential stops the run. No console input is needed.

```sh
umask 077
LAB_DIR=$(mktemp -d)
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases --allow-accessibility --allow-notifications --allow-temporary-pin > "$LAB_DIR/session.jsonl"
```

After the lock checks the guest shell clears its PIN, verifies the empty
credential, wakes Android and dismisses any remaining swipe screen. The
runner waits for a fresh tree and public post. On exit it closes its shares,
stops the fixture, removes the panel and temporary forward, restores the
trace tag and revokes listener access it enabled.

```sh
python3 - "$LAB_DIR/session.jsonl" <<'PY'
import json, sys
with open(sys.argv[1]) as stream:
    for row in map(json.loads, stream):
        if row.get("event") in {"complete", "forms", "marks", "clear-text", "unavailable",
                                "typing-end", "page-focus", "reconnect", "paused", "credential-cleared", "resumed"}:
            print(row)
PY
```

Check for seven completed cases and inspect every `unavailable` and
`clear-text` row. Completion means the exercise ran. A clear-text row means
the synthetic password reached the wire. The report records counts, IDs,
flags and timing without saving app text, notification bodies or the PIN.
Discard the instance and delete the private report when done.

| Case | Mode | What to check |
| --- | --- | --- |
| `fields` | Headless | `sample` reports focus, keyboard input type, masked value status and whether the ID survives reveal and hide. |
| `timing` | Headless | 50 moves alternate between another field and a button. Missing keyboard starts are null. A separate ten-character input measures restarts. |
| `forms` | Headless | 25 sign-ins and 25 sign-ups cycle through native, Compose and WebView. Compare ordinary fields masked one second after focus moves and at the end, out of 75 at each point. |
| `revealed` | Headless | Compare first focus and exposure on still and animated forms. A tick every 300 ms keeps accessibility events active. WebView and an installed browser are recorded separately. `page-focus` measures a host-observed interval. Coalesced transitions are invisible. |
| `lists` | Headless | Each list advances five rows at a time to 996–1,000. Compare new exact mark counts with 1,000. Android can reuse view IDs. |
| `browser` | Headless | Run just the browser portion of `revealed`, even if another fixture timed out. This case is separate from the seven in `all`. |
| `nested` | Headless | Compare the inner password and sibling before and after reconnect. Restarting accessibility can give the window a new ID. |
| `lock` | Headless | The picker opens the synthetic Mac root. The worker holds a 16 MiB file open. The runner pauses the first write chunk and a 240-row snapshot, then checks a fresh read and write fail while locked. A frame can already be buffered when the reader pauses. |

To repeat one case, put its name immediately after `cases`. Each run chooses
a free port for a 720 × 1280 panel at 60 Hz. Automated steps use the lab's
10 second timeout, configurable before `cases`. The runner checks worker
status every 100 ms and waits 500 ms for a focused editor to settle.
The browser case needs an installed, ready-to-use Chromium browser. It uses
an ephemeral loopback port and serves only the packaged HTML at a random path.
If a supported browser is absent or blocked by onboarding, the report marks
the browser unavailable. It never accepts first-run terms. Log approval
checks remain [separate](../Acceptance/README.md#log-request-and-retry-checks).

## Check an ordinary field after closing the app panel

Run `panel-reopen` separately from `all` on the awake, unlocked disposable
guest above. Install the lab APK first and leave the app closed. The check
needs only accessibility permission. Add `--dry-run` for an offline preview.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases panel-reopen --allow-accessibility
```

The guest launcher opens the native form. The runner checks the two fields,
focuses the synthetic password, then focuses the ordinary field for one
second. It closes the watch and removes the panel. Android normally
[removes the task](../../Android/Image/keyboard/README.md#closing-an-app-window)
when the panel closes. The runner keeps the [manager's accessibility
grant](../../Runtime/Accessibility/README.md#ownership) open and repeats
the check on the same port with a new display ID and a fresh watch. It
never types, reveals a password or stops a process. It uses adb only for
preflight and process IDs. The `fields` and `forms` cases also cover
Compose and WebView, which need launch extras.

Compare the two `panel-fields` rows. `initial_ordinary_masked` is the flag
before the runner moves focus on each panel. A temporary mask while the
password has focus can clear. After the move, expect `password_masked` and
`ordinary_readable` true and `ordinary_masked` false. If the latter is true
on the first panel, check whether it clears on the second. Either settled
mask fails the case after both samples. A changed fixture or guest service
PID makes the comparison inconclusive. Node IDs belong to each watch.
The report omits field contents. This checks the guest accessibility stream
without running VoiceOver.

## What the lock case demonstrates

The runner passes a random eight-digit PIN to a raw adb shell on stdin. The
shell checks for an empty credential again, registers cleanup before it sets
the PIN, and verifies the new PIN. It holds the PIN only while testing lock.
Closing stdin triggers cleanup even if the runner exits unexpectedly. The
shell also handles a lost adb connection. If cleanup cannot be confirmed,
discard the guest. A stopped VM or killed guest shell cannot run its trap.

This tests whether sharing pauses under a secure lock and resumes **after
the test credential is removed**. It does not exercise entering a PIN in
System UI. Android 17's `locksettings verify` checks a credential without
dismissing the secure screen. The runner uses `clear --old` with its own PIN
before `wm dismiss-keyguard`. The guest's fresh snapshot confirms resumption.

Android 17 source at `android-17.0.0_r2`

- [LockSettingsShellCommand.java, lines 127–169, 287–294, 326–333 and 368–404](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/locksettings/LockSettingsShellCommand.java#127) checks the current credential, sets a PIN, clears it and reports verification.
- [WindowManagerShellCommand.java, lines 444–446](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowManagerShellCommand.java#444) requests dismissal through the window manager.
- [adb client, lines 548–556](https://android.googlesource.com/platform/packages/modules/adb/+/refs/tags/android-17.0.0_r2/client/commandline.cpp#548) sends stdin closure. [adbd, lines 580–595 and 702–708](https://android.googlesource.com/platform/packages/modules/adb/+/refs/tags/android-17.0.0_r2/daemon/shell_service.cpp#580) closes raw input on EOF and signals the shell on disconnect.

## Accessibility tree details

Run this separate headless case before `service-off`. It uses the installed
lab APK and the same disposable guest as the seven cases.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases tree --allow-accessibility
```

The screen combines Android views and two Compose controls. Only the Compose
view uses French resources. The Android system language stays unchanged.
The runner checks the received snapshot for all of the following.

- The address heading carries both the pane and container titles.
- The 16,385-byte string arrives with 16,384 bytes and its own `truncated` flag.
- The postal code points to the visible label by ID and keeps its fallback
  label. Its separate error also comes first in help, before the tooltip.
- The switch and tab have their normal roles and the French descriptions
  `Changer` and `Onglet` from the pinned Compose version.
- The password has only bullets for its value and none of the new metadata.
- Two inline ranges after an emoji use UTF-16 offsets. The runner finds the
  matching custom actions by ID and activates the second link. The fixture
  changes a local text view to confirm it, without opening a browser.

Expect a `tree` event with `links` equal to 2, `activated` and `masked` true,
then a `complete` event. The report records checks and counts without saving
the field values. Add `--dry-run` to preview the steps offline.

After the link check, the runner opens two fresh watches on the same panel
under one accessibility grant.
Only the instrumented guest reads `log.tag.EmulatteLabLabels`. The runner
sets it to `without` to skip `getLabeledBy()`, then `with` to use the normal
reader. It checks the label ID disappears and returns, and restores the
previous property even if a check fails. Each watch measures its first
accepted snapshot on Android's elapsed clock, from reading windows through
encoding the tree, before socket writes. The `tree` event reports
`snapshot_without_labels_ns` and `snapshot_with_labels_ns` in nanoseconds.
One pair includes scheduling and cache effects. Repeat the case before
drawing conclusions about the cost of a lookup.

An unlabelled view needs no call into the app. Android starts with an
[undefined label ID](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/android/view/accessibility/AccessibilityNodeInfo.java#1142)
and [returns null locally](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/android/view/accessibility/AccessibilityNodeInfo.java#5899)
when the [view ID is undefined](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/android/view/accessibility/AccessibilityNodeInfo.java#5764).

## Sharing checks

These four headless checks run separately from the seven cases. Use the same
disposable development guest and run `service-off` last. It deliberately
revokes accessibility consent. Preview any command by adding `--dry-run`.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases swipe --allow-accessibility
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases install-locked --allow-accessibility --allow-temporary-pin --probe "$BUNDLE/EmulatteProbe.apk"
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases install-lock-pending --allow-accessibility --allow-temporary-pin --probe "$BUNDLE/EmulatteProbe.apk"
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases service-off --allow-accessibility
```

Between automatic fixture watches the runner waits for Android to turn off
the previous grant. It checks `a11y.status` every 100 ms while enabled, up
to `--timeout` (10 seconds by default). A revocation ends the case.

For both Compose variants, `revealed` disconnects with the ordinary field
focused, opens a fresh watch, then samples before moving focus again.
Compare the Android window numbers in the two `registration` rows. Wire
node IDs can repeat across sessions. Check every `clear-text` row, including
sequence 1, even if the following sample is masked. On a toggle timeout,
`uncached` in the fixture steps means the guest accepted an uncached read.

During the two Compose runs, `revealed` temporarily sets the lab trace
tag to `VERBOSE`. After each watch, look for a `mask` row for each masked
fixture node in each new snapshot. Match `watch`, `animated`, `seq` and
`node` to the sample. The row includes the node’s own `focused` flag.
The trace records no field text or keyboard dump. An older lab guest
without this trace cannot explain a mask.

| Field | Values |
| --- | --- |
| `source` | `signal` means Android reported a password flag or type. `saved` means a new mark appeared during this read. `remembered` means the mark already existed in this session. `carried` means it spans sessions. `overflow` means a wider store rule applied. `none` means the editor alone masked this read. |
| `editor` | `exact` means one focused window and field on the keyboard’s display. `ambiguous` means the keyboard could not identify a unique field. `fallback` means editor changes forced a read with all fields masked. `none` means the keyboard did not mask this field. |

A single ambiguous match cannot save a mark. A stale focus paired with
a new password editor can look exact and leave a mark. Look for `saved`
with `exact`, followed by `remembered` with `none`. An ordinary keyboard
type later cannot prove the text is safe. A revealed password can also
lose both password signals without changing its text.

The `unknown-display` rows in `fields` and `revealed` count password editor
reports while the authorised watch is open. Compare `unknown` with `reports`.
Each case fails if it receives no reports. Check that the matching lab guest
is installed, tracing is enabled and Emulatte Keyboard is active. Use just
one watch. A keyboard callback with no display cannot identify which panel
it belongs to.

The runner uses the APKs already installed on the guest. The install
commands in `--dry-run` are instructions for the operator. A newer fixture
paired with a guest that predates the `identity` trace cannot prove a
collision. Missing numbers are inconclusive even if the process changed.

Before the browser, `revealed` runs a synthetic sign-in twice. No account
or network sign-in is involved. Each run starts in a separate task. The
runner checks the password, clicks **Sign in** and waits for **Reopen**
in another process in the same task. Android kills the background fixture.
The runner checks its PID every 100 ms for up to `--timeout`. On **Reopen**
the app requires the saved task and a new PID before showing **Restored**.
The former password’s place now holds **Send**.

1. On the same watch, expect a `process-restart` row with `reconnect` false,
   `readable` true and an empty `masked` list. Compare `before` and `after`.
   The PID must change and the task, root and full source view numbers must
   match. A failure with “numbers differ, nothing proven” means the fixture
   did not reproduce the collision.
2. In the second run the runner reconnects while **Reopen** is showing.
   Expect the same number checks and a stale mark on **Send**. The
   `process-restart` row must show `reconnect` true, `readable` false and
   one masked node. Stop Sharing cannot discard a mark safely because a
   revealed password can still be on screen when sharing resumes.
3. The runner clicks **Restored** to remove the task from recent apps. It
   stops the fixture to reset the view counter and opens the same screen
   again. The `fresh-task` row must show a different task, unchanged root
   and view numbers, readable **Send** and no masked nodes.

If the sampled field or focus changes during a keyboard dump, automatic
cases record `sample-retry` and try again. The three attempts share one
`--timeout` (10 seconds by default). A lock, watch error or missing field
stops the sample. On timeout or continued changes the error gives the
number of dumps started, last sequence and focus. Manual `field` samples
still make one attempt.

Each sample reports `truncated`, `ordinary_masked` and
`since_first_snapshot_ms` (host monotonic time from the first snapshot
of this watch until sampling). An unavailable ordinary field gives
`null`. If both fields show bullets while the password has focus, the
keyboard match may be ambiguous. The sampled `inputType` belongs to
the current keyboard editor, which can change when focus moves.

A watch timeout reports the pending step, sequence, focus, visible field
IDs and bounds, password flags, truncation and the Reveal or Hide control.
For Compose and nested fixtures the JSON row also lists the latest fixture
steps on that display. A click followed by `hidden` means Compose applied
the change. Both `outer` and `inner` mean the fixture set both surface
packages. An empty trace is inconclusive. These observations omit app text.

- **swipe** requires user 0 without a credential or SIM lock. The runner
  reads the framework default and effective policy without changing either.
  The lab-only `SwipeLock` helper uses the shell's existing [power permission](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/Shell/AndroidManifest.xml#215)
  to [request a nonsecure keyguard](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/keyguard/KeyguardViewMediator.java#2713).
  If both values are true and the keyguard stays hidden, expect
  `swipe lock screen unreachable on this image: lock screen disabled by default`.
  That verdict says nothing about sharing. If a keyguard appears, the runner
  checks a new watch and a harmless action on a missing node, then dismisses
  the keyguard even on failure. Expect `sharing: paused` on swipe-enabled
  images. The stock image's first-boot exception can produce `sharing: allowed`
  on a forced nonsecure keyguard.

  For normal Swipe, both policy values must be false. On the stock
  image the [static overlay](../../Android/Image/overlay/EmulatteFrameworkOverlay/res/values/config.xml)
  sets the framework value to true. Without a credential Android
  [combines it with the stored disable bit](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/com/android/internal/widget/LockPatternUtils.java#742)
  using OR. [Settings shows None](https://android.googlesource.com/platform/packages/apps/Settings/+/android-17.0.0_r2/src/com/android/settings/password/ChooseLockGeneric.java#956)
  even after selecting Swipe. No user setting, system property or visible
  Mac window overrides that resource. The helper’s one-off `force_show`
  request leaves the policy unchanged.

  Cross-check on a disposable guest before running the headless case.
  Start with the display awake. Confirm user 0 and an empty credential,
  then open Android's security settings.

  ```sh
  adb -s "$SERIAL" shell am get-current-user
  adb -s "$SERIAL" shell locksettings verify --user 0
  adb -s "$SERIAL" shell am start -a android.settings.SECURITY_SETTINGS
  ```

  Open **Screen lock** and choose **Swipe** if offered. Record whether it
  was available. Read both values, sleep, wait for the display to turn off,
  then wake it and check the helper before touching the display.

  ```sh
  adb -s "$SERIAL" shell cmd overlay lookup --user 0 android android:bool/config_disableLockscreenByDefault
  adb -s "$SERIAL" shell locksettings get-disabled --user 0
  APK=$(adb -s "$SERIAL" shell pm path org.local.emulatte.guest | sed 's/^package://')
  adb -s "$SERIAL" shell input keyevent KEYCODE_SLEEP
  # Wait for the display to turn off.
  adb -s "$SERIAL" shell input keyevent KEYCODE_WAKEUP
  adb -s "$SERIAL" shell "CLASSPATH=$APK app_process / org.local.emulatte.guest.SwipeLock state"
  adb -s "$SERIAL" shell wm dismiss-keyguard
  adb -s "$SERIAL" shell locksettings verify --user 0
  ```

  Keep both booleans, the visible result, `hidden` or `swipe`, both
  credential checks and the headless case's JSON rows. A visible lock
  screen contradicts the stock assumption. Report it even if the helper
  disagrees or the automated case could not reproduce it.
- **install-locked** starts with a clean guest, sets a temporary PIN and
  locks Android. The install header must return `locked` without creating
  a session, opening a question or installing the probe.
- **install-lock-pending** starts on the same clean guest. It sends the probe
  before locking and waits for the install question on display 0. The session
  and question must stay open under the PIN lock without installing anything.
  After unlocking, the runner waits for the lock screen to disappear and
  the installer to have focus on display 0. It then presses Back and expects
  `aborted`. Both cases refuse to start with an open install question on any
  display. They remove any unexpected probe installation and fail if it happened.
- **service-off** requires an empty Android accessibility service list. The
  runner checks the idle and active switch, removes the sole bridge entry
  from Android Settings and checks the revoked event, changed revision and
  disabled grant. A stale connection must fail and leave the switch off.
  Expect `enabled: false`, `revoked: true` and `stale_refused: true`.
  The test does not restore consent. Discard the guest afterwards.

## Collect binaries on a builder

Use a clean checkout of the desired commit on Linux x86-64 with JDK 21,
Python 3, curl, unzip, the [guest build prerequisites](../../CONTRIBUTING.md)
and Android SDK platform 35 and build tools 35.0.0 under `ANDROID_HOME`.
The Android guest workflow runs the same collector and publishes the
`emulatte-lab` artifact. The Gradle distribution is pinned by SHA-256.
Keep the work folder private and outside the repository.

```sh
revision=$(env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy git rev-parse HEAD)
python3 -B Tests/Lab/collect.py "$revision" "$work"
(cd "$work/lab-$revision" && sha256sum -c SHA256SUMS)
```

Transfer only the contents of `$work/lab-$revision` to the Mac or an orphan
`lab/` branch. The collector never pushes. Each bundle has seven APKs, the
source commit, install instructions and checksums. Never publish the build
directory or its caches. The APK signing keys for standalone apps are local
to the build. The instrumented guest has the development platform signature.
The build applies the timing and mark patches only in a temporary source
directory. The instrumented guest uses this commit's bounded password store
and counts additions to it across sessions. It has the same 8,192-key window
and 65,536-record overall budgets as the guest in the source tree.
