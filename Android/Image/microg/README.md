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

[Boot waits](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/rootdir/init.rc#1027) while `odrefresh` compiles. Android sets [three limits](https://android.googlesource.com/platform/art/+/refs/tags/android-17.0.0_r2/odrefresh/odrefresh.cc#120) on that step, and this image leaves them alone. Each jar gets 120 seconds, all of them together get 480 seconds, and the data partition needs 48 MiB free. If one is exceeded, Android boots without compiled code for the jars that are left. It then [waits 24 hours](https://android.googlesource.com/platform/art/+/refs/tags/android-17.0.0_r2/odrefresh/odr_compilation_log.cc#182) before a restart tries again.

The repacker rebuilds and signs the system partition too. It then reads everything back from `super.img`. On top of the default checks it confirms that the stock container is unchanged, that `dexdump` accepts the new dex, that the changed call is there once, that no stale compiled code is left and that both apps carry microG's signature.

### What has been checked off the device

These ran on CI build 17174557 with the image's own arm64 tools under QEMU. They ran before `MicrogSigning` gained its checks for the caller and the image property. Run the `dex2oat64`, `profman` and `odrefresh` steps again before relying on them.

- Packing the untouched system tree with the repacker's arguments gives Google's filesystem back byte for byte.
- Owners, modes, capabilities and SELinux labels match stock for every file left on the system partition.
- `dex2oat64` verifies both new classes. The only stock class with a different result is the replaced `PackageInfoUtils`, which it skips as a duplicate.
- `profman` resolves the same 5,159 profile entries as stock. Without step 4 it resolves none.
- `odrefresh` finds the stock boot image usable, compiles all 27 jars and accepts its own output on the next check.
- The changed jar, run against the real framework, reports Google's certificate for the two names with microG's key and the real signer in every other case tried.

The current class has had these checks.

- `RedirectSigning.java` accepts the stock `services.jar` from that build. A disassembly shows one changed instruction in `PackageInfoUtils`.
- The new class, run on a desktop JVM with the real `Signature`, `SigningDetails` and `SigningInfo`, reports Google's certificate to an app and microG's to the system. A package with two signers, or one that has moved to a newer key, keeps its real signer.

QEMU has no `userfaultfd`. The compiler therefore ran without the boot image and wrote no app images, unlike a real guest. SELinux, odsign, system server and boot did not run at all.

Ten methods of `PackageInfoUtils` lose their compiled code because the profile still points at the replaced copy. Android compiles them at run time.

The property has no SELinux label of its own. [System server and the adb shell may read such properties](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/private/coredomain.te#38). Ordinary apps may not.

## Device checklist

1. Boot a fresh instance and time it to the home screen. Do the same with the default repack. Expect a longer first boot while `odrefresh` compiles. Then restart both and compare again. The second boot should be close to the default image.
2. Run `adb shell getprop odsign.verification.success`. Expect `1`. Any other value means Android ignores the new compiled code and system server runs slowly.
3. Run `adb logcat -d -s odrefresh odsign dex2oat64` after the first boot. Look for compile errors.
4. Run `adb root`, then `adb shell ls /data/misc/apexdata/com.android.art/dalvik-cache/arm64`. Expect `system@framework@services.jar@classes.odex`.
5. Check that `adb shell getenforce` prints `Enforcing` and that system server has not crashed.
6. Open microG Settings and run Self-Check. The row for system signature spoofing and the two rows for the correct signature of Play Services and Play Store must pass. The row for Google Services Framework stays unchecked because the image does not include it.
7. Open an app that checks for Play Services before it starts. It should no longer say that Play Services is missing or invalid. Then try push, maps and sign-in from the [build guide](../README.md#optional-microg-image).
8. Install an APK named `com.google.android.gms` with another key. Android must refuse it as an update.
9. Boot the default repack and confirm that `adb shell pm path com.google.android.gms` prints nothing.
10. Run `adb shell getprop ro.emulatte.microg` on both images. Expect `true` on this one and nothing on the default. Then run `adb logcat -d | grep 'avc: denied' | grep default_prop`. Expect nothing from `system_server`.
11. From a test app, read the signer of both microG packages with `GET_SIGNATURES` and `GET_SIGNING_CERTIFICATES`. Expect Google's certificate from both. In the same app, `hasSigningCertificate` must accept microG's key and refuse Google's.
12. Run `adb shell dumpsys package com.google.android.gms`, then the same for `com.android.vending`. The `signatures` line holds the SHA-256 digest that the system uses. Expect `9BD06727...` for both. The granted permissions must match [the allowlist](privapp-permissions-microg.xml) and [the defaults](default-permissions-microg.xml).
13. Install an update of microG that carries microG's key. It must install, and the test app must still see Google's certificate. Remove the update and check again.
14. Restart and run `adb logcat -d -s odrefresh odsign`. Expect `system_server artifacts on /data OK` and no new compilation. If the log says `Compilation skipped because it was attempted recently`, the first boot did not finish compiling.
