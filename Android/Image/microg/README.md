# Signature spoofing for microG

Apps that use Google Play Services check that `com.google.android.gms` carries Google's certificate. microG signs with its own key, so those apps reject it. This variant reports Google's certificate for microG instead. LineageOS has shipped [the same kind of change](https://github.com/LineageOS/android_frameworks_base/commit/198fa72864710315a791ca620ffb2f6c823b6054) since February 2024.

No device has booted either form of this change yet. The [device checklist](#device-checklist) lists what a run must confirm.

## What the change does

Android fills in the signer of a package in `PackageInfoUtils`. The change swaps one call there. It reports Google's certificate only if all of these are true.

- The package name is `com.google.android.gms` or `com.android.vending`.
- The package has one current signer, and its certificate is byte for byte microG's release certificate.
- An app is asking. A caller with a UID below 10000 is part of the system and gets the real signer.
- The image sets `ro.emulatte.microg=true`. Only the microG product and its repacker do.

Both the old `signatures` field and `signingInfo` then carry the Google certificate. An app still has to request each field with its usual flag.

| Certificate | SHA-256 | Source |
| --- | --- | --- |
| microG release key | `9bd06727e62796c0130eb6dab39b73157451582cbd138e86c468acc395d14165` | The repository link on [microG's download page](https://microg.org/download.html), and the signer of both apps in [v0.3.19.252432](https://github.com/microg/GmsCore/releases/tag/v0.3.19.252432) |
| Google, as reported | `f0fd6c5b410f25cb25c3b53346c8972fae30f8ee7411df910480ad6b2d60db83` | Google's own [statement for `com.android.vending`](https://play.google.com/.well-known/assetlinks.json), and the `fake-signature` value in the manifest of both microG apps |

## What it does not do

- No other package can use it. There is no permission, setting or manifest entry to ask for it.
- Installs, updates and signature permissions still use microG's real key. An update must carry microG's signature. microG gets no permission reserved for apps signed by Google or the platform.
- `PackageManager.checkSignatures` and `hasSigningCertificate` still answer with microG's real key.
- System processes see microG's real key in `PackageInfo` too. LineageOS shows them Google's certificate. [The table below](#who-sees-which-key) lists the exceptions.
- Play Integrity still fails.
- The default image and its repacker contain none of this.

LineageOS limits its version to debuggable builds. This product is a `user` build, so that limit would switch the change off. The patch checks the image property instead. LineageOS also lets a microG app installed by the user stay visible to every app. Here microG is a system app, which Android already allows.

## Who sees which key

Line numbers refer to `android-17.0.0_r2`. No path below has run on a device.

| Decision | Key used | Source |
| --- | --- | --- |
| Signature and known signer permissions | microG | [PermissionPolicy.kt](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/permission/java/com/android/server/permission/access/permission/PermissionPolicy.kt#1472) |
| Updates and shared user IDs | microG | [PackageManagerServiceUtils.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/pm/PackageManagerServiceUtils.java#472) |
| `checkSignatures`, `hasSigningCertificate` | microG | [ComputerEngine.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/pm/ComputerEngine.java#4388) |
| Account authenticators and sync adapters | microG | [PackageManagerService.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/pm/PackageManagerService.java#7642) |
| Roles | microG | [PackageUtils.java](https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/PermissionController/role-controller/java/com/android/role/controller/util/PackageUtils.java#127) |
| Privileged permissions | None. The package name and partition decide. | [PermissionPolicy.kt](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/permission/java/com/android/server/permission/access/permission/PermissionPolicy.kt#1665) |
| Application ID in key attestation | microG, because the system asks | [KeyAttestationApplicationIdProviderService.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/security/KeyAttestationApplicationIdProviderService.java#49) |
| Backup | microG, because the system asks. A restore skips the check for system apps. | [BackupUtils.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/backup/BackupUtils.java#40) |
| Carrier privileges from a SIM | microG, because the phone process asks | [CarrierPrivilegesTracker.java](https://android.googlesource.com/platform/frameworks/opt/telephony/+/refs/tags/android-17.0.0_r2/src/java/com/android/internal/telephony/CarrierPrivilegesTracker.java#137) |
| Allowlist for reading restricted messages | microG, because the phone process asks | [MessagingReadRestrictionAllowlistMonitor.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/telephony/common/com/android/internal/telephony/MessagingReadRestrictionAllowlistMonitor.java#390) |

Some system code still sees Google's certificate. System code that looks up a signer while it handles an app's call can still carry that app's UID.

- [Credential Manager](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/credentials/java/com/android/server/credentials/CredentialManagerService.java#512) does this with the calling app. If microG asks for a credential, the provider app is told Google's certificate. The provider would read the same certificate itself.
- [The allowlist for app functions](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/appfunctions/java/com/android/server/appfunctions/allowlist/SystemAppFunctionAllowlistReader.java#331) does too. AOSP ships it empty. The caller also needs `EXECUTE_APP_FUNCTIONS`, which the pinned microG does not request.
- `Settings.Secure.ANDROID_ID` for microG itself is derived from Google's certificate. Nothing is granted on it.
- [App link verification](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/StatementService/src/com/android/statementservice/domain/DomainVerifier.kt#141) and System UI share an app UID. A website that names Google's certificate can therefore verify a link for microG. The pinned microG asks for one domain, `app.goo.gl`, which no longer publishes a statement.

An app can tell microG from Google's version. `checkSignatures`, `hasSigningCertificate`, `getPackageArchiveInfo` and the APK file itself all give the real key.

## Bluetooth

Android has [an adapter that is always off](../README.md#bluetooth) and refuses to turn on. This is what the pinned GmsCore does with it, from its source. Nothing retries in a loop. One tap in microG Settings can crash that screen. No device has run any of it.

- **Location** never turns Bluetooth on. Its network provider scans Wi-Fi and cells only. An app can ask whether the settings allow a Bluetooth LE scan. The image declares no Bluetooth LE, so microG [answers](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-location/core/src/main/kotlin/org/microg/gms/location/manager/LocationManagerInstance.kt#L239) that no change of settings would help. The app gets no prompt.
- **Exposure notifications** are off by default. An app cannot finish switching them on, because [the confirm button](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-nearby/core/src/main/kotlin/org/microg/gms/nearby/exposurenotification/ui/ExposureNotificationsConfirmActivity.kt#L109) waits for Bluetooth. Each tap on the Bluetooth button waits up to [five seconds](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-nearby/core/src/main/kotlin/org/microg/gms/nearby/exposurenotification/Extensions.kt#L33), then shows Android's own question, which returns a cancelled result. The switch in microG Settings does work. The [scanner](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-nearby/core/src/main/kotlin/org/microg/gms/nearby/exposurenotification/ScannerService.kt#L122) and advertiser then find no Bluetooth LE and stay idle without setting a timer. A notification says that Bluetooth is off until the switch goes off again. Tapping the Bluetooth row on that screen [opens Android's question](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-nearby/core/src/main/kotlin/org/microg/gms/nearby/exposurenotification/ui/ExposureNotificationsFragment.kt#L90) without handling errors. Android [requires the nearby devices permission](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/AndroidManifest.xml#3829) for it, so the screen crashes if microG does not hold that. The same happens on any phone with Bluetooth off.
- **Signing in with a passkey on another phone** fails. microG offers the choice because an adapter exists. It shows a QR code, [asks Bluetooth to turn on](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-fido/core/src/main/kotlin/org/microg/gms/fido/core/hybrid/ble/HybridClientScan.kt#L74), is refused and [ends the whole request](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-fido/core/src/main/kotlin/org/microg/gms/fido/core/ui/AuthenticatorActivity.kt#L394) with `Unable to enable Bluetooth`. The app has to start again with another choice.
- **Using this guest as the phone** in such a sign-in does not work either. microG [skips the Bluetooth message](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-fido/core/src/main/kotlin/org/microg/gms/fido/core/hybrid/ble/HybridBleAdvertiser.kt#L65) without an error, so the sheet waits until the connection drops or someone closes it.

## In a source build

[frameworks-base-microg.patch](frameworks-base-microg.patch) adds `MicrogSigning.java` and changes one line of `PackageInfoUtils.java`. `player_patches apply microg` in the [build guide](../README.md#optional-microg-image) applies it.

## In a repacked stock image

The same warnings apply as for the [default repack](../remix/README.md). Never distribute the result. Run this from the Emulatte root on the same kind of Linux machine.

```sh
work="$HOME/emulatte-dev"
Android/Image/microg/repack.py "$work"
```

It shares the default repacker's cache and downloads another 117 MB from the pins in [repack.ini](repack.ini). It does everything the default repack does, then adds both microG apps, their settings and the changed `services.jar`. The output folder starts with `images-microg-`. The image stamp matches the default image, except that `ro.emulatte.features` ends in `microg`. The guest service sends those words to the Mac in [`image.info`](../../GuestService/README.md#image-identity). `adb shell getprop ro.emulatte.microg` prints `true` only on this one. Use a fresh instance.

### How the jar changes

The stock `services.jar` holds three dex files in one container with a shared string table. An edit to one of them would renumber all three. The repacker leaves that container alone.

1. It takes `MicrogSigning.java` out of the source patch and compiles it.
2. [RedirectSigning.java](RedirectSigning.java) copies the stock `PackageInfoUtils` class, swaps the one call and writes both classes to a small dex. It stops unless it finds exactly one such call.
3. The small dex becomes `classes.dex`. The stock container becomes `classes2.dex`, byte for byte. Android uses the first definition of a class it finds.
4. The jar's compiler profile names each dex by position, so those names move up by one.
5. It deletes the compiled code for `services.jar` and for the 26 system server jars compiled against it. All of them recorded the old checksum. Android's `odrefresh` compiles these jars again on the first boot and keeps the result on the data partition.

The boot image and its profile do not contain `services.jar`, so they stay as they are.

[Boot waits](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/rootdir/init.rc#1027) while `odrefresh` compiles. Android sets [three limits](https://android.googlesource.com/platform/art/+/refs/tags/android-17.0.0_r2/odrefresh/odrefresh.cc#120) on that step, and this image leaves them alone. Each jar gets 120 seconds, all of them together get 480 seconds, and the data partition needs 48 MiB free. Android keeps every jar that finished and boots without compiled code for the others. It then [waits 24 hours](https://android.googlesource.com/platform/art/+/refs/tags/android-17.0.0_r2/odrefresh/odr_compilation_log.cc#182) before a restart tries again. The wait doubles after each further failure.

The limits leave plenty of room. Under QEMU the 27 jars took 156 seconds in total and the slowest, `services.jar`, took 27. In a small benchmark QEMU ran arm64 code 12 times slower than the host ran its own. That points to well under a minute on a real guest. The estimate leaves out the app images, which QEMU could not write, and nobody has timed a guest yet. If a guest does run out of time, these are the options.

- Start a fresh instance, or run `adb root`, delete `/data/misc/odrefresh/compilation-log.txt` and restart. Without that file `odrefresh` tries again at once and compiles only what is missing. This worked under QEMU after the stalled jar described below.
- Set `dalvik.vm.systemservercompilerfilter=verify` in the image. Under QEMU this took 85 seconds in place of 156. System server then runs slower until Android has compiled its busy methods.
- Use the source build, which compiles these jars on the builder.

The repacker rebuilds and signs the system partition too. It then reads everything back from `super.img`. On top of the default checks it confirms that the stock container is unchanged, that `dexdump` accepts the new dex, that the changed call is there once, that `ro.emulatte.microg=true` is in the packed `build.prop`, that no stale compiled code is left and that both apps carry microG's signature.

### What has been checked off the device

These ran at commit `36123ef` on an image repacked from CI build 17174557, with the image's own arm64 tools under QEMU. Run them again after any change to `MicrogSigning`, `RedirectSigning.java` or `repack.py`.

- The repacker's own checks pass, including AVB, SELinux, signatures and both slots.
- Next to the default repack of the same base, only the system and system_ext partitions differ. On system_ext the image adds the two apps and their settings, drops one stale compiled jar and adds `microg` and `ro.emulatte.microg` to `build.prop`.
- Owners, modes, capabilities and SELinux labels match stock for every file left on the system partition. Two files there changed and 118 are gone.
- `dex2oat64` verifies both new classes. The only stock class with a different result is the replaced `PackageInfoUtils`, which it skips as a duplicate. The same run on the stock jar gives Google's own `services.vdex` byte for byte.
- `profman` resolves the same 5,159 profile entries as stock.
- `odrefresh` finds the stock boot image usable, compiles all 27 jars against it and accepts its own output on the next check.
- The jar ran in the image's own runtime with the real framework. Twelve combinations of package and key were each tried for 14 caller UIDs. Google's certificate came back only for the two names, with microG's key alone, for UIDs that belong to apps. A second Android user gave the same answers. Every other row matched stock.
- With `ro.emulatte.microg` missing or `false`, all 168 rows matched stock.

These ran on an earlier build whose system partition was the same byte for byte.

- Packing the untouched system tree with `rebuild_system` gives back Google's filesystem, hash tree and footer byte for byte. Only the zero padding before the footer is gone.
- A second build from a separate clone of the same commit gave the same nine hashes.
- Without step 4 `profman` resolves no profile entries.
- When one jar was made to stall, `odrefresh` stopped it at 120 seconds, kept the other 26 and skipped the retry on the next run. Retries came back after 24, 48 and 96 hours for one, two and three failures.

The caller's UID was a stub in the package and key test, because QEMU has no binder driver. QEMU has no `userfaultfd` either. `odrefresh` was told that it exists, and the compiler could not write app images. SELinux enforcement, odsign, system server and boot did not run at all.

Ten methods of `PackageInfoUtils` lose their compiled code because the profile still points at the replaced copy. Android compiles them at run time.

The property has no SELinux label of its own. [System server and the adb shell may read such properties](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/private/coredomain.te#38). Ordinary apps may not.

## Device checklist

1. Boot a fresh instance and time it to the home screen. Do the same with the default repack. Expect a longer first boot while `odrefresh` compiles. Then restart both and compare again. The second boot should be close to the default image.
2. Run `adb shell getprop odsign.verification.success`. Expect `1`. Any other value means Android ignores the new compiled code and system server runs slowly. The value is also `1` when only some jars compiled, so do the next two steps as well.
3. Run `adb logcat -d -s odrefresh odsign dex2oat64` after the first boot. Look for compile errors.
4. Run `adb root`, then `adb shell ls /data/misc/apexdata/com.android.art/dalvik-cache/arm64`. Expect 27 files that end in `.odex`, with `system@framework@services.jar@classes.odex` among them.
5. Check that `adb shell getenforce` prints `Enforcing` and that system server has not crashed.
6. Open microG Settings and run Self-Check. The row for system signature spoofing and the two rows for the correct signature of Play Services and Play Store must pass. The row for Google Services Framework stays unchecked because the image does not include it.
7. Open an app that checks for Play Services before it starts. It should no longer say that Play Services is missing or invalid. Then try push, maps and sign-in from the [build guide](../README.md#optional-microg-image).
8. Install an APK named `com.google.android.gms` with another key. Android must refuse it as an update.
9. Boot the default repack and confirm that `adb shell pm path com.google.android.gms` prints nothing.
10. Run `adb shell getprop ro.emulatte.microg` on both images. Expect `true` on this one and nothing on the default. `adb shell getprop ro.emulatte.features` must end in `microg` only on this one. Then run `adb logcat -d | grep 'avc: denied' | grep default_prop`. Expect nothing from `system_server`.
11. From a test app, read the signer of both microG packages with `GET_SIGNATURES` and `GET_SIGNING_CERTIFICATES`. Expect Google's certificate from both. In the same app, `hasSigningCertificate` must accept microG's key and refuse Google's.
12. Run `adb shell dumpsys package com.google.android.gms`, then the same for `com.android.vending`. The `signatures` line holds the SHA-256 digest that the system uses. Expect `9BD06727...` for both. The granted permissions must match [the allowlist](privapp-permissions-microg.xml) and [the defaults](default-permissions-microg.xml).
13. Install an update of microG that carries microG's key. It must install, and the test app must still see Google's certificate. Remove the update and check again.
14. Restart and run `adb logcat -d -s odrefresh odsign`. Expect `system_server artifacts on /data OK` and no new compilation. If the log says `Compilation skipped because it was attempted recently`, the first boot did not finish compiling.
15. Run the [Bluetooth checks](../README.md#bluetooth) from the build guide. Then open Maps or another app that uses location, leave the guest alone for ten minutes and run `adb logcat -d | grep -c 'Not allowed for enable'`. Android [logs that line](https://android.googlesource.com/platform/packages/modules/Bluetooth/+/refs/tags/android-17.0.0_r2/service/src/ServerBinder.kt#136) for each refusal. Expect `0`. A number that keeps growing means something keeps asking.
16. On a site that offers passkeys, choose to use another phone. microG must show an error instead of crashing, and `adb logcat -d -b crash` must stay empty.
