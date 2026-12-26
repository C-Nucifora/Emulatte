# Capture transition lab B8

Use a trusted Mac and a disposable Android 17 userdebug repack with a preinstalled,
test-signed Emulatte guest. Start with fresh user 0 data and no accounts, personal
content or phone service. Keep these test builds out of release images. While the
lab switch is on, any process under the same Mac account could request a capture
of an entire app display without a Mac consent prompt.

## Files

| APK | Source commit | Signing key |
| --- | --- | --- |
| Guest-CAPTURE-ONLY-6f1259c3.apk | `6f1259c3e2bb8e374e6a9f2070e0817cf6bb4bc3` | AOSP public platform test key |
| Mirror.apk | `f6b105c15851851b2d42192409f76496b41a774a` | AOSP public platform test key |
| Sensitive.apk | `f6b105c15851851b2d42192409f76496b41a774a` | Disposable RSA test key, CN=Emulatte Sensitive |
| Transitions-debug.apk | `f6b105c15851851b2d42192409f76496b41a774a` | Gradle debug key, CN=Android Debug |

The guest comes from `work/capture-mirror-guest-2`. The three test APKs come from
`work/redaction-mirror-test`. Use all four files from this revision together.
B8 adds startup traces to the guest and Transitions. SHA256SUMS covers the four
APKs. No private keys are included.

## Set up the Mac and install

Keep this folder separate from the full Emulatte source checkout at
`f6b105c15851851b2d42192409f76496b41a774a`. Run the commands in one interactive
Terminal session from the source root. Use Python 3.10 or later, adb on PATH and
macOS shasum. The runner finds Tests/Acceptance beside Tests/VdmRedaction and
reads Android/GuestService/protocol.json at import. It needs no PYTHONPATH,
pip packages, JDK, Gradle or SDK build tools.

Have the original test-signed main guest APK ready for rollback. Replace the serial
and absolute paths below. Stop on a failed check or install. If you installed the
previous B7 bundle on this disposable guest, first run the three fixture uninstall
commands at the end of this file. The disposable and debug keys have changed.

```sh
adb devices
export ANDROID_SERIAL='replace-with-serial'
APKS='/path/to/lab-apks-b8'
MAIN='/path/to/Guest-main-aec40991.apk'
(cd "$APKS" && shasum -a 256 -c SHA256SUMS) || exit 1
test -r "$MAIN" || exit 1
adb install -r --allow-persistent "$APKS/Guest-CAPTURE-ONLY-6f1259c3.apk" && adb reboot
```

Unlock user 0 on display 0. Stop screen sharing, disable automatic pause, clear
unrelated notifications and close other app windows and engine clients. Keep the
engine running with display 0 and free ports 1 and 2. Use the current runtime
directory for this same VM after reboot. The directory must be private (mode
0700) and owned by the Mac user running the engine and Python. The engine must
provide AVOF frames through POSIX shared memory. You need to see and interact
with display 0 for consent and unlocking, and see both displays for the toast.

```sh
RUNTIME='/path/to/current/engine/runtime'
test -S "$RUNTIME/control.sock" && test -S "$RUNTIME/vsock.sock" || exit 1
adb install -t --user 0 "$APKS/Transitions-debug.apk"
adb install -t --user 0 "$APKS/Mirror.apk"
adb install -t --user 0 "$APKS/Sensitive.apk"
adb shell dumpsys webviewupdate
adb shell settings get global disable_screen_share_protections_for_apps_and_notifications
adb shell settings get global emulatte_lab_capture
```

Record the WebView provider. Expect the protection opt-out to be `null` or `0`.
The lab switch must be **null** before every run. The runner refuses even a stored
`0`. It sets the switch to `1`, checks that capture of display 0 is refused and
deletes the switch on exit. The global setting survives reboot.

For manual testing only, enable with `adb shell settings put global emulatte_lab_capture 1`.
Turn it off with `adb shell settings delete global emulatte_lab_capture` and check
that `adb shell settings get global emulatte_lab_capture` prints `null`.

