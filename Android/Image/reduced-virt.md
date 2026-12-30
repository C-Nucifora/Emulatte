# Compare Android with and without nested VMs

Keep the full Android Virtualization Framework (AVF) in normal builds.
The optional source patch selects AOSP's smaller `com.android.virt` only for
`aosp_player_cf_arm64`. The Mac hypervisor, normal CI repack and other
products stay unchanged. Both private repacks booted. The reduced one
failed [a vendor requirement](#vendor-compatibility). Both source builds
still need testing.

## What changes

The [phone makefile](https://android.googlesource.com/device/google/cuttlefish/+/2258630a0f683a875b0d84c387e9c4cddd69c406/vsoc_arm64_only/phone/aosp_cf.mk#41)
normally inherits [the AVF product settings](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/apex/product_packages.mk#20).
The [optional patch](cuttlefish-reduced-virt.patch) skips that one call.
It leaves `PRODUCT_AVF_ENABLED` unset. [The base system](https://android.googlesource.com/platform/build/+/db2af4273fbe327f4d082f92e42193fbbedc3d1b/target/product/base_system.mk#91)
still installs the module. [Both versions](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/apex/Android.bp#22)
include the framework, resources and native libraries Android needs at startup.

| Check | Full build | Reduced build |
| --- | --- | --- |
| `android.software.virtualization_framework` | Advertised | Absent |
| [VM manager](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/libs/framework-virtualization/src/android/system/virtualmachine/VirtualizationFrameworkInitializer.java#47) on this engine | No supported VM types | Returns null |
| Microdroid, its two kernels, U-Boot, crosvm and VM Terminal | Included | Omitted |
| CompOS, its server JAR and isolated compilation setting | Included | Omitted |
| Extra APEX signing step for the VM payloads | `sign_virt_apex` | Omitted |

The player already reports no nested hypervisor support.
[Settings](https://android.googlesource.com/platform/packages/apps/Settings/+/b4105a769c098f3a9e80f4f97487cde1118c9ffd/src/com/android/settings/development/linuxterminal/LinuxTerminalPreferenceUtils.kt#38)
hides Linux Terminal. Apps or stores that check the feature can still
behave differently. The phone keeps both AppSearch VM properties.
[AppSearch](https://android.googlesource.com/platform/packages/modules/AppSearch/+/46e27dcdb2b598abb11a32e34d9413167949a754/service/java/com/android/server/appsearch/isolated_storage_service/IsolatedStorageServiceManager.java#275)
checks for a manager and a supported VM type. Expect local storage in both
builds. Verify it on each guest.

The comparison drops the VM tracing port but keeps
`PRODUCT_FSVERITY_GENERATE_METADATA := true`. The full phone inherits
that setting from the AVF makefile. The comparison sets it directly.
[Soong](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/fsgen/filesystem_creator.go#977)
uses it to generate integrity metadata for framework files and boot inputs
independently of CompOS. Keep package signing and Android Verified Boot
enabled in both builds.

## A reference from the same Android build

On 28 December 2026 we compared two ARM64 targets from Android CI build
`17174557`. The [phone](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1)
has a 67,112,960-byte AVF module with 56 file and link entries.
[Automotive](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_auto-userdebug/1)
has a 1,417,216-byte module with 19 entries. Both report version
`372899999`. Of the 19 entries, two are links. The other 17 include
16 files with matching SHA-256 hashes and one changed module manifest.
Both framework JARs, the resources APK and the native libraries match.
The difference of 62.7 MiB covers the whole module,
including the [41.6 MiB of VM images and boot files](../../Docs/Licences.md#the-virtualisation-module).
It does not predict the size of a compressed Emulatte download.

The [Automotive manifest](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_auto-userdebug/1/raw/manifest_17174557.xml)
pins the same Cuttlefish, AVF and AppSearch revisions. Its target files
contain the AppSearch helper APK, no CompOS module and no `.fsv_meta`
files. Unlike the phone, its product does not request VM storage for
AppSearch. Use it as a packaging reference only. Build the comparison
from the phone sources.

## What booted on the Mac

On 28 December 2026 we tested two private `userdebug` images based on
the phone build above. The control used Emulatte revision `a1df4f5e`.
The second used the smaller Automotive AVF module from the same build.
We removed CompOS, the AVF feature declaration, the isolated compilation
setting and the VM tracing port. Both AppSearch properties stayed enabled.
Both images used development keys and reported an orange verified boot state.

Removing the CompOS server JAR changed the class loader context for
other services. We dropped 47 precompiled files and their integrity
metadata, then regenerated the two signed build manifests and checked
the 185 remaining file and metadata pairs. A source build should compile
the affected services against the new class path. Compare its output
directly. These repacks cannot predict startup time for a release.

Each image booted with a fresh data disk. The reduced guest lost one
advertised feature (`android.software.virtualization_framework`), one
active APEX (`com.android.compos`) and the CompOS server JAR. Both
reported zero supported hypervisor modes. On each guest the
[AppSearch fixture](../../Tests/Lab/README.md#check-appsearch) saved
and read a record. After an immediate app stop and a cold boot on the
same disk, it read the record again without recreating it. It then deleted
the record, found no matches and relaunched with no saved query. The runner
installed the APK directly. Emulatte's installer still needs a separate check.

On the reduced guest we also ran
`NoMicrodroidTest#testVirtualMachineManagerLookupReturnsNull` from
`CtsMicrodroidDisabledTestCases.apk` in the
[CTS 17.2 R1 ARM package](https://dl.google.com/dl/android/cts/android-cts-17.2_r1-linux_x86-arm.zip).
The [CTS tag](https://android.googlesource.com/platform/packages/modules/Virtualization/+/refs/tags/android-cts-17.2_r1)
matches the phone's AVF revision. AndroidJUnitRunner reported one test,
start status `1`, pass status `0` and final instrumentation code `-1`.
Check those per-test statuses when repeating it. An assumption skip
(`-4`) can also produce an `OK` summary. This one test establishes that
the VM manager lookup returned null. Full CTS and upgrades remain untested.

## Vendor compatibility

On 29 December 2026 we repeated the check on two fresh data disks and
ran two methods from `MicrodroidTestApp.CTS.apk` in the same ARM suite.
Both guests reported `ro.vendor.api_level=202604`. We selected each
method directly with AndroidJUnitRunner. The [normal suite filters](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/tests/testapk/Android.bp#183)
select CDD tests for CTS and vendor requirements for VTS.

| Method | Full phone | Reduced phone |
| --- | --- | --- |
| `MicrodroidCapabilitiesTest#avfIsRequired` | Passed | Failed with `Device doesn't support AVF` |
| `MicrodroidCapabilitiesTest#supportForProtectedOrNonProtectedVms` | Skipped on ARM64 Cuttlefish | Skipped on ARM64 Cuttlefish |
| `NoMicrodroidTest#testVirtualMachineManagerLookupReturnsNull` | Skipped because AVF is advertised | Passed |

The [vendor test](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/tests/testapk/src/java/com/android/microdroid/test/MicrodroidCapabilitiesTest.java#67)
checks for the feature from vendor API level 202404 onwards.
Its [exemptions](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/tests/libs/device/src/java/com/android/microdroid/test/device/MicrodroidDeviceTestBase.java#610)
cover watches, Automotive and Leanback. The ARM64 Cuttlefish exclusion
applies to the separate VM capability check. Passing the feature test
alone says nothing about whether nested VMs work on this Mac.

Keep the full phone as the baseline. Treat the reduced phone's
`VSR-7.1-001.004` failure as an open compatibility issue. These direct
checks establish neither suite certification nor
[redistribution rights](../../Docs/Licences.md#the-virtualisation-module).

## Build two separate targets

Use the [pinned checkout and normal patches](README.md#install-the-product-and-both-patches).
Check available space for two output trees and keep the checkout at the
same revisions throughout. Finish the full build before changing the
makefile. Use a fresh shell for each build. Define the documented
`player_patches` function in each shell and run `player_patches apply`.
Run these commands from the AOSP root with `PLAYER` set as in the normal build.

1. Build the full player first. Choose a new numeric build number. For example,
   set `export BUILD_NUMBER=10001 OUT_DIR=out-full variant=full`.
2. In the second shell, choose a different number and a new directory, for
   example `export BUILD_NUMBER=10002 OUT_DIR=out-reduced variant=reduced`. Run
   `player_patches apply reduced-virt`. Inspect the phone makefile diff.
   Only the player should skip the AVF makefile and set the metadata flag
   directly.
3. For each build, after selecting its variables and patches, run the block
   below. Stop on any error. Retain the reports even if the archive fails
   inspection. The two runs must never share a distribution directory.

```bash
export DIST_DIR="$PWD/$OUT_DIR/dist"
source build/envsetup.sh
lunch aosp_player_cf_arm64-cp4a-user
build/soong/soong_ui.bash --dumpvar-mode TARGET_DEVICE
mkdir -p "$DIST_DIR"
build/soong/soong_ui.bash --dumpvars-mode \
  --vars="PRODUCT_AVF_ENABLED PRODUCT_FSVERITY_GENERATE_METADATA PRODUCT_BUILD_PVMFW_IMAGE" \
  > "$DIST_DIR/player-variables.txt"
git -C device/google/cuttlefish diff HEAD -- vsoc_arm64_only/phone/aosp_cf.mk \
  > "$DIST_DIR/player-phone.diff"
m selinux_policy EmulatteGuestService EmulatteLogReader
m dist
repo manifest -r -o "$DIST_DIR/manifest-pinned.xml"
git -C "$PLAYER" rev-parse HEAD > "$DIST_DIR/player-revision.txt"
printf '%s\n' "$BUILD_NUMBER" > "$DIST_DIR/player-build-number.txt"
archive="$DIST_DIR/aosp_player_cf_arm64-target_files-${BUILD_NUMBER}.zip"
python3 -B "$PLAYER/Android/Image/release/source_target.py" "$archive" \
  --build-number "$BUILD_NUMBER" --tools "$ANDROID_HOST_OUT/bin" \
  --expect-avf "$variant" > "$DIST_DIR/player-target.json"
```

After the second build, even if it fails, run
`player_patches remove reduced-virt`. Verify the phone makefile matches
the pinned revision with
`git -C device/google/cuttlefish diff --exit-code HEAD -- vsoc_arm64_only/phone/aosp_cf.mk`.
Keep the normal two patches for a normal build. The patch helper refuses
to run them while it detects the comparison edit.

## Check what the build included

Run [check_virt.py](release/check_virt.py) in each build shell with the
matching host tools. Set `variant=full` for the first build and
`variant=reduced` for the second. Give it only a trusted local build.

```bash
python3 -B "$PLAYER/Android/Image/release/check_virt.py" "$archive" \
  --tools "$ANDROID_HOST_OUT/bin" --expect "$variant" > "$DIST_DIR/player-avf.json"
```

The command checks the module, signing hook, companion packages, feature
file, tracing port and isolated compilation setting. It lists the sizes of
the extracted files. A null size denotes a link. Review the AppSearch
properties against the full build. Investigate any unexpected file in
the reduced module, including new libraries.

Check that both builds resolve `PRODUCT_FSVERITY_GENERATE_METADATA` to
`true`. Review `fsVerity` in both `player-target.json` reports.
The [source inspector](release/README.md#check-a-source-build-before-signing)
requires both build manifests and their detached signatures. It checks
the paths and link targets of the metadata pairs. Two of the reference phone's 232
entries cover CompOS code, so totals can differ. The [CI signing tool](release/README.md#what-it-does)
regenerates metadata from installed files and checks each pair. The
source signing path still needs that check.

To repeat just the module check on a signed image, pass the extracted
`com.android.virt.apex` in place of the ZIP. The report then has
`targetFiles: null`. This check cannot replace the [kernel comparison](release/README.md#check-the-kernel-and-modules)
for a full build, which also checks the files inside Microdroid.

After signing, run the [VM inventory](release/README.md#find-nested-vm-components-in-a-signed-image)
on each nine-image set with its expected variant. The current check
recognises the data template from build `17174557`. Review the source
build's template if it differs.

In a test release signed with local keys, the inventory found all three
pinned binaries, including the crash dump kernel inside the Microdroid
filesystem. Both development repacks failed release verification because
`system_other` was unsigned. We inspected their contents separately. The
full repack contained the same three binaries. In the reduced repack the
scan found no matching binary, VM filename or additional arm64 boot image
in the supported containers. The private comparison covered 16 logical
partitions, nine populated, plus the boot files and empty data template.
It did not test a signed reduced release.

## Before considering a switch

- Review the target files and the finished signed images separately.
  Recheck all populated partitions, both slots, boot ramdisks, the data
  template, APEXes and nested filesystems. Keep [matching source and
  notices](../../Docs/Licences.md#the-virtualisation-module) for anything
  that survives. A module version or a successful boot cannot prove absence.
- Use [the normal image checks](README.md#check-the-output-before-boot)
  and a fresh private data disk for each build. Check boot, unlock, the
  guest connection and a stable system server across a restart. Run the
  [AOSP test for a device without AVF](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/tests/no_avf/src/com/android/nomicrodroid/test/NoMicrodroidTest.java#42)
  on the reduced guest. Confirm it ran and passed. Repeat the
  [vendor checks](#vendor-compatibility) on both builds and record skips.
- Confirm the table above. Verify that both builds retain the AppSearch
  module and `com.android.appsearch.apk`. Run the standalone
  [AppSearch check](../../Tests/Lab/README.md#check-appsearch) through
  Emulatte's installer. Exercise app installation, launch, WebView, Settings,
  the file picker and a saved personal dictionary entry.
- Keep existing instances on their current image. The [update comparison](release/README.md)
  rejects a missing APEX or package. Test an upgrade separately with
  disposable data and the same trusted signing keys. Keep the existing
  checks in place. A fresh boot does not qualify an in-place upgrade.
