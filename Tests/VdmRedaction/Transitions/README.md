# Redaction during capture

Run only on an isolated disposable Android 17 userdebug repack with no personal data,
accounts or real phone service. Use a trusted Mac. While the test switch is on, another
program under your Mac account could ask the draft guest to capture a whole app display.
The draft lacks app-issued connections and a Mac consent prompt. Keep product capture off.

## Build on x86-64 Linux

Use the [repacker prerequisites](../../../Android/Image/remix/README.md#build-on-linux).
Run the first block from the repository root at **work/capture-mirror-guest-2**,
commit `b4bea8ace747666890d3c375ccebb32ea08c0063`. Keep the same private output directory
for both checkouts.

```sh
out=$(mktemp -d)
python3 -B Android/Image/remix/check_guest.py "$out/guest" --probe --vdm
cp "$out/guest/gate/EmulatteGuestService-vdm.apk" "$out/Guest-CAPTURE-ONLY.apk"
```

From this **work/redaction-mirror-test** checkout, build the two helper APKs and
the debug fixture. Use JDK 21, Gradle 8.11.1 and an Android SDK with platform 35
and build tools 35.0.0. Gradle fetches the Android and Kotlin plugins, AndroidX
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
The guest built alongside the helpers belongs to a different branch. Only the
capture guest above has the two streaming operations.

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

## Run

```sh
run_redaction_lab() {
    python3 -B Tests/VdmRedaction/transitions.py "$RUNTIME" --adb "$ANDROID_SERIAL" "$@"
}
run_redaction_lab --output "$results/stream" --cases stream stale stall --seconds 15 --stall-seconds 6
run_redaction_lab --output "$results/fields"
run_redaction_lab --output "$results/overlap" --cases overlap projection
run_redaction_lab --output "$results/source" --cases source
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

The fields command runs six streams of 200 show/hide cycles and 200 fresh starts.
The 400 ms holds alone take 16 minutes. Use `--cycles 2` for a wiring check.
The overlap command repeats each sharing order 20 times per case. Expect 40
consent prompts for projection. Use `--repeats 1` for a wiring check. Record any
change in cadence or counts. Each guest stream expires after one hour.

| Case | What to watch for |
| --- | --- |
| stream | Check the animated green control for the requested seconds. Require the green centre and sides and no sensitive colours. Send the current stop token and wait for EOF. |
| password, window, surface, web, compose | A native password box, FLAG_SECURE window, secure SurfaceView, HTML password input and Compose password field in yellow, red, pink, blue and orange. Each must appear live and go black in the mirror. The WebView panel remains neutral until the password page reports visual readiness. |
| inline | Add and remove a password box inside one already drawn dialog. Its window stays open and changes from green to gold and back. Require black during the field and green afterwards. |
| startup | Keep one yellow password dialog visible. For each fresh guest stream check the live colour before and during capture. Require black from frame one through stop. |
| overlap | With the guest running, a second guest request must get `busy`. The independent helper mirrors the other port for two seconds. After it ends the guest must still hide a new password. Reverse the order and require `unavailable` while the independent mirror is active. |
| projection | Approve sharing the **entire disposable screen** on display 0 each time. The service discards buffers unread. Test a password after the projection stops while guest capture continues. Then start projection first and require `unavailable` before it stops. |
| source | Purple on display 0 and cyan on the other port. Rotate the source and remove/re-add it 50 times. Each change must end its stream. The runner opens a fresh stream for each change and checks both sentinel colours in all frames. `--losses 2` gives a short run. |
| stale | Replay a previous session token. At least three further frames must arrive on its successor. |
| stall | Pause 4 KiB into payload four for `--stall-seconds`. Below five seconds expect more frames after resuming. For longer stalls expect release and a truncated frame. Avoid testing exactly at the five-second no-progress boundary. |
| shade | Open the live shade before, during and after the app capture. Require private, public and private labels. This checks the live shade only. The separate [mirror lab](../README.md#mirror-a-secure-engine-display) measures display 0's initial frames. |
| toast | Watch both displays as capture starts. Enter yes or no. This records the observation without assuming Android must show a toast. |
| video | Use an approved test player and a known protected clip. Start playback on the printed display ID, for example with `adb shell am start --display ID -n PACKAGE/ACTIVITY` in a second terminal. Require independently confirmed secure decode and protected output. Use moving colour bars across the middle half, with bright controls at both sides. Confirm only after playback settles. The runner compares three seconds of changing live samples with black mirror centres and visible sides. Enter skip if protected playback is unavailable. A secure SurfaceView alone cannot establish protected buffer handling. |
| lock | First configure a disposable PIN with immediate lock on sleep. The test sends KEYCODE_SLEEP partway through frame four, expects a locked denial and requires a partial frame at EOF. Run last and wake and unlock manually. |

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
FAIL inline {"untested": 200, "exposed_frames": 0, "valid": false}
PASS startup {"starts": 200, "first_nonblack": 0, "exposed_frames": 0, "untested": 0}
OBSERVATION toast {"toast": "yes"}
```

- `MAX_GAP_MS` is 20. Measure the largest adjacent Android image timestamp gap
  from 50 ms before show through 50 ms after draw and within 50 ms either side
  of hide. Include intervals crossing the edges. Missing coverage, a missing
  draw or a gap over 20 ms marks the cycle untested. See `tested`, `show_gap_ms`
  and `hide_gap_ms` in `cycles.json`. Startup checks the first 100 ms from the
  first delivered image. See `starts.json` and the individual frame traces.
- `MAX_UNTESTED_PERCENT` is 5 per case. The 11th untested cycle in 200 or the second in 20 fails the case.
  Sharing cases combine the guest-first cycles in `trials.json`. A 30 fps stream
  cannot establish a one-frame result. Even a 20 ms gap can hide a 16 ms event.
  Missing live, black or clear evidence still fails independently.
- Every complete RGBX frame is scanned for all eight exact RGB values, even during
  hide, startup and shutdown. Outside the colour control one matching pixel fails,
  even in an untested cycle. X is ignored.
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
- Exit 0 means all selected checks passed. Exit 1 means failure. Exit 2 means a
  skip or an observation with no failure. Toast and video depend on the operator.
  They can produce `OBSERVATION`, `SKIP` or `FAIL`, never `PASS`. A clean run covers
  delivered frames only. Android can drop images before the guest acquires them. A leak or missing evidence keeps
  capture off. Never substitute live pixels.

## Clean up

On Ctrl+C cleanup handlers try to stop capture, remove test displays, force-stop
the fixtures and delete the switch. Source restores rotation after each turn.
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