## Diagnose startup

Define the function once. Run each command separately in order, using a new output
directory for each attempt. Keep the results private. Times are estimates
for a responsive VM. Each capture expires after one hour. Each command starts
with the same positive control. Require `PASS control` with all eight unprotected
colours together in a single guest frame. A failed control stops the run.

```sh
results=$(mktemp -d)
run_redaction_lab() {
    python3 -B Tests/VdmRedaction/transitions.py "$RUNTIME" --adb "$ANDROID_SERIAL" "$@"
}
run_redaction_lab --output "$results/diagnose" --cases diagnose
```

**Run diagnose first and stop on failure.** Allow 5–20 seconds on a responsive
VM. The deadline is 90 seconds plus 25 seconds for cleanup. The guest keeps
its five-second startup deadline. This command needs no operator input after
unlock. It runs just the self-check and colour control. Only the guest and
Transitions participate. It leaves performance sampling off. Expect
`PASS control`, `last_guest=first_frame_sent` and `last_host=stream_stopped`.

If it fails, return the printed failure, GPU mode and the filtered files
`$results/diagnose/control/capture.log` and
`$results/diagnose/control/frames.jsonl` even if empty. Avoid sharing an
unfiltered logcat dump. An illustrative shortened failure follows.

```text
FAIL control Android could not verify a protected display mirror. last_guest=mirror_checked last_fixture=target_ready last_host=requesting_stream after=mirror_checked reason=startup_deadline samples=2
```

Each case records fresh `EmulatteCapture` lines plus host steps in capture.log.
Guest and fixture times use Android monotonic nanoseconds. Host times are on
the Mac clock. Compare times on the same clock only. Samples cover acquired
images of a private 128×128 test display. Expect green sides, a yellow centre
and a blue edge, then a yellow edge after sensitivity is set. After
`mirror_checked` look for a black centre with green sides. A timeout there
with no new image is different from a new image that still shows yellow.
Check the sample stage and timestamp. The real mirror gets its surface
only after `panel_black`. A failure at `surface_attached` points to output
delivery. If the guest steps are missing, check the matching B8 builds,
logcat and the last host step. See Tests/VdmRedaction/Transitions/README.md
in the source checkout for the full list of steps.

## Seven runs

| Run | Allow | What to do or expect |
| --- | --- | --- |
| stream | 30–60 s | Measure 15 s of throughput, try a stale stop token, then stall the reader for 6 s. |
| fields | 18–25 min | Six sets of 200 show/hide cycles, including a password field in a window that stays open. The holds alone take 16 min. Then start 200 fresh guest captures over an already visible password. |
| overlap | 6–15 min with prompt responses | Repeat each order 20 times with the independent mirror and with MediaProjection. Approve sharing the entire disposable screen on display 0 each time. Expect 40 prompts, each with a 60 s deadline. Slow responses can add up to 40 min. |
| source | 3–10 min | Expect 50 rotations and 50 removal and reattachment cycles. Each change uses a fresh stream. |
| short | 10–45 s plus operator time | Verify private, public, private shade labels. Watch both displays and answer yes, no or unknown at the toast prompt. |
| video | Player setup plus 3 s of sampling | In a second terminal, start an approved protected clip on the printed display ID. Confirm secure decode and protected output independently. Keep moving colour bars in the middle half and bright controls at both sides. Enter skip if unavailable. |
| lock | 5–20 s plus PIN setup and unlock | Run last. First set a disposable PIN in Android Settings and enable immediate locking on sleep. The runner sends KEYCODE_SLEEP during frame four. Wake and unlock manually. |

```sh
run_redaction_lab --output "$results/stream" --cases stream stale stall --seconds 15 --stall-seconds 6
run_redaction_lab --output "$results/fields"
run_redaction_lab --output "$results/overlap" --cases overlap projection
run_redaction_lab --output "$results/source" --cases source
run_redaction_lab --output "$results/short" --cases shade toast
run_redaction_lab --output "$results/video" --cases video
run_redaction_lab --output "$results/lock" --cases lock
```

