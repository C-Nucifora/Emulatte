# Redaction during capture

Run only on an isolated disposable Android 17 userdebug repack with no personal data,
accounts or real phone service. Use a trusted Mac. While the test switch is on, another
program under your Mac account could ask the draft guest to capture a whole app display.
The draft lacks app-issued connections and a Mac consent prompt. Keep product capture off.

## Build on x86-64 Linux

Use the [repacker prerequisites](../../../Android/Image/remix/README.md#build-on-linux).
Run the first block from the repository root at **work/capture-mirror-guest-2**,
commit `fa2536144262da6a9ac9aa771327480857c38c62`. Keep the same private output directory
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
gradle --no-daemon -p Tests/VdmRedaction/Transitions assembleDebug
cp Tests/VdmRedaction/Transitions/build/outputs/apk/debug/Transitions-debug.apk "$out/"
(cd "$out" && sha256sum *.apk > SHA256SUMS)
```

Copy the four top-level APKs and SHA256SUMS privately to the Mac. The guest and
Mirror use the public development platform signer. Sensitive has a disposable
test key and Transitions uses a debug key. Never include any of these in a release.
The guest built alongside the helpers belongs to a different branch. Only the
capture guest above has the two streaming operations.

## Prepare the Mac and guest

Use Python 3.10 or later, adb on PATH and this checkout with Tests/Acceptance present.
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
adb shell pm grant --user 0 org.local.emulatte.sensitive android.permission.POST_NOTIFICATIONS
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
run_redaction_lab --output "$results/resume" --cases stall --stall-seconds 1
run_redaction_lab --output "$results/fields"
run_redaction_lab --output "$results/overlap" --cases overlap projection
run_redaction_lab --output "$results/source" --cases source
run_redaction_lab --output "$results/short" --cases shade toast
run_redaction_lab --output "$results/video" --cases video
run_redaction_lab --output "$results/lock" --cases lock
```

Each output path must be new. A headless engine with only display 0 is sufficient.
The client sends `display 1 720 1280 60` over `control.sock`, obtains the physical
ID and uniqueID from `displays`, launches Target with adb and sends `capture.frames`
over its own connection to `vsock.sock`. It closes the display on exit. The first
command checks throughput and stop behaviour. The fields command runs five streams of 200
show/hide cycles each. The fixture holds each state for 400 ms by default, about
13 minutes total before setup. For a short wiring check, add `--cycles 2`.
Use `--hold 800` if a slow WebView misses draws. Record any change in cadence.
A stream expires after one hour including startup.

| Case | What to watch for |
| --- | --- |
| stream | Check the animated green control for the requested seconds. Require the green centre and sides and no sensitive colours. Send the current stop token and wait for EOF. |
| password, window, surface, web, compose | A native password box, FLAG_SECURE window, secure SurfaceView, HTML password input and Compose password field in yellow, red, pink, blue and orange. Each must appear live and go black in the mirror. |
| overlap | Guest stream B starts first. A second guest session must get `busy`. The independent Mirror helper captures A on the other port for two seconds, then ends. B must still hide a newly shown password. |
| projection | Approve the fixture's Android prompt to share the **entire disposable screen** on display 0. The foreground service discards buffers unread. After a real projection and B overlap, the projection stops and B must hide a new password. |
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
PASS password {"frames": 9400, "fps": 58.4, "exposed_frames": 0, "cycles": 200, "live_shows": 200, "incomplete": 0, "first_black_ms_max": 41.2, "pss_kib_max": 53200, "commit_ms_max": 8.6}
FAIL web {"exposed_frames": 5, "colours": {"web": 5}}
```

- Every complete RGBX frame is scanned for all seven exact RGB values, even during
  hide, startup and shutdown. One matching pixel fails the case. X is ignored.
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
- Exit 0 means all selected checks passed, 1 means a failure and 2 means a skipped
  check without another failure. A clean run covers delivered frames only. Android
  can drop images before the guest acquires them. A leak or missing evidence keeps
  capture off. Never substitute live pixels.

## Clean up

After interruption, stop any active projection on display 0. Unlock user 0, close
the shade, remove any remaining test displays, then run the following.

```sh
adb shell settings delete global emulatte_lab_capture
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
