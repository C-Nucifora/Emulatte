# Check redaction on a virtual display

For the ordinary engine displays, see [Mirror a secure engine display](#mirror-a-secure-engine-display).
The Gate 2 check below uses a different display and needs no mirror helper.

You can run the host tests at the end of this page without Android. They
check the protocol and synthetic colours. They cannot verify redaction on a device.

A device check needs a disposable Android 17 [Gate 2 lab image](../../Android/GuestService/vdm/Gate2.md)
with virtual windows enabled, SELinux enforcing and no personal accounts or data.
The repacker offers `--vdm`, but the developer engine requests permissive mode.
The release image audit rejects virtual windows. The repository has no documented
build that meets both requirements.

Before continuing, check that `adb shell getenforce` prints `Enforcing` on the
lab guest. Otherwise stop here and leave capture unverified. Close other gate
clients. Only the colour fixture needs to be installed.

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
older fixture has a different signer. Put `adb` on the shell's `PATH`. Keep `Tests/Acceptance`
beside `Tests/VdmRedaction`. The runner adds it to Python's import path for `protocol` and `frames`.
The example includes `--shade`, which opens and captures **display 0**. Omit it if the guest
contains anything private. Clear unrelated notifications first and leave the shade collapsed.

```sh
adb devices
export ANDROID_SERIAL='replace-with-guest-serial'
RUNTIME='/path/to/engine/socket/directory'
APKS='/path/to/copied/apks'
results=$(mktemp -d)
adb shell getprop ro.emulatte.stock_build
adb shell getprop ro.emulatte.revision
adb shell pm has-feature android.hardware.telephony.messaging
adb shell cmd overlay lookup --user 0 android android:string/config_defaultAssistantAccessComponent
adb shell cmd notification get_approved_assistant 0
adb shell dumpsys notification | grep -A4 'Live notification assistants'
adb shell settings get global disable_screen_share_protections_for_apps_and_notifications
adb install --user 0 "$APKS/VdmRedaction.apk"
adb install -t --user 0 "$APKS/Sensitive.apk"
adb shell pm grant --user 0 org.local.emulatte.sensitive android.permission.POST_NOTIFICATIONS
adb install -t --user 0 "$APKS/Mirror.apk"
python3 -B Tests/VdmRedaction/mirror.py "$RUNTIME" --adb "$ANDROID_SERIAL" --output "$results/run" --shade
```

The screen-share protection setting should be `null` or `0`. Record the build, revision,
renderer and console output. The three assistant checks should show
`android.ext.services/android.ext.services.notification.Assistant` as the effective default,
approved service and live binding for user 0. All three matched on stock build 17174557.
A null `notification_assistant` setting tells us nothing about the binding.
Record the messaging feature result separately from the role and Telephony observations.

The runner plugs in unused engine port 1 at 720 × 1280 and 60 Hz. Use `--port N` for another
free port from 1 to 15. The guest's `displays` reply supplies the Android ID. The runner starts
activities with adb and samples the engine's shared memory ring before and during instrumentation.
It saves only mirror frames. A blinking square outside the probes keeps the display drawing.
The green background belongs to another package so it should survive even a package-wide block.

The runner first checks whether user 0 has an SMS role. If available, it prints the previous holder,
assigns the role to the fixture, checks it and restores it on exit from the OTP scene. Before
launching the code panel it checks `Telephony.Sms.getDefaultSmsPackage()` from the separate
mirror helper, which can query the fixture package. The helper makes no mirror for this lookup.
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

A complete run exits 0 with five passes, or six with `--shade`. Exit 1 means at least one
failure. Exit 2 with a `SKIP otp` line means only the OTP case was untestable. No code was
posted and the other scenes still ran. For example, if the role is granted but the external
Telephony lookup returns null, expect the following.

```text
SKIP otp not testable on this image: role holder is the fixture but Telephony returned none to a separate UID, so no code was posted
```

Example of a delay, using sample data.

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

### Private notification on display 0

With `--shade`, the fixture posts notification 38 with `VISIBILITY_PRIVATE` and an explicit
public version. It needs no SMS role. The [SMS grants][role-post] include
[POST_NOTIFICATIONS][post]. After restoring the SMS role, the runner prints the current
grant and grants it again to the lab package. The old run did not inspect this state.
A denied grant, disabled notifications or blocked channel now has a separate error.
The fixture reports whether it queued the post. The runner then checks the
[active notification keys][active] for user 0, this package, ID 38 and a null tag.
If the key never appears, check the reported app-op and notification service log.
If it appears but the label is missing, inspect SystemUI and shade layout instead.
Use matching builds of Sensitive and Mirror. Both fixtures changed.

The runner expands the shade on the unlocked system
display and collapses it on exit. The helper checks visible SystemUI text through UI automation
before creation, while the protected mirror still exists and after release. It waits up to
`--timeout` for each observation. Expect `Lab private`, `Lab public`, then `Lab private`.
Only those labels are reported. The mirror images can contain the **entire shade**.

The two versions draw black text on magenta and cyan respectively. For each delivered image
the helper looks for a dark glyph between runs of at least 16 matching pixels on one row.
This identifies the rendering without OCR. Check `shade/first.png` and `shade/last.png` against
the text as well. A passing example using sample data follows.

```text
shade live=private/public/private mirror=public frames=3 private_frames=0 before_public=0 acquired_ms=56.000 later_bad=0
PASS shade
```

`shade/frames.csv` records the native display size, acquisition times and each label.
`before_public` counts frames before the first public version. Any delay, later mismatch or
failed live transition fails the case. `private_frames` includes frames showing both versions.
Inspect those for exposed text. `unknown` means neither marker was recognised. Check the
shade position, notification permission, clipping, styling and transitions. A missing or
blank row cannot establish replacement. If interrupted, run `adb shell cmd statusbar collapse`.

### What a late black frame means

Session 6 saw one delivered yellow password frame before black on display 0.
Session 5 saw none in 15 protected-scene runs on an app display. Neither result
establishes a safe starting delay. The field was already visible when the mirror began.
Android [tracks sensitive window tokens][tracked] before sharing and [registers a
display listener][listener] that [applies the saved blocks][added] after display addition.
The old helper attached its surface at creation. The first composition could beat
that listener on an app display just as on display 0. A late [window token report][token]
can look identical in a frame trace.

The guest draft creates a mirror without a surface. It waits for a sensitive panel on
a private display to change from yellow to black before attaching the reader.
Android [submits all known sensitive windows together][batch]. WindowManager
[updates the block list][block], [walks all windows][walk] and [queues each secure
flag][secure-flag]. WindowAnimator [merges pending transactions across displays][merge]
and [applies them together][apply-all]. Once that panel goes black, password windows
already registered on the source should therefore be protected too. The probe
requires no visible panel on the source. The transition lab repeats 200 fresh starts
over an already visible password on an app display to test this prediction.

A field added later to an open window is a separate risk. A fixed delay cannot
certify a frame. If a later policy signal identifies a risky transition, a recorder
could discard pending frames back to a known safe boundary. Each held 720 × 1280
RGBX frame costs 3,686,400 bytes and one frame interval of latency. That approach
requires a reliable signal and a bound on its delay. Neither a holdback nor another
test panel has been added. Keep display 0 refused and product capture off.

### What the SMS lookup means on Android 17

Session 6 did post the code from the temporary SMS holder. The active record had
`mSensitiveContent=false` both before and after mirroring, and the yellow panel
remained visible. SMS eligibility alone does not imply classification. Treat codes
as visible on this image.

A phone without cellular service can still have a default SMS app. The [Cuttlefish phone][phone]
[includes telephony][vendor] unless [disabled in the build][telephony-build]. Its [radio APEX][radio]
ships a [GSM declaration with the messaging feature][gsm]. [TelephonyManager][capability]
[checks that feature][feature] on current vendor images. The [role controller][available] also
allows a configured default on a device without SMS capability. If **both** capability and
role availability are absent, [SmsApplication returns null][gate]. No posting package can
then match the stock assistant's OTP check.

[Telephony.Sms][api] resolves the [role holder][holder] among [complete SMS handlers][complete],
subject to [caller visibility][visibility]. `sms_default_application` is not consulted.
A [self-query][self] also checks [six exclusive SMS app-ops][ops] and [returns no app if one
is missing][check-ops]. The old panel's null result could therefore differ from what ExtServices
saw. It threw before posting. The new helper uses a different UID, like [ExtServices][ext-manifest].
It checks the current lookup. The assistant [caches its own result][sms] until the change broadcast.
Only an active notification record tells us whether the assistant actually tagged this post.

Neither stock [classification path][check] [accepts arbitrary senders][legacy]. A code from
another app does not trigger package-wide blocking. Android can still hide a private notification
independently. There is no ExtServices setting to extend OTP matching to other packages.
An image could supply a different [system notification assistant][nas] that submits the
[allowed sensitive-content adjustment][allowed] for other apps. This would [replace the active
assistant][one], expose notifications to that service and require maintaining classification,
ranking and reply behaviour, including false positives and missed codes. This lab changes none
of those services.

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
  [prints][dump].
- SystemUI [tracks protected displays][tracker] and [updates state asynchronously][state].
  [Private rows][private] become [sensitive][coordinator] while that state is active.
  The [shade switches layouts][layout] and [inflates the public version][inflate] using
  [the supplied replacement][public]. This can change the live shade on display 0 even when
  the mirror targets another display. There is no guarantee about the first frame.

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
[phone]: https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/vsoc_arm64_only/phone/aosp_cf.mk#39
[vendor]: https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/phone/device_vendor.mk#38
[telephony-build]: https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/telephony/device_vendor.mk#19
[radio]: https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/apex/com.google.cf.rild/Android.bp#65
[gsm]: https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/data/etc/android.hardware.telephony.gsm.xml#26
[capability]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/java/android/telephony/TelephonyManager.java#6850
[feature]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/java/android/telephony/TelephonyManager.java#6770
[available]: https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/PermissionController/role-controller/java/com/android/role/controller/behavior/SmsRoleBehavior.java#91
[api]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/provider/Telephony.java#819
[visibility]: https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/service/java/com/android/role/RoleService.java#1211
[ext-manifest]: https://android.googlesource.com/platform/packages/modules/ExtServices/+/refs/tags/android-17.0.0_r2/AndroidManifest.xml#28
[nas]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/service/notification/NotificationAssistantService.java#75
[allowed]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/notification/NotificationManagerService.java#545
[one]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/notification/NotificationManagerService.java#6115
[public]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/app/Notification.java#8089
[gate]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/common/com/android/internal/telephony/SmsApplication.java#487
[holder]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/common/com/android/internal/telephony/SmsApplication.java#543
[complete]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/common/com/android/internal/telephony/SmsApplication.java#153
[self]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/common/com/android/internal/telephony/SmsApplication.java#512
[ops]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/common/com/android/internal/telephony/SmsApplication.java#82
[check-ops]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/common/com/android/internal/telephony/SmsApplication.java#585
[tracker]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/policy/SensitiveNotificationProtectionControllerImpl.java#234
[state]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/policy/SensitiveNotificationProtectionControllerImpl.java#414
[private]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/policy/SensitiveNotificationProtectionControllerImpl.java#490
[coordinator]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/notification/collection/coordinator/SensitiveContentCoordinator.kt#204
[layout]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/ExpandableNotificationRow.java#3803
[inflate]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationRowContentBinderImpl.kt#904

## Change windows during an active capture

The [transition lab](Transitions/README.md) tests newly sensitive windows, overlapping
screen shares, source loss and cancellation against the draft guest stream. It requires
a separate development guest update. The ordinary mirror tests above remain independent.

[role-post]: https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/PermissionController/res/xml/roles.xml#377
[post]: https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/PermissionController/res/xml/roles.xml#96
[active]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/notification/NotificationShellCmd.java#353
[tracked]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#642
[batch]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/SensitiveContentProtectionManagerService.java#260
[block]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowManagerService.java#9803
[walk]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/RootWindowContainer.java#646
[secure-flag]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowState.java#6772
[merge]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowAnimator.java#188
[apply-all]: https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowAnimator.java#229
