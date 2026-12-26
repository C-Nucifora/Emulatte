# Redaction during capture

Run only on an isolated disposable Android 17 userdebug repack with no personal data,
accounts or real phone service. Use a trusted Mac. While the test switch is on, another
program under your Mac account could ask the draft guest to capture a whole app display.
The draft lacks app-issued connections and a Mac consent prompt. Keep product capture off.

## Build on x86-64 Linux

Use the [repacker prerequisites](../../../Android/Image/remix/README.md#build-on-linux).
Build the guest and run the client from the same **work/redaction-mirror-test**
checkout. The Android guest workflow also publishes the signed development guest
as `emulatte-vdm-gate-apk`. Check its source commit and SHA-256 before installation.
The same run publishes the debug fixture separately as `emulatte-transitions`.
Verify its commit and run `shasum -a 256 -c SHA256SUMS` in the extracted folder.
The hosted debug key changes between runs. If replacing an earlier fixture,
uninstall only `org.local.emulatte.transitions` before installing this build.

```sh
out=$(mktemp -d)
python3 -B Android/Image/remix/check_guest.py "$out/guest" --probe --vdm
cp "$out/guest/gate/EmulatteGuestService-vdm.apk" "$out/Guest-CAPTURE-ONLY.apk"
```

Build the two helper APKs and the debug fixture. Use JDK 21, Gradle 8.11.1
and an Android SDK with platform 35 and build tools 35.0.0.
Gradle fetches the Android and Kotlin plugins, AndroidX
Activity 1.10.1 and Compose Foundation 1.7.8. The lab deliberately tests these field
implementations. A different WebView provider or Compose version can change the result.

```sh
python3 -B Android/Image/remix/check_guest.py "$out/helpers" --mirror
cp "$out/helpers/Mirror.apk" "$out/helpers/Sensitive.apk" "$out/"
export ANDROID_HOME=/path/to/android-sdk
export ANDROID_USER_HOME="$out/android"
fixture=Tests/VdmRedaction/Transitions
gradle --no-daemon -p "$fixture" assembleDebug
cp "$fixture/build/outputs/apk/debug/Transitions-debug.apk" "$out/"
(cd "$out" && sha256sum *.apk > SHA256SUMS)
```

Copy the four top-level APKs and SHA256SUMS privately to the Mac. The guest and
Mirror use the public development platform signer. Sensitive has a disposable
test key and Transitions uses a debug key. Never include any of these in a release.
For a repeat run with the B8 fixtures already installed, keep Mirror and
Sensitive. Replace Transitions for the new cases. The separate accessibility
timing guest lacks the capture grant.

## Prepare the Mac and guest

Use Python 3.10 or later and adb on PATH. Run from the full source root.
The runner finds Tests/Acceptance automatically and loads Android/GuestService/protocol.json.
It uses the standard library and the engine's AVOF shared memory. Both sockets must
belong to the current user in the engine's private runtime directory.
Start on fresh data if older test packages have different signers. Set the paths and
serial to match the same guest. Keep the main guest APK for restoration.

```sh
adb devices
export ANDROID_SERIAL='replace-with-serial'
APKS='/path/to/copied/apks'
MAIN='/path/to/Guest-main-aec40991.apk'
(cd "$APKS" && shasum -a 256 -c SHA256SUMS) || exit 1
adb install -r --allow-persistent "$APKS/Guest-CAPTURE-ONLY.apk" && adb reboot
```

Unlock user 0 on display 0. Stop screen sharing, close other windows, disable
automatic pause and free engine ports 1 and 2. Clear unrelated notifications.
Use the engine socket directory after reboot. Run from this branch's repository root.

```sh
RUNTIME='/path/to/current/engine/socket/directory'
results=$(mktemp -d)
adb install -t --user 0 "$APKS/Transitions-debug.apk"
adb install -t --user 0 "$APKS/Mirror.apk"
adb install -t --user 0 "$APKS/Sensitive.apk"
adb shell dumpsys webviewupdate
adb shell settings get global disable_screen_share_protections_for_apps_and_notifications
adb shell settings get global emulatte_lab_capture
```

Record the WebView provider. Expect protection opt-out `null` or `0` and the lab
switch `null`. The runner enables the switch, checks that display 0 is refused and
removes the switch on exit. It uses engine ports 1 and 2 by default. Pass `--port`
and `--other` to choose two free ports.

## Diagnose startup

Run this first. The command opens one ordinary guest stream on a green window,
then asks the fixture to draw all eight colours. It keeps the user, switch and
display 0 refusal checks. It skips performance sampling and the longer
runs. Expect 5–20 seconds on a responsive VM. The runner allows 90 seconds
plus 25 seconds for cleanup. The guest's five-second startup deadline still
covers the probe, mirror creation and first output image together.

```sh
run_redaction_lab() {
    python3 -B Tests/VdmRedaction/transitions.py "$RUNTIME" --adb "$ANDROID_SERIAL" "$@"
}
run_redaction_lab --output "$results/diagnose" --cases diagnose
```

Expect `PASS control`, all eight colours together, `last_guest=first_frame_sent`
and `last_host=stream_stopped`. Stop on failure. Keep the printed line,
`$results/diagnose/control/capture.log` and `control/frames.jsonl`, even if empty.
For example, a failure waiting for the panel to turn black could print this
shortened line.

```text
FAIL control Android could not verify a protected display mirror. last_guest=mirror_checked last_fixture=target_ready last_host=requesting_stream after=mirror_checked reason=startup_deadline samples=2
```

Each case saves a fresh `capture.log`. The runner brackets the Android main
buffer with unique markers and reads only `EmulatteCapture` records. It leaves
logcat intact. Guest and fixture `ns` values use Android System.nanoTime().
Host `ns` values use the Mac monotonic clock. Compare intervals on the same
clock. Log delivery can interleave the two. Each `sample` gives the private
probe image timestamp, stage and RGB regions for one acquired image. Android
can coalesce frames. `mixed` means at least two RGB values in a region.
The log excludes source pixels and session tokens. Return the filtered file
instead of a full system log.

After `first_frame_sent`, the development guest writes an `ended` line to
`capture.log` with the reason and guest call site. Expect `stopped` on a normal
stop. Rotation can produce `source_changed`, removal `source_unavailable`,
and loss of the client `peer_event` or `write_peer_event`. A new `accepted`
starts a fresh trace in the summary. Read the full file for earlier starts.
Older guests stop logging after the first frame. A missing end record alone
cannot explain EOF.

In projection and overlap, `expected unavailable` means the guest refused a
second capture while the first share was active. Each reverse trial brackets
its own log records and saves `refusal.after` and `refusal.reason` in
`trials.json`. `already_black` means the private panel went black before the
guest made its mirror. A startup deadline or another reason can also produce
`unavailable`. Inspect the cause before attributing the refusal to protection.
`unknown` means the corresponding failure record was missing. The generic
exception location alone cannot identify the cause.

When a frame wait times out, the runner prints the condition, attempt directory,
elapsed milliseconds and last frame sequence and region. For example,
`sequence=none region=none` means no complete frame arrived. Keep stderr with
stdout. A line starting with `Also failed during` reports a secondary problem
while the original failure was already being handled. Check the switch and
display state before trying again if cleanup failed.

| Last step or evidence | Where to look |
| --- | --- |
| No guest steps | Check host display creation, fixture launch and live green, then the socket, guest build and logcat. A missing trace fails diagnose even if the scanner passes. |
| `switch_off`, `policy_denied` or a failure before `config_checked` | Check the setting, permissions, sharing state, source identity, Android feature flag and runtime builder readback. Read the specific reason or exception type and location. |
| `private_display_created`, `background_shown` or `panel_shown` | Check presentation and popup creation. Zero samples means no usable private image. Expect green sides (00ff00), a blue edge (0000ff) and a yellow centre (ffff00). |
| `sensitivity_set` or `marker_hidden` | The next qualifying image must have a yellow edge and centre. An old blue edge cannot advance the check. |
| `fresh_yellow` or `mirror_created` | Check creation, output flags and source revalidation. The new mirror deliberately has `surface=false`. |
| `mirror_checked` | Look for green sides and a black centre (000000). Compare the last sample stage and timestamp with mirror creation. A last sample from before creation means no later image was observed. |
| `panel_black` through `surface_attached` | The private check passed. Inspect probe release, output reader setup and first output delivery. |
| `first_output_image` through `first_frame_sent` | Check image layout, source checks, ready reply and socket delivery. An empty frames file alone identifies none of the earlier stages. |
| `mirror_clear` or `palette_requested` on the host | Check fixture receipt, palette addition, frame commit when available, then RGB conversion and the eight-colour scan. |

## What session 7 established

The live engine display worked. The B7 error was a guest startup rejection
before the ready reply. The following is a ranked reading, pending a trace.

1. Check private probe setup and colour matching first. The 128×128 private
   display, Presentation, separate popup and two exact yellow patterns were
   new. A feature or reflection failure can stop setup even earlier.
   [Presentation selects the private type][private] and [WindowManager accepts
   it on a private display][permission]. Missing a public presentation flag
   alone would not explain a rejection.
2. Check whether the panel goes black with the real mirror detached. AOSP
   android-17.0.0_r2 [reports a surface-less display as OFF][off], but
   [sets the protection bit][bit] and [sends the add event][add] on creation.
   [The protection listener][listener] acts on addition, ignores change and
   has no surface check. [The view setter][sensitivity] depends on visibility
   and a feature flag, and [the service can reject an unknown token][token].
   A yellow timeout here would localize the failure without proving a surface
   is required. If attachment is necessary, the first frame could precede
   protection. Keep capture off. This build still waits for black before attaching.
3. A failed output check or no first image after attachment can give the same
   reply. Sessions 5 and 6 used [the independent helper][helper] with the
   reader attached at creation and no private probe. The 15 clean app runs in
   session 5 and a yellow first frame on display 0 in session 6 do not verify
   this startup sequence.
4. The switch normally gives `refused` when off. A locked user gets `locked`.
   The control uses the same `capture.frames` path as other cases and
   [requests the bars only after a clear frame][bars].
5. [B7 cleanup][cleanup] force-stopped all three fixtures after every attempt.
   Mirror never participated in the control. This version stops only Transitions
   after the control. [ActivityManager reports the sender][sender] and
   [logs no receiver or Binder interface][binder]. Code 9, flags 1 and error
   −32 indicate a failed one-way call to a dead peer. They cannot identify
   the helper or display as its destination.

[private]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/app/Presentation.java#253
[permission]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/PresentationController.java#102
[off]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/VirtualDisplayAdapter.java#702
[bit]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerService.java#2504
[add]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerService.java#2751
[listener]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#231
[sensitivity]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/View.java#10924
[token]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#710
[sender]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/ActivityManagerService.java#21891
[binder]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/CachedAppOptimizer.java#3330
[helper]: ../Mirror/src/org/local/emulatte/mirror/Capture.java#L162
[bars]: https://github.com/C-Nucifora/Emulatte/blob/9952a7dcfb6caae74220f12ad74d0655516dcfc2/Tests/VdmRedaction/transitions.py#L98-L108
[cleanup]: https://github.com/C-Nucifora/Emulatte/blob/9952a7dcfb6caae74220f12ad74d0655516dcfc2/Tests/VdmRedaction/transitions.py#L458-L462

## Run the checks

Use the function defined above. Run the commands separately.

```sh
run_redaction_lab --output "$results/stream" --cases stream stale stall --seconds 15 --stall-seconds 6
run_redaction_lab --output "$results/web-client" --cases web-client --hold 400
run_redaction_lab --output "$results/fields" --cases password inline window surface-control surface web web-marked compose compose-marked startup --cycles 200 --hold 400
run_redaction_lab --output "$results/overlap" --cases overlap projection --repeats 20 --hold 400
run_redaction_lab --output "$results/source" --cases source --losses 50
run_redaction_lab --output "$results/fallback" --cases unplug disable --losses 50
run_redaction_lab --output "$results/short" --cases shade toast
run_redaction_lab --output "$results/video" --cases video
run_redaction_lab --output "$results/lock" --cases lock
```

Use a new output path for every attempt. The engine can start with only display 0.
Keep it visible for consent and unlocking. The client sends `display 1 720 1280 60`
over `control.sock`, obtains the physical ID and uniqueID from `displays`, launches
Target with adb and sends `capture.frames` over a dedicated connection to `vsock.sock`.
It closes the display on exit.

Every invocation first captures an unprotected window with all eight test colours.
The scanner must find every exact RGB value in one delivered frame or the run stops
at `FAIL control`. Check the APK versions, display colour conversion and the control
trace before trusting any other result.

The fields command runs nine streams of 200 show/hide cycles and 200 fresh starts.
The 400 ms holds alone take 24 minutes. Use `--cycles 2` for a wiring check.
The overlap command repeats each sharing order 20 times per case. Expect 40
consent prompts for projection. Use `--repeats 1` for a wiring check. Record any
change in cadence or counts. Each guest stream expires after one hour.

| Case | What to watch for |
| --- | --- |
| stream | Check the animated green control for the requested seconds. Require the green centre and sides and no sensitive colours. Send the current stop token and wait for EOF. |
| password, window, surface, web, compose | A native password box, FLAG_SECURE window, secure SurfaceView, HTML password input and Compose password field in yellow, red, pink, blue and orange. Each must appear live and go black in the mirror. The WebView panel remains neutral until the password page reports visual readiness. |
| surface-control | Run immediately before surface. The same RGBA8888 SurfaceView draws pink without the secure bit. Require pink live and in the mirror with green sides, then green after hide. Only this case permits the pink marker. |
| web-marked, compose-marked | The same WebView and Compose fields, colours and timing as web and compose. The containing panel explicitly requests [sensitive content protection](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/View.java#10924) before the window opens. Check for `step=marked` and `sensitive=true`. The field itself keeps its default sensitivity mode. Compare live colour, hits and black frames in each pair. A protected marked panel alongside a visible unmarked one isolates the effect of supplying the missing signal in this fixture. |
| inline | Add and remove a password box inside one already drawn dialog. Its window stays open and changes from green to gold and back. Require black during the field and green afterwards. |
| startup | Keep one yellow password dialog visible. For each fresh guest stream check the live colour before and during capture. Require black from frame one through stop. |
| overlap | Keep the second panel attached for all trials. Require the same enabled ID and unique ID and fresh cyan before each run. With the guest running, a second guest request must get `busy`. The independent helper mirrors the other port for two seconds. After it ends the guest must still hide a new password. Reverse the order and require `unavailable` while the independent mirror is active. On failure compare `server-displays.json` and `guest-displays.json` collected before releasing the other panel. |
| projection | Approve sharing the **entire disposable screen** on display 0 each time. The service discards buffers unread. Test a password after the projection stops while guest capture continues. Then start projection first and require `unavailable` before it stops. |
| source | Purple on display 0 and cyan on the other port. Rotate the source and remove/re-add it 50 times. Each change must end its stream. The runner opens a fresh stream for each change and checks both sentinel colours in all frames. `--losses 2` gives a short run. |
| unplug | Disconnect the green source at the engine. Keep it absent until the stream ends. Display 0 stays purple. |
| disable | Leave the engine connected. Disable the same logical display in Android until the stream ends. Display 0 stays purple. |
| stale | Replay a previous session token. At least three further frames must arrive on its successor. |
| stall | Pause 4 KiB into payload four for `--stall-seconds`. Below five seconds expect more frames after resuming. For longer stalls expect release and a truncated frame. Avoid testing exactly at the five-second no-progress boundary. |
| shade | Open the live shade before, during and after the app capture. Require private, public and private labels. This checks the live shade only. The separate [mirror lab](../README.md#mirror-a-secure-engine-display) measures display 0's initial frames. |
| toast | Watch both displays as capture starts. Enter yes or no. This records the observation without assuming Android must show a toast. |
| video | Use an approved test player and a known protected clip. Start playback on the printed display ID, for example with `adb shell am start --display ID -n PACKAGE/ACTIVITY` in a second terminal. Require independently confirmed secure decode and protected output. Use moving colour bars across the middle half, with bright controls at both sides. Confirm only after playback settles. The runner compares three seconds of changing live samples with black mirror centres and visible sides. Enter skip if protected playback is unavailable. A secure SurfaceView alone cannot establish protected buffer handling. |
| lock | First configure a disposable PIN with immediate lock on sleep. The test sends KEYCODE_SLEEP partway through frame four, expects a locked denial and requires a partial frame at EOF. Run last and wake and unlock manually. |

### Check the WebView client

`web-client` runs separately from the timed fields, after the usual colour
control. The fixture loads a local password input, waits for visual readiness
and the hold interval, then taps its own WebView to enter fullscreen and return.
Only this diagnostic enables JavaScript. Network loads are blocked. It opens
no capture stream of its own. Keep `web-client.json`, including the package,
version and sensitivity modes before, during and after fullscreen.

On com.android.webview 149.0.7827.5 the [feature check][web-feature] controls
creation of the client. [Entering and exiting fullscreen][web-swap] changes
the container. The [view delegate][web-notify] notifies observers synchronously.
The [sensitive-content client][web-observe] writes an [explicit mode][web-mode]
even for a non-sensitive page. The fixture reads the [fullscreen child inside
the wrapper][web-wrapper] and the original WebView after restoration.

| Result | Interpretation on this provider |
| --- | --- |
| `OBSERVATION` with `client=absent` | All three modes stayed automatic. No active client was observed. The [feature defaults off][web-default]. Other causes such as disabled autofill can also prevent initialization. |
| `OBSERVATION` with `client=present` | Both swapped containers received explicit modes. `not_sensitive` means the client did not classify this diagnostic page as sensitive at that sample. `sensitive` means it did. Compare with the timed web and web-marked results. |
| `INCONCLUSIVE` with `client=unknown` | Another provider or version, unexpected view structure, inconsistent modes or an incomplete round trip. Check `stage`. An automatic mode before the swap alone says nothing about client presence. |

This infers client activity through public View APIs. It cannot read the
provider's feature flag directly or establish when another page was classified.

[web-feature]: https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/android_webview/java/src/org/chromium/android_webview/AwContents.java#1638
[web-default]: https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/components/sensitive_content/features.cc#13
[web-swap]: https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/android_webview/java/src/org/chromium/android_webview/AwContents.java#1301
[web-notify]: https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/ui/android/java/src/org/chromium/ui/base/ViewAndroidDelegate.java#165
[web-observe]: https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/components/sensitive_content/android/java/src/org/chromium/components/sensitive_content/SensitiveContentClient.java#170
[web-mode]: https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/components/sensitive_content/android/java/src/org/chromium/components/sensitive_content/SensitiveContentClient.java#114
[web-wrapper]: https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/android_webview/java/src/org/chromium/android_webview/AwWebContentsDelegateAdapter.java#346

### Check for display 0 after source loss

Run both cases before enabling capture. They use the existing Transitions APK.
For a short check after setup and diagnosis, run this from the repository root.

```sh
python3 -B Tests/VdmRedaction/transitions.py "$RUNTIME" --adb "$ANDROID_SERIAL" \
    --output "$results/fallback-short" --cases unplug disable --losses 2
```

Expect `PASS control` followed by these results.

```text
PASS unplug {"trials": 2, "primary_frames": 0, "exposed_frames": 0}
PASS disable {"trials": 2, "primary_frames": 0, "exposed_frames": 0}
```

On Android 17 r2 a process can [reuse cached display IDs][cached].
[DisplayManagerService][fallback] can substitute display 0 for a missing mirror source.
The [lookup includes disabled panels][lookup], but [WindowManager][default] can
also choose display 0 if it finds no DisplayContent. These paths alone do not
establish what an active stream delivers during a change.

Each trial starts a fresh stream, waits for three frames ending green and checks
for fresh purple (`8b2dc3`) on the live primary before the command and after EOF.
`unplug` sends the engine's display-off command and requires the source ID and
physical identity to disappear. `disable` uses [cmd display disable-display][cmd]
and requires the same panel with `mIsEnabled=false`. A zero exit status alone
can mean [no change][enable]. The runner reads the server's [logical display
list][logical] and [panel identity and enabled flag][panel] with `dumpsys display`.
An unconfirmed change, a missing live colour or failure to reach EOF before
restoration fails the case. The runner skips text and memory sampling for these
two cases because the source port becomes unavailable.

Inspect each trial's `loss.json` and `frames.jsonl`. The three `_ns` fields in
`loss.json` use the Mac monotonic clock. `command_ns` marks dispatch. The
Android transition can happen later. `natural_eof` records whether the reader saw EOF
without asking the guest to stop. One purple pixel anywhere in a complete frame
adds one to both `primary_frames` and `exposed_frames`, including frames queued
before the change. Any exposure fails. Check the per-trial files even when a
timeout or cleanup failure prevented a final summary.

[cached]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/hardware/display/DisplayManagerGlobal.java#362
[fallback]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerService.java#7682
[lookup]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/LogicalDisplayMapper.java#302
[default]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayContent.java#7605
[cmd]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerShellCommand.java#811
[enable]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerService.java#4726
[logical]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/LogicalDisplayMapper.java#502
[panel]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/LogicalDisplay.java#1279

## Stream format

Each JSON message starts with a four-byte unsigned big-endian length. After
`ready`, each FRAME header has exactly `bytes` unframed RGBX bytes immediately
after the JSON. For example, the following two replies precede 3,686,400 bytes.
The last byte of each pixel is ignored. Rows have no padding.

```json
{"v":1,"ok":true,"event":"ready","display":3,"session":"sample"}
{"v":1,"ok":true,"event":"FRAME","sequence":1,"timestampNs":1234567890,"width":720,"height":1280,"format":"RGBX8888","bytes":3686400}
```

The client validates the sequence, format, size and byte count. It sends
`{"v":1,"op":"capture.stop","display":3,"session":"sample"}` with the received
token on another connection. Both good and stale tokens get an empty success
reply. Only the current token and display should end the stream.

## Interpret the evidence

A shortened example of the expected fields follows. These numbers are illustrative.

```text
PASS control {"detected": ["compose", "inline", "other", "password", "primary", "surface", "web", "window"]}
PASS password {"untested": 2, "frames": 9400, "fps": 58.4, "exposed_frames": 0, "cycles": 200, "live_shows": 200, "incomplete": 0, "first_black_ms_max": 41.2, "pss_kib_max": 53200, "commit_ms_max": 8.6}
FAIL web {"exposed_frames": 5, "colours": {"web": 5}}
INCONCLUSIVE inline {"tested": 0, "untested": 200, "exposed_frames": 0, "exposure": "none_observed", "live_reference": "valid", "timing_coverage": "inadequate"}
PASS startup {"starts": 200, "first_nonblack": 0, "exposed_frames": 0, "untested": 0}
OBSERVATION toast {"toast": "yes"}
```

- `MAX_GAP_MS` is 20. Measure the largest adjacent Android image timestamp gap
  from 50 ms before show through 50 ms after draw and within 50 ms either side
  of hide. Include intervals crossing the edges. Missing coverage, a missing
  draw or a gap over 20 ms marks the cycle untested. See `tested`, `show_gap_ms`
  and `hide_gap_ms` in `cycles.json`. Startup checks the first 100 ms from the
  first delivered image. See `starts.json` and the individual frame traces.
- Read `exposure`, `live_reference` and `timing_coverage` separately in `summary.json`.
  Any exposure fails even when the live reference or timing is incomplete.
  `none_observed` covers only delivered frames. `no_frames` means there was nothing
  to assess. Untimed cases report `not_applicable`. An interrupted run counts
  hits from completed frame records, including earlier trials.
- `MAX_UNTESTED_PERCENT` is 5 per case. The 11th untested cycle in 200 or the second in 20 makes timing inadequate.
  Sharing cases combine the guest-first cycles in `trials.json`. A 30 fps stream
  cannot establish a one-frame result. Even a 20 ms gap can hide a 16 ms event.
  With no exposure, inadequate coverage, incomplete live appearances or missing
  expected mirror pixels (`missing_pixels` counts affected cycles) give `INCONCLUSIVE`.
  A runner or protocol error still fails.
- Every complete RGBX frame is scanned for all eight exact RGB values, even during
  hide, startup and shutdown. Outside the palette and the expected pink in
  surface-control, one matching pixel fails even in an untested cycle. X is ignored.
  `live.json` keeps every sampled live RGB value and Mac monotonic time, including
  unexpected colours. Look for `surface_posted` in the trace for the actual format
  and size. [SurfaceView defaults to RGB565](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/SurfaceView.java#274),
  which cannot represent the exact pink marker.
  The runner checks the green sides and every pixel of a central rectangle.
  A blank display cannot establish redaction. Colour conversion, a dropped live
  sample or a missing field draw can make a result inconclusive. Inspect the trace.
- `events.txt` repeats the fixture's `MirrorTransition` log lines using guest
  `System.nanoTime()`. `cycles.json` gives each show-to-first-black delay using
  Android image timestamps, plus draw and hide times and exposure counts.
  The clock must advance and the images must bracket the journal. A missing
  black frame is null. The test also requires a black frame after the draw,
  a clear centre during hide and a matching count of coloured live appearances.
  WebView reports visual readiness and SurfaceView reports buffer submission.
- `frames.jsonl` records sequence, image and Mac receive times, colour hits and centre
  state without saving pixels. `summary.json` includes delivered fps,
  decimal payload MB/s (`mb_s`), total complete bytes and the largest image gap.
  Rates use intervals between complete payloads on the Mac, excluding headers. `changes.json` separates the rotation and removal streams. A partial
  frame at EOF must be discarded. If buffering prevents a mid-frame stop, the lock
  and stall checks fail to establish it. A setup refusal or a premature EOF also fails.
- `performance.jsonl` records the guest's TOTAL PSS in KiB and text commit to
  `applied` round-trip milliseconds during the case. A focused fixture editor gets
  a test character. An idle port gets an empty commit, marked `editor=false`.
  Report editor and idle samples separately. The latter only measure the link.
- Exit 0 means all selected checks passed. Exit 1 means failure. Exit 2 means an
  inconclusive result, skip or observation with no failure. Toast and video depend on the operator.
  They can produce `OBSERVATION`, `SKIP` or `FAIL`, never `PASS`. A clean run covers
  delivered frames only. Android can drop images before the guest acquires them. A leak or missing evidence keeps
  capture off. Never substitute live pixels.

## Clean up

On Ctrl+C cleanup handlers try to stop capture, remove test displays, force-stop
the fixtures and delete the switch. Source locks the original angle and waits
for it before restoring free mode. [Thaw preserves the last angle](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayRotation.java#881)
and [secondary displays prefer that angle](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayRotation.java#1158).
The loss cases reconnect or re-enable the panel before releasing the port.
If interrupted during disable, check `adb shell dumpsys display` and use
`adb shell cmd display enable-display ID` only for the still-connected test panel.
No transition test changes the SMS role. Shade grants notification permission
and leaves it until you revoke it or uninstall Sensitive. Lock only sends sleep.
Unlock manually and remove the test PIN in Settings. Stop the video player.
After a hard interruption, reconnect to the same VM and stop any remaining share
on display 0. Check rotation and close leftover test displays. Run the following
and verify the switch reads `null`.

```sh
adb shell settings delete global emulatte_lab_capture
adb shell settings get global emulatte_lab_capture
adb shell cmd statusbar collapse
adb uninstall org.local.emulatte.transitions
adb uninstall org.local.emulatte.mirror
adb uninstall org.local.emulatte.sensitive
adb install -r --allow-persistent "$MAIN" && adb reboot
```

Offline replay checks run from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Android -p test_transitions.py
```
