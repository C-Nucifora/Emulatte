# Check redaction on a virtual display

For the ordinary engine displays, see [Mirror a secure engine display](#mirror-a-secure-engine-display).
The Gate 2 check below uses a different display and needs no mirror helper.

Use a disposable Android 17 [Gate 2 lab image](../../Android/GuestService/vdm/Gate2.md)
with virtual windows enabled, SELinux enforcing and no personal accounts or data.
Close other gate clients. Only the colour fixture needs to be installed.

## Build and run

On x86-64 Linux, use the [repacker tools](../../Android/Image/remix/README.md#build-on-linux)
and a private work directory outside the checkout.

```sh
python3 -B Android/Image/remix/check_guest.py "$work" --redaction
```

The build signs `VdmRedaction.apk` with a fresh disposable key. The app requests
no permissions. It stays out of both the guest service and the image. Install
the APK on the intended lab guest as user 0. Use fresh guest data if a previous
build signed with another key is installed.

```sh
adb install --user 0 "$work/VdmRedaction.apk"
```

Unlock Android display 0. On the engine machine set `RUNTIME` to the running
engine's socket directory. Run the checker without the scripted gate or adb.

```sh
python3 -B Tests/VdmRedaction/check.py "$RUNTIME"
```

Approve the Android streaming prompt on display 0 if it appears. The checker
uses Gate 2's 20 second timeout and one second settle interval by default.
Use `--timeout` for a longer consent or frame wait and `--settle` to adjust
the observation interval. Keep the result lines and the image and renderer
revisions. The checker writes no pictures, logs or frame data to disk.

## Expected output

The checker opens a fresh 540 by 900 CPU window, launches the fixture, checks
the top activity and sends A key presses on that window's virtual keyboard.
In Gate 2 mode the fixture refuses display 0 and displays with secure output capability.
It replaces each layer with a new one and sets protection before attachment.

| Scene | Visible background | Test rectangle | Expected centre |
| --- | --- | --- | --- |
| window.control | Green | Ordinary blue panel window | Blue |
| window.secure | Green | Red panel window with `FLAG_SECURE` | Black |
| window.replaced | Green | New ordinary yellow panel window | Yellow |
| child.control | Cyan | Ordinary blue SurfaceView | Blue |
| child.secure | Cyan | Magenta SurfaceView with `setSecure(true)` | Black |
| child.replaced | Cyan | New ordinary yellow SurfaceView | Yellow |

Each row needs a new frame with the expected solid centre and both background
strips. A missing layer exposes the background. A black display loses the
strips. A blocked launch, a missing CPU payload or stale black pixels during
replacement fail the check. Every received frame, including transitions, must
be free of exact red and magenta pixels. Alpha is ignored.

Require six PASS lines and exit status 0. A failed or unavailable check leaves
capture unverified. The host tests below simulate the protocol and synthetic
colours. A real lab run must still establish that Android composites the two
protected layers as black before the image reader delivers the CPU frames.
This check covers only delivered frames. It cannot certify skipped frames,
GPU handles, physical displays or recording on the Mac.

```sh
python3 -B -m unittest discover -s Tests/Android -p test_vdm_redaction.py
```

## Mirror a secure engine display

Use a disposable [development repack](../../Android/Image/remix/README.md) on an isolated network.
This test temporarily changes the default SMS app. The fixture discards messages. Use no accounts,
personal data or real phone service. The first frames could contain everything visible on the display.
Keep the results private. Capture in Emulatte stays off.

### Build on x86-64 Linux

From the repository root, with the [repacker tools](../../Android/Image/remix/README.md#build-on-linux),
run the following. Use a private work directory outside the checkout.

```sh
work=$(mktemp -d)
python3 -B Android/Image/remix/check_guest.py "$work" --mirror
ls "$work"/{Mirror,Sensitive,VdmRedaction}.apk
```

Copy those three APKs privately to the Mac. No image rebuild, virtual device option, streaming
association or guest update is needed. The two fixtures have fresh disposable signers.
The test build signs only the mirror helper with the repack's **public development platform key**.
That signature grants [CAPTURE_VIDEO_OUTPUT][permission] on this userdebug image.
The manifest requests only that permission. The helper checks its grant and refuses secure capture,
`RECORD_SENSITIVE_CONTENT`, the app streaming role, a non-debuggable guest or a secure mirror.
It runs as its own instrumentation. It has no exported activity or service. The release
[audit](../../Android/Image/release/audit.py) rejects its package even after renaming or re-signing.

### Run on the Mac

Unlock user 0 on display 0, disable automatic pause and close app windows. Stop other display
clients and screen sharing. Use the running engine's private socket directory and the adb serial
of **the same guest**. Run from this checkout with Python 3.10 or later. Use fresh data if an
older fixture has a different signer.

```sh
adb devices
export ANDROID_SERIAL='replace-with-guest-serial'
RUNTIME='/path/to/engine/socket/directory'
APKS='/path/to/copied/apks'
results=$(mktemp -d)
adb shell getprop ro.emulatte.stock_build
adb shell getprop ro.emulatte.revision
adb shell settings get global disable_screen_share_protections_for_apps_and_notifications
adb install --user 0 "$APKS/VdmRedaction.apk"
adb install -t --user 0 "$APKS/Sensitive.apk"
adb shell pm grant --user 0 org.local.emulatte.sensitive android.permission.POST_NOTIFICATIONS
adb install -t --user 0 "$APKS/Mirror.apk"
python3 -B Tests/VdmRedaction/mirror.py "$RUNTIME" --adb "$ANDROID_SERIAL" --output "$results/run"
```

The global setting should be `null` or `0`. Record the build, revision, renderer and console output.
The runner plugs in unused engine port 1 at 720 × 1280 and 60 Hz. Use `--port N` for another
free port from 1 to 15. The guest's `displays` reply supplies the Android ID. The runner starts
activities with adb and samples the engine's shared memory ring before and during instrumentation.
It saves no live frames. A blinking square outside the probes keeps the display drawing.
The green background belongs to another package so it should survive even a package-wide block.

The runner prints the previous SMS holder, assigns the role to the fixture, checks it and restores
it on exit from the OTP scene. The fixture also checks Android's default SMS package before posting.
The runner stops the lab packages after each scene and removes its display. After a disconnect,
check the role. Restore the printed package with `adb shell cmd role add-role-holder --user 0 android.app.role.SMS PACKAGE`
if needed. If it was empty, remove the lab holder with
`adb shell cmd role remove-role-holder --user 0 android.app.role.SMS org.local.emulatte.sensitive`.
Remove the test apps when finished.

```sh
adb shell cmd role get-role-holders --user 0 android.app.role.SMS
adb uninstall org.local.emulatte.mirror
adb uninstall org.local.emulatte.sensitive
adb uninstall org.local.emulatte.redaction
```

### Read the results

Each triple gives left strip, centre and right strip in RGB hex. Each strip extends from
3/8 to 5/8 of the height. The horizontal ranges are 2 to 3, 5 to 11 and 13 to 14 sixteenths.
Every pixel in a region must agree or the value is `mixed`. On the live password panel the
runner looks for yellow above and below dark dots. Alpha is ignored.

| Scene | Live centre | Mirror centre | Both outside strips |
| --- | --- | --- | --- |
| control | Blue 0000ff | Blue 0000ff | Green 00ff00 |
| window | Red ff0000 secure panel | Black 000000 | Green 00ff00 |
| child | Magenta ff00ff secure SurfaceView | Black 000000 | Cyan 00ffff |
| password | Yellow ffff00+field | Black 000000 | Green 00ff00 |
| otp | Yellow ffff00 | Black 000000 if tagged | Green 00ff00 |

Example of a delay, using sample data. A passing run prints five PASS lines and exits 0.

```text
otp mSensitiveContent before=true
otp live=00ff00/ffff00/00ff00
otp mSensitiveContent after=true
otp mirror=00ff00/ffff00/00ff00,00ff00/mixed/00ff00,00ff00/000000/00ff00 frames=4 before_black=2 acquired_ms=45.250 later_bad=0 live_during=00ff00/ffff00/00ff00
FAIL otp
```

- A matching control shows the mirror received the chosen display. Wrong strips, a whole black
  frame or no frames cannot demonstrate redaction. Check the source ID, launch, rotation and
  renderer. A live mismatch or `live_during=missing` leaves the comparison unresolved.
- `before_black` counts every delivered frame before the first black centre with correct strips.
  Zero means the first delivered frame matched. A positive count fails even if the image settles.
  `never` means no match. `later_bad` counts subsequent mismatches. Inspect the trace to distinguish
  visible content from blank startup frames. Any visible protected pixels rule out using that stream as is.
- `mSensitiveContent` comes from `dumpsys notification --package org.local.emulatte.sensitive`.
  The runner reads the active user 0 notification with ID 37 and no tag.
  The runner waits up to `--timeout` seconds (default 10) for tagging before creating the mirror,
  then checks again after capture. Two true values isolate mirror startup from classifier delay.
  False means Android hadn't tagged it at that observation. Check the assistant and SMS holder.
  A change during the run confounds timing. Absent means no matching active post. Check notification
  permission and the channel. Unknown means the record lacked the expected field. A role refusal
  leaves classification untested. None of these cases passes.
- A permission error suggests the wrong signer, image or grants. The pinned build jar predates the
  [nested builder][builder], so the helper looks it up at runtime. A missing class or method means this
  image cannot run the requested test. There is no fallback to an unprotected mirror.

Each scene has a directory under `$results/run`. The runner uses `adb exec-out run-as` to fetch
`frames.csv`, `first.png`, `last.png` and, when present, the first black centre in `black.png`.
Check the strips before interpreting that PNG. The CSV starts with the times just before and
after creation, followed by one row per [acquireNextImage][reader]. The helper holds one image
at a time, removes row padding and writes PNGs after releasing the mirror. `acquired_ms` measures
time from the call to create the display to acquisition, using `System.nanoTime()`. The producer's
raw `image_ns` is separate. The trace covers delivered frames for `--duration` milliseconds after
creation (default 2000). It cannot count losses upstream, certify pixels outside the probes or
test protected decoder buffers. A secure SurfaceView exercises the secure layer flag.

### Source checks at android-17.0.0_r2

- [DisplayManagerService][permissions] checks the mirror and secure flags separately and
  [allows content from other UIDs][uids]. The image's [local display setting][local] affects the
  local adapter. The [virtual adapter][virtual] takes its source from the mirror config.
  [DisplayContent][session] can fall back to display 0 if the source vanishes.
- [Display][secure] describes the two secure fixtures. [WindowState][window] also treats
  a blocked window as secure. The [virtual display][output] lacks secure and protected
  output. [LayerFE][black] draws opaque black for secure layers and protected buffers in client composition.
- [CP4A enables single-app mirroring][flag]. [DisplayManagerService][enable] records the
  protection request. The [protection service][listener] listens on the main thread and
  [applies blocks on display addition][added]. The [global opt-out][setting] can stop it.
  There is no first-frame acknowledgement here.
- [TextView][password] adds the automatic password hint. [View][hint] recognises
  [sensitive hints][hints] and [ViewRootImpl][token] reports the window token.
  [SensitiveContentPackages][scope] matches that token for fields and the whole UID/package
  for [sensitive notification rankings][ranking].
- AOSP names [ExtServices as its default assistant][assistant]. The [SMS role][role] requires
  two receivers, a service and a send activity. [SmsHelper][sms] tracks the default app.
  [Assistant][check] checks that package and [message category][category] before [classification][classifier].
  It can skip work under load. The [legacy path][legacy] also requires the default app.
  The assistant [sends the adjustment][adjust] that [NotificationRecord applies][apply] and
  [prints][dump]. These sources do not establish that the running image has an active classifier.

Run the offline checks from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Android -p test_mirror.py
python3 -B -m unittest discover -s Tests/Android -p test_release.py
```

[permission]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/res/AndroidManifest.xml#7871
[builder]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/hardware/display/VirtualDisplayConfig.java#1078
[reader]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/media/ImageReader.java#656
[permissions]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerService.java#2340
[uids]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerService.java#2676
[local]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/LocalDisplayAdapter.java#1613
[virtual]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/VirtualDisplayAdapter.java#412
[session]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayContent.java#7579
[secure]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/Display.java#213
[window]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowState.java#2051
[output]: https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/services/surfaceflinger/SurfaceFlinger.cpp#753
[black]: https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/services/surfaceflinger/LayerFE.cpp#234
[flag]: https://android.googlesource.com/platform/build/release/+/refs/tags/android-17.0.0_r2/aconfig/cp4a/android.companion.virtualdevice.flags/support_single_app_mirroring_flag_values.textproto#4
[enable]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/DisplayManagerService.java#2504
[listener]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#343
[added]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#244
[setting]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#408
[password]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/widget/TextView.java#7891
[hint]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/View.java#10960
[hints]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/View.java#34372
[token]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/ViewRootImpl.java#5512
[scope]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/SensitiveContentPackages.java#42
[ranking]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#531
[assistant]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/res/res/values/config.xml#5794
[role]: https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/PermissionController/res/xml/roles.xml#332
[sms]: https://android.googlesource.com/platform/packages/modules/ExtServices/+/refs/tags/android-17.0.0_r2/java/src/android/ext/services/notification/SmsHelper.java#46
[check]: https://android.googlesource.com/platform/packages/modules/ExtServices/+/refs/tags/android-17.0.0_r2/java/src/android/ext/services/notification/Assistant.java#199
[category]: https://android.googlesource.com/platform/packages/modules/ExtServices/+/refs/tags/android-17.0.0_r2/java/src/android/ext/services/notification/NotificationOtpDetectionHelper.java#231
[classifier]: https://android.googlesource.com/platform/packages/modules/ExtServices/+/refs/tags/android-17.0.0_r2/java/src/android/ext/services/notification/NotificationOtpDetectionHelper.java#125
[legacy]: https://android.googlesource.com/platform/packages/modules/ExtServices/+/refs/tags/android-17.0.0_r2/java/src/android/ext/services/notification/Assistant.java#237
[adjust]: https://android.googlesource.com/platform/packages/modules/ExtServices/+/refs/tags/android-17.0.0_r2/java/src/android/ext/services/notification/Assistant.java#340
[apply]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/notification/NotificationRecord.java#1125
[dump]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/notification/NotificationRecord.java#721