For video, the player and clip are separate lab prerequisites. Use the same serial
in the second terminal, for example `adb -s SERIAL shell am start --display ID -n PACKAGE/ACTIVITY`.
Stop the player afterwards.

## Read the results

- A single matching pixel outside the control fails the case, even in an untested
  cycle. Expect `exposed_frames=0`, a black centre and visible green sides. The
  WebView marker starts once the local password page is ready to draw.
- A gap over 20 ms in Android image timestamps makes a cycle untested. The
  runner checks from 50 ms before show to 50 ms after draw and 50 ms either
  side of hide. Look for `tested`, `show_gap_ms` and `hide_gap_ms` in cycles.json.
  More than 5% untested fails each case. At least 190 of 200 or 19 of 20 must
  have sufficient coverage. Missing live, black or clear evidence still fails.
  A 20 ms interval can hide a shorter exposure. Keep the raw timing traces.
- In starts.json every stream must begin black and stay black. The same gap
  threshold applies during the first 100 ms from the first delivered frame.
  Expect `first_nonblack=0` in the startup summary.
- In trials.json the guest must still hide a new password after the other share
  stops. With the other share already active the guest must return `unavailable`.
  A second simultaneous guest request must return `busy`.
- Exit 0 means all selected checks passed. Exit 1 means failure. Exit 2 means a
  skip or an observation with no failures. Toast and video rely on the operator.
  Expect `OBSERVATION` for usable results and `SKIP` for missing evidence. Neither
  counts as a pass. Keep the per-case summaries and traces private. Product
  capture stays off.

## State and recovery

- **All runs** create temporary engine displays and enable the switch. On normal
  exit or a single Ctrl+C, cleanup handlers try to stop active streams, close
  connections, turn off the test displays, force-stop the fixtures and
  delete and verify the switch. Control cleanup stops only Transitions.
  Allow cleanup to finish. No run changes the SMS
  role. Only the separate OTP test in mirror.py requests it.
- **Stream and fields** need no further device restoration. **Overlap** stops each
  projection. If interrupted, stop any remaining share from Android System UI.
- **Source** reads the original user rotation before each turn and restores it in
  a finally block. If interrupted during cleanup, check the affected test display
  with `adb shell wm user-rotation -d ID`. Restore its prior `free` or `lock N`
  value before removing it if it still exists.
- **Short** prints the previous notification grant and grants POST_NOTIFICATIONS to
  Sensitive. It collapses the shade but leaves the grant in place. Uninstall below
  to remove it. If keeping the fixture and it was previously denied, run
  `adb shell pm revoke --user 0 org.local.emulatte.sensitive android.permission.POST_NOTIFICATIONS`.
- **Video** needs manual player cleanup. **Lock** never sets or removes a credential.
  Wake, unlock and remove the test PIN in Settings, restoring the previous lock
  policy even after an interruption.

A hard kill, lost adb connection or engine failure can prevent cleanup. Reconnect
to the same guest, unlock it and run this recovery block before retrying or
uninstalling. Confirm the second line prints `null`. If an owned test display
remains on port 1 or 2, close it or restart the disposable engine. Recheck the
runtime path after a restart.

```sh
adb shell settings delete global emulatte_lab_capture
adb shell settings get global emulatte_lab_capture
adb shell cmd statusbar collapse
adb shell am force-stop --user 0 org.local.emulatte.transitions
adb shell am force-stop --user 0 org.local.emulatte.mirror
adb shell am force-stop --user 0 org.local.emulatte.sensitive
```

When finished, remove the fresh test installs, restore the main guest and re-enable
automatic pause if it was on.

```sh
adb uninstall org.local.emulatte.transitions
adb uninstall org.local.emulatte.mirror
adb uninstall org.local.emulatte.sensitive
adb install -r --allow-persistent "$MAIN" && adb reboot
```
