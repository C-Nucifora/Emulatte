# Emulatte lab tests

This standalone debug APK (`org.local.emulatte.lab`) runs only on development
images. It is never an image input. The release audit rejects the package even
if someone renames or signs the APK again.

| Fixture | Purpose |
| --- | --- |
| Native EditText, Compose BasicTextField and packaged WebView | Reveal and hide a synthetic password, compare focus and ordinary fields on sign-in and sign-up forms, start sharing with the password already visible, repeat with animation |
| Browser page | Run the same HTML in a separate browser through a temporary adb reverse forwarding rule |
| LazyColumn and web list | Scroll through 1,000 password inputs in five-row steps |
| Nested SurfaceControlViewHosts | Reach a native form two embedding levels below the app window |
| AudioActivity | Play a marked tone, silence, a sweep and sustained audio through the developer engine |
| Large tree and file worker | Pause a large snapshot and a write to the lab's zero-filled file during a PIN lock |

The only app permission is `android.permission.POST_NOTIFICATIONS`. The lock
case posts public synthetic notifications before, during and after lock.
The worker uses Android's document picker for access to `lab.bin`. It checks
the selected URI and never opens a Mac path. The web page uses no network
resources. WebView loads it from APK assets. The browser uses the same page
served on loopback by the runner.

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

From the repository root, set `IMAGES`, `BUNDLE` and `RESULTS` as above. Leave
the Mac's output device connected. The runner uses the existing
`AVO_VMM_MUTE=1` test switch to silence the Mac queue downstream of the tap.
Before launching, mute the selected Mac output and check its mute indicator.
The runner refuses to start the tone unless the engine logs that it received
`AVO_VMM_MUTE=1`. This confirms the switch only. A device can ignore queue volume.
The later `output-mute off` command affects the samples going into the tap
and leaves the Mac queue mute in place.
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

| Check | Expected result |
| --- | --- |
| Start | First non-silent buffer accepted by Core Audio within 2 seconds of the host launch request. This lab budget includes adb, activity startup and device opening |
| Opening | 48 kHz stereo S16, 1 kHz for two seconds. Peak 2,048 for the first 100 ms, then 4,096. A marker error over 8 ms fails, so losing one 1,024-frame period fails |
| Gap and sweep | Half a second of silence followed by a half-second sweep from 500 to 2,500 Hz. Check frequency near the beginning, middle and end. Opening recovery can shorten the sustained part of the first note |
| Gain and mute | At 6, 8, 10, 12 and 14 seconds request half, quarter, mute, unmute and unity. Check a second on both channels starting 500 ms after each reply. Mute must yield all zeroes. Unmute must restore quarter level |
| Steady tone | Starting two seconds after the final reply, compare 60 seconds of 997 Hz against one phase and amplitude fit per channel. A missing or repeated 1,024-frame period changes phase. Fail on a sample error above 8% of peak or over 100 ms between submissions |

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

Keep the JSON lines. The `appop` rows preserve the shell output and describe
what the boot script would do if it saw that output. `early-window-missed`
means adb first observed storage available or user 0 already unlocked.
`installer-evidence` includes the current user, script file context, filtered
logcat and kernel evidence, and the last observed init exit status. Init uses
a temporary `exec` service, so no persistent service status exists. A null
exit status means the record was unavailable. A zero exit can mean the script
skipped the write. `possible_denials` are shell or command denials without a
matching script path or PID. They need correlation with the init timestamps.
The runner neither clears the logs nor requests root.

Check `matches` against the samples. An early read error can precede a later
success. `still-default` after a successful exit could mean an unmatched
earlier response or a later reset. A UID override takes precedence over a
package entry. The probe cannot infer a person's answer from `deny`. Android
[changes default to deny before asking](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/PackageInstaller/src/com/android/packageinstaller/v2/model/InstallRepository.kt#1156).
[Only this time](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/PackageInstaller/src/com/android/packageinstaller/v2/model/InstallRepository.kt#1347)
authorises the current session. Both that choice and **Don't allow** can
leave the same persistent mode. Neither permits a future automatic grant.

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
- The 4,097-byte string arrives with 4,096 bytes and its own `truncated` flag.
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

These three headless checks run separately from the seven cases. Use the same
disposable development guest and run `service-off` last. It deliberately
revokes accessibility consent. Preview any command by adding `--dry-run`.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases swipe --allow-accessibility
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases install-locked --allow-accessibility --allow-temporary-pin --probe "$BUNDLE/EmulatteProbe.apk"
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases service-off --allow-accessibility
```

- **swipe** requires user 0 with no credential or SIM lock. The stock image
  normally disables swipe. The test guest alone includes `SwipeLock`, run
  by adb shell with its existing [power permission](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/Shell/AndroidManifest.xml#215).
  The helper asks Android to [force a nonsecure keyguard](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/keyguard/KeyguardViewMediator.java#2713).
  It checks the keyguard before and after a new watch and a harmless action
  on a nonexistent node. Expect `sharing: paused` on swipe-enabled images
  and `sharing: allowed` on the stock image because of the documented
  first-boot exception. The runner dismisses the screen even on failure.
- **install-locked** requires a clean stock guest with no probe, pending probe
  session or installer on display 0. It uses the same temporary PIN as the
  lock case, wakes Android without unlocking and sends the bundled probe
  through the guest install socket. It checks for an active install session
  and a display 0 installer activity while the package is absent, the socket
  is quiet and clipboard access remains locked. It closes the socket without
  confirming, checks abandonment and stops any remaining installer prompt.
  An unexpected probe installation triggers removal and fails the case.
  Expect `installed: false` and `abandoned: true`. This checks the pending
  decision and package state, not which pixels System UI draws.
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
`lab/` branch. The collector never pushes. Each bundle has five APKs, the
source commit, install instructions and checksums. Never publish the build
directory or its caches. The APK signing keys for standalone apps are local
to the build. The instrumented guest has the development platform signature.
The build applies the timing and mark patches only in a temporary source
directory. The instrumented guest uses this commit's bounded password store
and counts additions to it across sessions. It has the same 8,192-key window
and 65,536-record overall budgets as the guest in the source tree.
