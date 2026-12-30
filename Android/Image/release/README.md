# Re-sign a CI build for release

This tool turns Google's published `userdebug` build into a player image signed only with our keys. It needs no AOSP checkout. It prepares the target files, then runs Android's release signer to build the images.

Test releases from this tool have booted. Keep them private while [redistribution of the CI build](../../../Docs/Licences.md#redistributing-the-ci-build) remains unresolved. The [checks on a Mac](#check-on-a-mac) cover operation and [verified boot](#verified-boot). They cannot establish distribution rights.

Google publishes no `user` build of this target. The tool turns debugging off by property, removes debug files and takes `su` out of permissive mode. [Some debug behaviour is compiled in](#what-stays-different-from-a-source-build) and stays.

## Make the keys once

Each published key gets its own replacement. That is 60 certificates, 42 APEX payload keys and one AVB key.

```sh
Android/Image/release/keys.py /path/to/private/keys
```

The folder must be outside the repository, with mode 0700 and files at 0600. The tool refuses anything else. It passes key paths to the signing tools and never reads or prints a private key. Keys made here have no passphrase, so protect the disk. Keep an offline backup. If you lose a key, installed copies cannot take an update signed with a new one without losing their data.

Never use the same keys for tests and releases. Delete test keys when you finish.

## Build

Use the machine and packages from the [repacker's guide](../remix/README.md#build-on-linux),
plus grep and `fsverity` from fsverity-utils. The build needs `fsverity digest`
with `--out-merkle-tree` and `--out-descriptor`. We tested version 1.4
from Ubuntu 22.04. Allow 40 GB free.

```sh
Android/Image/release/release.py "$HOME/emulatte-release" \
  --keys /path/to/private/keys --version 1
```

Raise `--version` for every release, also if only the patch level changed. It ends up in the build fingerprint, which Android compares to notice an update, and in the [rollback indexes](#rollback-indexes). The fingerprint does not hold the patch level. Two releases with one number look the same to Android, so it skips its update steps. `compare.py` and the app's rule for updates refuse such a pair. The engine's `update` does not compare fingerprints and would take it.

The tool refuses a number that a `*.facts.json` in the work directory already has. Name the facts file or `manifest.json` of each release published from elsewhere with `--earlier FILE`. The tool cannot know of others.

A release carries the composer of the development image. The tool runs [the repacker's composer build](../composer/README.md) with the patches that [payload.json](../remix/payload.json) names, [our resize patch](../goldfish-hwc3.patch) today. The pins, the control builds, the check of a cached build and [the expected result](../composer/README.md#the-expected-result) are the repacker's. The tool then signs the APEX again with our keys, like every other APEX. The first run downloads about 2.7 GB more into `cache/composer` below the work directory and takes about seven minutes longer.

Two options choose another composer. `--composer FILE` installs an APEX you built elsewhere and builds nothing. Nothing here checks how that file was made. `--stock-composer` keeps Google's composer, which cannot resize a display. The first lines of output say which composer the release gets.

`ro.emulatte.composer_sha256` holds the hash of the composer APEX before our signature, or `stock`. A development image from the same checkout reports the same value, and the signed file in the image hashes to another. The revision ends in `-dirty` if [the composer's pins](../composer/README.md#the-expected-result) do not list FILE, because the commit then does not lead back to its source.

The result is a `player-*` folder with the nine images. `super.img` is a raw image of 8 GiB, not an Android sparse one, so the engine can clone it. About 1.9 GB of it is data and the rest is holes. Copy it with a tool that keeps holes, such as `rsync -S`. Beside it are the engine's [key file](#the-key-file), a [facts file](#facts-for-the-packaging-step), a `.signers.json` list and `sign.log`. The log names key files and holds no key contents. The signed target-files archive also records key paths, so the tool deletes it.

## Check a source build before signing

For the [default AOSP player build](../README.md#build-and-record-the-inputs),
run this from the Emulatte checkout with the exact ZIP and numeric
`BUILD_NUMBER` from `m dist`.

```sh
python3 -B Android/Image/release/source_target.py \
  "/path/to/out/dist/aosp_player_cf_arm64-target_files-${BUILD_NUMBER}.zip" \
  --build-number "$BUILD_NUMBER" --product-out "$ANDROID_PRODUCT_OUT" \
  --tools "$ANDROID_HOST_OUT/bin"
```

The command reads the ZIP offline and prints JSON. It records the archive
and userdata template hashes, checks the Android 17 product, patch levels,
debug settings, partitions and rollback indexes, and looks up the installed
APK and APEX signing entries in [the replacement key list](keys.txt).
It reads key names from build metadata and needs no private keys. The system
and vendor SDK versions must both be 37. The guest app's `lib/arm64` link
must point to `/system_ext/lib64/libplayerguest_jni.so`.

With `--product-out`, `guestFiles` compares the EmulatteGuestService and
EmulatteLogReader APKs and the JNI library with the files in this build's
`$ANDROID_PRODUCT_OUT/system_ext`. A stale ZIP can have the same build
number. Run the comparison before signing changes the APKs. To repeat
just this comparison, run [source_guest.py](source_guest.py) with the ZIP
and `--product-out "$ANDROID_PRODUCT_OUT"`.

`composerApexSha256` covers the whole composer APEX before release signing.
The inspector compares the [generated early-init script](../composer/Android.bp)
with that hash. It checks init scripts and build properties, including their
imports in the ZIP, for other assignments to `ro.emulatte.composer_sha256`.
Compare the hash with the APEX in the original target-files ZIP.
Release signing changes the APEX and its hash.

The `otaCertificates` section lists the expected public certificates in
the system and vendor boot copies of `otacerts.zip`. An empty
`META/otakeys.txt` selects the default certificate. A missing file,
an unmapped key or a duplicate certificate blocks signing.
The two copies can differ when the build specifies `extra_ota_keys`
or `extra_recovery_keys`.

The [pinned phone product](https://android.googlesource.com/device/google/cuttlefish/+/2258630a0f683a875b0d84c387e9c4cddd69c406/shared/device.mk#637)
disables compressed APEX packages. The inspector, signing plan, image
audit and update comparison reject an installed `.capex` file.

`signing.removeBeforeSigning` lists the installed
[CTS test shim](https://android.googlesource.com/platform/system/apex/+/2e7861eee6cf9b6621b9ed7b87604e234e98aa9e/shim/Android.bp#19)
and the [CompOS build manifests](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/filesystem/fsverity_metadata.go#183)
to remove under the current player configuration. The engine does not run
nested VMs. The original ZIP must contain both build manifests and their
`.idsig` files. The inspector checks paths, partitions and signing records.
It leaves the input ZIP untouched. Other presigned packages still need a
replacement key.

The `fsVerity` section counts regular file pairs and link pairs by
partition. The inspector applies the [phone's Soong rules](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/fsgen/filesystem_creator.go#977)
to framework files on system and system_ext and to boot inputs on system.
Each needs a matching `.fsv_meta` file. Paired links must point to a
regular pair on the same partition. The inspector reads the link targets
without following them. Missing or extra metadata blocks the build.
This checks coverage. The signer must still regenerate metadata from
the final file contents and compare it with the installed bytes.

The `services` section previews the removal of the [three Cuttlefish
services](#services-that-report-to-the-host) that forward logs, debug
connections and crash reports. It checks the programs and declarations,
then checks the remaining init scripts for commands that would still
launch them. It keeps Android's shared `logcat` program. This check reads
the scripts in the target files. The image audit checks the installed
services again, including those inside APEX packages.

The `policy` section covers the split SELinux policy. For system,
system_ext and product, the inspector hashes each CIL file followed by
its mapping and checks the result against both the partition and ODM
copies. It checks the [guest rules](../../GuestService/sepolicy/private/)
and looks for the guest type and an empty permissive domain bitmap in
the precompiled policy. Those checks cannot prove that the binary came
from the supplied CIL. Record its SHA-256 and compare it after signing.

Use Python 3.10 or later and the host tools from the same build. With
`--tools`, the inspector runs `aapt2` on trusted local APKs and uses
`deapexer`, `debugfs_static` and `fsck.erofs` for the virtualisation module.
Without that option it checks metadata only. Exit 1 lists problems in
`blockers`. Exit 0 covers only the checks requested.

The `virtualisation` section checks the full Android Virtualization
Framework by default. It checks the signing hook, AppSearch, CompOS,
feature declaration and product settings. With host tools it also checks
the module name, version and files, including the kernel, Microdroid image
and U-Boot. A reduced module can have the same version. Use
`--expect-avf reduced` only for the [separate comparison](../reduced-virt.md).

The `compiledOverlays` report checks the eight player settings against
the source XML. The [phone product](https://android.googlesource.com/platform/build/+/db2af4273fbe327f4d082f92e42193fbbedc3d1b/target/product/generic_system.mk#125)
requests [generated product overlays](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/java/rro.go#382)
for the framework, SettingsProvider and SystemUI. The named
`EmulatteFrameworkOverlay` stays on system_ext. The inspector checks
the package and target names, priority, static flag and default signing
registration. It reports the expected replacement certificate and
the hash of each APK. Generated filenames can vary.

Android's [default partition order](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/core/java/android/content/pm/PackagePartitions.java#70)
puts product and system_ext after vendor. Expect Cuttlefish's two user
settings in `lowerPriority`. Review any new partition configuration,
ambiguous definition or more specific resource before signing. Check
the active mappings and values for user 0 after boot. The archive
cannot tell us which overlays Android enabled.

The CI repack uses four named, platform-signed overlays. Compare
`signing.overlays`, `absentRepackOverlays` and `nonPlatformRepackOverlays`
before considering an upgrade. Identical values do not make a missing
package or changed signer safe for existing data.

This check cannot verify a signature, prove what went into a build or
establish redistribution rights. The signing command above still takes
only the pinned CI input. We have tested the inspector with synthetic
archives and confirmed that it rejects the stock CI phone.

## What it does

1. Checks every input against [the repacker's pins](../remix/inputs.ini).
2. Builds the composer from its own pinned sources, unless an option chose another one.
3. Installs [the repacker's payload](../remix/payload.json) into the target files. The guest service, overlays, properties, allowlist, SELinux rules and composer are the ones in the development image.
4. Sets the properties a `user` build sets, names the product `aosp_player_cf_arm64` and the device `player_arm64`, drops the files in [removed.txt](removed.txt) and takes out [three services](#services-that-report-to-the-host).
5. Makes the `su` domain enforcing, compiles the policy with its neverallow checks and installs the result as the precompiled policy. Init then has no reason to compile it at boot.
6. Signs with `sign_target_files_apks` and a mapping for every key in [keys.txt](keys.txt).
7. Builds the images with `img_from_target_files` and adds the stock empty `userdata.img`.
8. Unpacks the finished images and stops if a check fails.

The checks cover AVB hashes, signatures and chains with our key, the engine's own rules, [verify-images.sh](../verify-images.md) against the signed archive, the signer of every APK and APEX including nested APKs, the policy, the removed files and a search for published test keys. Signing changes the composer APEX, so the tool unpacks the signed one and compares every file in it with the APEX that went in.

Both the development repack and the signed image audit read the four
static overlays back from the finished partitions. They check each package,
target and priority, then compare the compiled defaults with the eight
[player settings](../overlay/). The checks include the order of both
Quick Settings lists and the first user's Bluetooth restriction. Each
resource must exist in the target APK. A target that declares overlayable
groups needs a policy review because these overlays omit `targetName`.
Check the active values on a fresh boot too. The Cuttlefish vendor overlay
requests four users and a user switcher, while the player requests one
user and hides the switcher.

Before signing, the tool determines which update certificates each image
needs from the unsigned target files. It checks every name and public
certificate in the signed copies of `otacerts.zip`. It then compares those
ZIPs byte for byte with the system image and vendor boot ramdisk.

Signing changes `framework-res.apk`. The Android 17 signer copies its
`.fsv_meta` file unchanged, leaving a Merkle tree for the old APK.
Before assembly the release tool reproduces the original metadata with
[Android's generator](https://android.googlesource.com/platform/build/+/db2af4273fbe327f4d082f92e42193fbbedc3d1b/tools/releasetools/fsverity_metadata_generator.py#123).
It signs a temporary copy with the platform key and generates the new
metadata from that copy. The real APK still goes through the normal
signer and must match the temporary copy byte for byte.

The final check regenerates the metadata from every covered file on the
installed partitions. It compares both the regular files and the relative
links with the expected layout. This checks the files that remain on the
player. It does not restore the two CompOS build manifests or add a
second signature to the metadata. Android Verified Boot still covers
the partitions.

## Services that report to the host

Before signing, the tool removes three Cuttlefish services from the init scripts and deletes the programs that only they use. [services.py](services.py) holds the list.

| Service | What it does | On a phone's `user` build | In a release |
| --- | --- | --- | --- |
| `seriallogging` | Copies the whole log to a console that the engine writes to `logcat.log` | No | Removed |
| `socket_vsock_proxy` | Forwards vsock port 6520 to TCP port 5555, adb's | No | Removed |
| `tombstone_transmit` | Sends crash dumps, with memory of the app, to the host. Sleeps if the engine names no port | No | Removed |
| `traced`, `traced_probes` | Collect traces when somebody asks for one | Yes | Stays |
| `perfetto_upload_after_reboot` | Runs once after boot and hands over a trace that a reboot cut short | Yes | Stays |
| `profcollectctl_set_property` | Runs once after boot and copies settings for the profile collector | Yes | Stays |
| `incidentd` | Collects the state of system services for incident reports | Yes | Stays |
| `vendor.dumpstate-default` | Adds the vendor's part to a bug report. Starts on demand | Yes, its maker's own | Stays |

The six that stay are AOSP's. `base_system.mk` lists the first five for every build variant.

Release images no longer send all Android logs to the Mac. App logs can contain private data. To include recent messages in a report, use [Help > Collect Diagnostics…](../../../Docs/Privacy.md#diagnostics). The engine tracks [boot milestones](../README.md#boot-milestones) on the kernel console.

Use an engine that lists `updates-in-place` in `avo-vmm --features`. Some older engines waited for the first log byte before raising [rollback indexes](#rollback-indexes) or asking Android to shut down on `SIGTERM`. They never get that byte from a release image.

For a lab test only, `--lab-only-keep-log-stream` keeps `seriallogging` and adds `lab-log-stream` to `ro.emulatte.features`. This sends every log buffer to the Mac without asking. Use test keys and no personal data. Never ship this image.

The [audit](audit.py) reads the finished images. A release fails if it has the service or the lab marker. A lab build with the option needs both. The tool also checks that the other two services are gone. `compare.py` fails if a new release regains any of the three.

### Lab permissions

The audit checks every DEX file in the guest APK for the lab-only `SwipeLock` helper and the `EmulatteLab` trace marker. Either one fails the audit, even when the log option is set.

The log option never allows [virtual windows](../../GuestService/vdm/README.md#permissions). The audit rejects the word `vdm` in `ro.emulatte.features`. Even without that word, it rejects any permission in the [lab manifest](../../GuestService/vdm/AndroidManifest.xml) if the guest APK requests it or a privileged permission list grants it to the guest. It also rejects explicit rules that give `player_guest_app` access to `gpu_device` in the system_ext policy.

The audit always rejects requests and grants for `CAPTURE_VIDEO_OUTPUT`, `CAPTURE_SECURE_VIDEO_OUTPUT`, `RECORD_SENSITIVE_CONTENT` and `ADD_MIRROR_DISPLAY`, even if the lab manifest omits them.

## Compiled app code in system_other

`system_b` in `super` holds `system_other`, 4.6 MB of compiled code for 90 apps. Android copies it to the data disk on its first boot, so that those apps start fast. Nothing in the vbmeta chain covers it. AOSP mounts it without dm-verity, although it carries a hash tree and `product/etc/security/avb/system_other.avbpubkey` is there to check it with.

The tool adds `avb_keys=` with that file to `fstab.postinstall`, and the signer puts our key into it. Android then refuses a partition with another signature, and dm-verity checks each block as Android reads it. The key and the fstab sit in partitions that dm-verity guards too. The tool also deletes the other lines for that mount point. `fs_mgr` would go on to the next line after a failed check and mount the partition without one.

| What happens to `system_b` | What Android does, by its source |
| --- | --- |
| No signature, or another key | It does not mount the partition and copies nothing. Those apps start slower at first |
| A changed block | The kernel repairs it or restarts Android, as for any other partition |
| The one from an older release of ours | It mounts it. `libfs_avb` has no rollback check here |

The engine checks the partition too, at every start, and there the [rollback index](#rollback-indexes) counts. An engine that lists `updates-in-place` also gives Android the partition's signed contents and the partition table from memory, as it checked them. A change in the file after the start then has no effect. The hash tree still comes from the file.

`--without-system-other` builds a release without the partition's contents and without the copy step. It is there to measure what the copy is worth.

## Traps in the standard signing flow

The [AOSP guide](https://source.android.com/docs/core/ota/sign_builds) suggests `-d` with a key folder. On this build that is not enough.

- `-d` leaves APEX containers, APEX payloads, NFC and Bluetooth on published keys. The run then stops at the ART APEX, because `otatools.zip` lacks that test key. The error blames ML-DSA support.
- The signer has no option for `vbmeta_system_dlkm` and `vbmeta_vendor_dlkm`. It leaves them on the AVB test key and reports success. The tool puts our key in `misc_info.txt` first.
- It accepts `--avb_system_other_key` and then leaves `system_other` unsigned, because the stock `misc_info.txt` has no entry to update. The tool adds one.
- It replaces certificates in `mac_permissions.xml` only if it finds the published ones by relative path. Otherwise it skips them without an error. Run it from the unpacked `otatools`.
- The [signer](https://android.googlesource.com/platform/build/+/db2af4273fbe327f4d082f92e42193fbbedc3d1b/tools/releasetools/sign_target_files_apks.py#1431) uses the certificate paths as filenames inside `otacerts.zip`. A temporary link named `emulatte-keys` keeps the build machine's directory names out of both copies. The signing log and target files can still contain private paths.
- It skips APEXes marked `PRESIGNED`. The CTS shim APEX is one, and the public test key signed the privileged app inside it. The tool removes it.
- APEXes that share a name need one payload key, or `apexd` installs none of them. That applies to the two composers, three KeyMint, two Gatekeeper and three camera APEXes.

## What stays different from a source build

| Gap | Effect |
| --- | --- |
| `init` and `fs_mgr` compiled for `userdebug` | `init` accepts permissive SELinux and a first-stage console if the boot configuration asks. Only the engine writes that. `init` also reads `/data/local.prop`. `fs_mgr` still allows writable overlays on system partitions once dm-verity is off, so the engine attaches `vbmeta` and `super` read-only. |
| `userdebug` SELinux rules | The platform policy keeps 354 debug-only allow rules that do not name `su`. The image has no permissive domain. |
| Debug variants inside APEXes, such as `adbd` | `adbd` allows root only while `ro.debuggable` is 1. |
| `system_other` in slot B | A source build mounts it without a check. Ours [checks it](#compiled-app-code-in-system_other). |
| Security fixes | We cannot patch the framework ourselves. A fix needs a newer build from Google. |
| Display overlay | The repack uses a static overlay in system_ext. The phone product requests generated overlays on product. Check where the source build installs the display setting. |
| Kernel | The same Google build either way. |

An exact `user` platform policy is within reach. `system/sepolicy` at the pinned commit rebuilds Google's `userdebug` policy statement for statement, and the `user` variant links with the other partitions once their own debug rules go. It needs `checkpolicy` from the pinned `external/selinux`.

Three published keys still appear in two packages. Two sit in files for nested VMs. The third is a check in WebView, which connects to Samsung's stylus service if Samsung or the AOSP platform test key signed it. [audit.py](audit.py) lists them. Android does not accept any of them as a signer for this image.

## Verified boot

The release engine, `avo-vmm`, checks the signed images against the supplied AVB public key. Ask an engine what it does with `avo-vmm --features`.

| Word | What the engine does |
| --- | --- |
| `verified-boot` | Checks the images as described here. The app refuses a release engine without the word, and passes the key to one that has it |
| `min-rollback` | Knows `--avb-min-rollback` |
| `updates-in-place` | Has the [update commands](#replace-a-release-and-keep-the-data) and keeps the rollback indexes as described below |
| `instance-state` | Reports the instance's disks and boot state. The app needs this to start Android |
| `local-network-guard` | Blocks local network access by default. The Mac packaging script requires it |
| `guarded-revert` | Lets the app return automatically only if the pending disks have never started |

On an M3 Pro, the release engine [booted, updated and reverted](../../../Tools/Engine/README.md#test-status) a disposable instance using builds `17174557.1` and `17174557.2` signed with the same test keys. The developer engine skips verified boot and reports orange.

`release.py` runs the same checks on the finished images, in [engine.py](engine.py), and stops if one fails.

| The engine requires | How the flow meets it |
| --- | --- |
| `vbmeta` signed with the key in `--avb-key` | `avb.pem` signs it |
| Every chained vbmeta signed with the key that `vbmeta` names, with zero flags and no further chain | One key signs all. The five chains are `boot`, `init_boot`, `vbmeta_system`, `vbmeta_system_dlkm` and `vbmeta_vendor_dlkm` |
| A rollback location other than 0 for each chain | Locations 2, 3, 1, 5 and 4 from the stock build. Ours must also differ from each other |
| A signed hash for `boot`, `init_boot` and `vendor_boot` | The first two carry their own. The hash of `vendor_boot` is in `vbmeta` |
| `system_other` signed with the same key, with a SHA-256 hash tree of 4 KiB blocks | The flow signs it. The engine allows an image without one, and so does the flow with `--without-system-other` |
| At most 64 KiB for each vbmeta, 2 GiB for each image it hashes and 1 MiB of partition table | The flow measures all three |

For `update` the engine also reads four signed properties, `com.android.build.system.os_version` and the `security_patch` of `system`, `vendor` and `boot`. It refuses a new release that lacks one, or that has a lower version or date than the release in the instance. The flow stops if they are missing or differ from Android's own `ro.` properties, which the [facts file](#facts-for-the-packaging-step) holds.

Android then gets `green`, `locked` and the digest of our key. Its init checks the vbmeta digest and dm-verity checks the other partitions as Android reads them.

### The key file

Each run writes `player-*.avbpubkey` beside the image folder, in the format the engine takes. The tool also prints its SHA-256. The file is public.

One key has three names. This is the way it takes.

1. `release.py` writes `player-*.avbpubkey`.
2. You pass that file to `Tools/Release/package.sh` with `--avb-key`.
3. The app carries it as `Contents/Resources/Emulatte.avbpubkey` and writes the checked bytes to a private folder. It passes the copy's path to the engine.

The app must bring the file itself. The app's signature then protects it. Never take the key from an image folder or a download, because any image can bring a key that matches itself.

`avbtool info_image --image vbmeta.img --output_pubkey FILE` recovers the key from an image. Compare its SHA-256 with a trusted record before using it.

### Rollback indexes

The release engine records the rollback indexes when it creates an instance. It keeps the highest index of each signed struct and refuses a release with a lower one. An update raises the indexes only at `update-confirm`. A pending update leaves them alone.

Stock uses 1796428800 in all seven signed structs, the time of the December 2026 patch level. The flow adds the release number to it. Release 3 has 1796428803. A later patch level is always higher, and so is a later release on the same one.

The index is a security floor. After an update is confirmed there is no way back, whatever the index says. KeyMint upgrades its keys to the newer patch level and Android version and then refuses them under an older one. Two releases on the same patch level could share keys, but the older one would meet app data from its own future. Replace a bad release with a newer one. Only a pending update can be [undone](#replace-a-release-and-keep-the-data).

`--rollback N` gives a release the index of release N instead of its own. No instance that confirmed a release after N takes it. Leave the default.

**Keep `--avb-min-rollback` at or below the previous release's index for as long as people update from it.** The app passes that floor to the engine, and it also holds for going back. If an update to release 2 is pending and the floor is release 2's index, `update --revert` ends with exit 78 and `rollback`. If release 2 does not start either, the person cannot reach their data until an app passes a lower floor. So leave the floor alone in the app version that brings release 2, and raise it later. `rollbackIndex` in the facts file of the oldest release that must still start is the right value.

### When the engine refuses

| Exit code | Meaning |
| --- | --- |
| 78 | The image did not pass. The last line on standard error reads `error: verified boot: <partition>: <word>: <reason>`. Nothing ran, unless dm-verity found the damage later |
| 79 | The instance's disks were made in another boot state or with another key. They are unchanged |

An engine that lists `updates-in-place` has more codes. 80 means that an update did not happen, 81 that the instance is busy, missing or damaged, or that an earlier engine made it, and 82 that Android asked to erase its data while an update is pending. **Never erase the data of a pending update.** Go back instead.

KeyMint ties its keys to the boot key and the locked state. That is why an instance made with the developer engine cannot open its data under the release engine. Start release instances fresh.

### When the kernel repairs a block

The partitions carry error correction, so dm-verity repairs small damage and Android goes on. Exit code 78 follows only if a block is beyond repair. The 6.18 kernel prints these lines.

| Line | Meaning |
| --- | --- |
| `device-mapper: verity-fec: 254:3: FEC 1234: corrected 5 errors` | The kernel worked out a repair for block 1234 of that device. 5 counts the wrong bytes in all blocks it used for that, not only in this one |
| `device-mapper: verity-fec: 254:3: FEC 1234: failed to correct`, then a reason | The repair did not give the right hash |
| `device-mapper: verity: 254:3: data block 1234 is corrupted` | Beyond repair. The kernel restarts Android. `metadata block` means a block of the hash tree |

To count repairs, count different pairs of device and block with a `corrected` line and no `is corrupted` line. Three things make that a rough number.

- One repair can print several `corrected` lines. The kernel prints them before it checks the hash, so a failed repair can have one too.
- The kernel drops lines when many come at once.
- It repairs what it hands to Android, not the file. The same block shows up again each time it is read from the disk.

The kernel's own count, also of successful repairs only, is in the device's status from `dmctl status`, which needs root. The messages come from `drivers/md/dm-verity-fec.c` and `dm-verity-target.c`.

### What nothing checks

- The partition table in `super` is unsigned, as on any Android device. It can point a partition at other blocks, but dm-verity then refuses their contents. The table has two copies and Android reads the second when it refuses the first. The tool wants both to be the same and `system_b` to be named once.
- The empty `userdata.img` template is unsigned. The engine's `--data-size-gib` avoids it.
- Whoever can write to the instance folder can change the stored rollback indexes. The floor in `--avb-min-rollback` is out of their reach, because the signed app passes it.

## Replace a release and keep the data

Android treats a new system over an existing data disk like an over-the-air update. It does not check first whether the two fit. With a wrong pair it deletes app data, asks for a wipe or hangs without the data disk. So compare the two releases before you publish the second.

```sh
Android/Image/release/compare.py OLD-FOLDER NEW-FOLDER
```

The tool reads both from the finished images. It prints one line for each check and exits with 0 only if all pass, 1 if a rule forbids the update and 2 if it cannot read a release. It takes the signing tools from the cache of `release.py`, next to the new release. Name another work directory with `--work`. Reading a release takes about a minute.

| Check | If it fails |
| --- | --- |
| Same AVB key | KeyMint binds every key to it. The data disk stays shut for good |
| Every package and APEX still there, with the same signers | Android deletes the data of a system package that is gone. Another signer breaks permissions and shared user IDs |
| Same shared user IDs, and one signer for each | A package that moves loses its files. Two signers in one shared user stop the boot |
| Another fingerprint | Android skips its update steps. The engine does not check this |
| No lower rollback index | The engine refuses the image |
| A signed Android version and signed patch dates that match Android's own | The engine's `update` goes by the signed ones and refuses a release without them |
| No lower SDK level, OS version or patch level | KeyMint upgrades its keys to a new level and refuses them under an older one |
| No lower app or APEX version | The app meets data from its own future |
| Same `userdata` and `metadata` lines in the fstab, same encryption settings, same page size | Android hangs without the data disk, or init asks for a wipe |
| Same Keystore namespaces | Stored keys, the lock screen's among them, belong to nobody |
| Not debuggable, and no [service that reports to the host](#services-that-report-to-the-host) regained | The data survives, but others can read it |

A failed line gives the reason with its place in the Android source, and the fix.

### With the engine's update commands

Use these if `avo-vmm --features` lists `updates-in-place`. Stop the engine before either command. For a [manual update test](../../../Tests/Acceptance/README.md#check-data-across-a-signed-update), use the [test starter](../../../Tests/Acceptance/README.md#use-an-engine-without-named-sockets) for every boot.

```sh
avo-vmm update NEW-FOLDER --instance DIR --avb-key FILE --avb-min-rollback INDEX
avo-vmm update --revert --instance DIR --avb-key FILE --avb-min-rollback INDEX
```

The first copies the new release into the instance and clones the data disks. The next start runs the new release on the clones, and the old release and its disks stay as they were. The instance is then `pending`. The image folder on the command line of a start has no effect once there is an instance, so starting with another folder is not an update.

- **Confirm** after the first unlock. Check that `image.info` returns the `fingerprint` from the new release's facts file. Read `current` from `avo-vmm state --instance DIR` and send `update-confirm <number>` over the test starter's manager `control.sock`. When Emulatte manages the update, it checks the fingerprint and sends the confirmation over its private control connection. No named socket is available then. The engine itself does not check the fingerprint.
- **Go back** with `--revert` at any time before that. The old release continues with its own disks, also if the new one had a later patch level. What the person did since the update is lost. The [floor](#rollback-indexes) must permit the old release. Going back by hand in the app turns off accessibility sharing. An automatic return from an unused release keeps your choice.
- **A mixed release** is refused before anything runs, with exit 78 and `<partition>: hash`. The engine compares one block of each partition in `super.img` with the signatures.

### By hand, with an older engine

This procedure is for old test images only. An engine that lists `verified-boot` and not `updates-in-place` keeps `super.img` and `vbmeta.img` in the instance and reads the other images from the release folder. Swap both files in one step and start it with the new folder.

| Half done | What the check at the start says |
| --- | --- |
| `vbmeta.img` is old, or the folder is | Exit 78, `vendor_boot: hash` |
| `super.img` is old | **It passes.** Of `super` it checks only `system_other`, which is signed on its own |

In the second case dm-verity should stop Android when it reads the first block. This is for tests only. An instance made that way does not start under an engine that lists `updates-in-place`, which answers with exit 81.

The tool compares two releases. It cannot see what an app does to its own data, or whether NEW boots.

### Facts for the packaging step

`release.py` writes `player-*.facts.json` beside each release. To recreate
that JSON from a finished release, run `compare.py facts FOLDER`. Tool
downloads report progress on standard error.

The standalone command requires all nine images. It checks that Android
agrees with the signed OS version and patch dates, that debugging is off
and that the three [host reporting services](#services-that-report-to-the-host)
are absent. A lab image with the log stream enabled fails this check.
Use the original build record to confirm the intended release number
and rollback index. Recreating the JSON does not repeat the full build audit.

| Field | Content |
| --- | --- |
| `kind`, `format` | `emulatte-image-facts` and `1` |
| `identity` | A digest over the names and hashes of the nine images |
| `android` | `avbKeySha256`, `fingerprint`, `rollbackIndex` and the three dates in `securityPatch`. The packaging step copies this part |
| `release`, `sdk`, `osVersion` | The release number, the SDK level and the Android version |
| `rollbackIndexes` | The index of each signed struct |
| `signersSha256` | A digest over all packages and APEXes with their signers |
| `composerServiceSha256` | The hash of the display composer's program inside the signed APEX. `ro.emulatte.composer_sha256` in the image is the hash of the whole APEX before our signature, as the pins list it. The two name the same composer and are never equal |
| `virtualizationModule` | The version of `com.android.virt.apex`, or `null` without it. The full CI module contains [two more kernels and U-Boot](#licences). The version alone cannot distinguish the [reduced source build](../reduced-virt.md). |
| `debuggable`, `secure` | From `ro.debuggable` and `ro.secure`. The tool stops unless they are `false` and `true` |
| `watchedServices` | Which services of the [table above](#services-that-report-to-the-host) the release has |

Equal signer digests mean the same packages and APEXes with the same signers. Different ones can also mean that a package came or went, so run the comparison then.

### Check the kernel and modules

On the Linux builder, use the finished release folder and the work directory
from `release.py`. Keep the target files, OTA tools and JDK in its cache.
The command checks their pinned hashes and stops if any input is missing.
It runs offline.

```sh
Android/Image/release/kernel.py "$RELEASE" --work "$HOME/emulatte-release" > "$RELEASE.kernel.json"
```

Match `identity` to the [facts file](#facts-for-the-packaging-step). The
command checks verified boot, compares the kernel in `boot.img` and its
embedded configuration with `BOOT/kernel` and `META/kernel_configs.txt`,
then compares every `.ko` path and hash in the vendor ramdisk,
`system_dlkm` and `vendor_dlkm` with the original target files. A module
in two places counts twice in `copiesByPartition` and once in
`distinctModuleHashes`.

The `virtualization` section covers the other two kernels and U-Boot. The
command extracts `com.android.virt.apex` from both the pinned target files
and the installed system. It opens the Microdroid image inside each copy
to find the crash dump kernel. Both sets of binaries must match the
[Android CI hashes](../../../Docs/Licences.md#the-virtualisation-module).

For the Microdroid kernel, `fileSha256` includes verified boot metadata
and changes when we sign the module again. The command checks the signature,
the size in the footer and the signed digest. It compares `sha256` over
the original kernel bytes with Android CI. For the crash dump kernel and
U-Boot the comparison covers each entire file.

The hashes identify the binaries in this image. Keep the sources, build
scripts and notices for each component with the release.

### Collect kernel and bootloader sources for review

Use the three input directories from the [phone](#rebuild-the-phone-kernel-and-drivers),
[nested kernel](#rebuild-both-nested-kernels) and [U-Boot](#rebuild-the-stock-bootloader)
instructions below. Set `PHONE`, `AVF` and `UBOOT` to their respective `WORK` paths.
Choose a new directory `NEW` outside the checkout and the inputs. Its parent must exist.
Run this offline in the Emulatte checkout. The export contains the rebuild
scripts and their inputs. The exporter itself stays in the checkout.

```sh
python3 -B Android/Image/release/kernel_sources.py "$PHONE" "$AVF" "$UBOOT" "$NEW"
```

The export contains the source trees, four build manifests, build scripts and
notices. In `manifest.json`, `sources` records SHA-256 hashes of individual files
and Git tree IDs computed with SHA-256. Preserve symbolic links and executable
bits when moving the trees. `buildFilesAndNotices` records file hashes.

To test a rebuild, unpack a fresh copy and supply the tools listed under
`requiredToolsNotIncluded` at their recorded paths. Use the tool versions and
host dependencies below. Run the offline steps from the exported directory
with `phone-build`, `avf` and `uboot` as the respective input directories.

Keep this export private for review. It excludes build outputs, signing keys
and images. For the binaries selected for release, retain the original
`BUILD_INFO` records, expanded configurations, build rules and comparison
reports separately. Check [the remaining source and licence requirements](../../../Docs/Licences.md#what-a-binary-distribution-of-the-image-has-to-provide)
against the final build.

### Rebuild the phone kernel and drivers

The [offline builder](rebuild_phone_kernel.py) reproduces the ARM64 build
steps for [kernel build 16041044](../../../Docs/Licences.md#kernel-and-modules).
It builds the generic kernel, the virtual device modules and five external
drivers. It leaves the Android images untouched.

Use x86-64 Linux with Bash, Python 3.10 or later, `python3-absl`, a C
development environment, GNU Make, Perl, Flex, Bison, bc, pkg-config,
OpenSSL, pigz with standard zlib, xz, Git, curl, GNU tar and GNU coreutils.
Install the development headers for libelf, libdw, OpenSSL and zlib.
The sources, tools and build outputs occupied about 12 GiB before filesystem
compression on Ubuntu 22.04. Allow extra space for Git and temporary files.

Start in the Emulatte checkout. Set `WORK` to a new absolute directory
outside the checkout. Use a path without spaces or shell metacharacters.
Fetch the manifest first. The builder checks its hash before listing
the [25 inputs](phone-kernel.txt). Use a shallow Git fetch for the large
kernel tree. Export the other trees and individual files from Gitiles.

```bash
set -euo pipefail
umask 077
mkdir "$WORK"
builder=Android/Image/release/rebuild_phone_kernel.py
ci=https://ci.android.com/builds/submitted/16041044/kernel_aarch64/1/raw
fetch_phone_input() {
    curl --proto '=https' --proto-redir '=https' -fLsS "$1"
}
fetch_phone_input "$ci/manifest_16041044.xml" > "$WORK/manifest.xml"
python3 -B "$builder" "$WORK" --list > "$WORK/inputs.txt"
while read -r kind name url; do
    target="$WORK/$name"
    if [[ $name == phone/common ]]; then
        commit=7db742ad9d16a7d148b90d8d776f0dcf046bd2c0
        mkdir -p "$target"
        git init --bare -q "$WORK/kernel.git"
        git --git-dir="$WORK/kernel.git" fetch --depth=1 --no-tags \
            https://android.googlesource.com/kernel/common "$commit"
        git -c core.autocrlf=false --git-dir="$WORK/kernel.git" archive "$commit" | tar -x -C "$target"
    elif [[ $kind == tree ]]; then
        mkdir -p "$target"
        fetch_phone_input "$url" | tar -xz -C "$target"
    else
        mkdir -p "$(dirname "$target")"
        fetch_phone_input "$url" | base64 -d > "$target"
    fi
done < "$WORK/inputs.txt"
chmod u+x "$WORK"/tools/{bindgen-191,phone-dtc,phone-pahole,phone-libc_musl.so}
```

Run the rest offline. Choose a new output directory for each build.
The builder verifies the files and Git tree hashes, checks Kleaf's Python
dependencies and builds Toybox and pahole 1.31. It derives the symbol
lists from the kernel sources. The device build uses Android's pahole 1.27
and the generic kernel's symbols. Kleaf generates the external driver
makefiles.

```bash
out="$WORK/out"
python3 -B Android/Image/release/rebuild_phone_kernel.py "$WORK" "$out"
GKI="$out/gki/android17-6.18/common"
DEVICE="$out/device/android17-6.18/common"
EXTERNAL="$out/ddk/out/android17-6.18/common-modules"
CLANG="$WORK/tools/clang-r584948c"
```

Keep the output private. Kbuild generates a fresh module signing key in
`$GKI/certs/signing_key.pem`. Never publish it or use it for a release.
The [comparison below](#compare-a-phone-kernel-build) needs only the public
certificate. Our build matched the kernel outside its certificate and
build ID. The standard build gives the Wi-Fi module eight fewer type
records. A [separate rebuild](#replay-the-device-driver-build) reproduced
all 51 virtual-device drivers byte for byte.

### Compare a phone kernel build

The [offline comparison](compare_phone_build.py) reads the output of a
local ARM64 build and the original target files from the image cache.
Use [kernel build 16041044](../../../Docs/Licences.md#kernel-and-modules).
Its manifest pins the kernel, external drivers and Clang r584948c.

Set `TARGET_FILES` to the absolute path of the original ZIP under the
release work directory at
`cache/17174557-aosp_cf_arm64_only_phone-userdebug/aosp_cf_arm64_only_phone-target_files-17174557.zip`.
Use a path without symlinks or `..`. In an export, set `WORK="$PWD/phone-build"`
from the export root before running the offline build.
Use the paths from the [phone build](#rebuild-the-phone-kernel-and-drivers)
or set `GKI` and `DEVICE` to the respective Kbuild output
directories containing `.config`, `Module.symvers` and `modules.order`.
Keep the generic kernel's `Image` under `arch/arm64/boot`, its `vmlinux`,
`System.map`, `certs/signing_key.x509` and `kernel/kheaders_data.tar.xz`.
Use the original unsigned modules in the build trees. Set `EXTERNAL` to
the output directory containing `virtual-device` and `virtio-media`.

```sh
python3 -B Android/Image/release/compare_phone_build.py \
    "$TARGET_FILES" "$GKI" "$DEVICE" "$EXTERNAL" \
    --llvm-bin "$CLANG/bin" > "$WORK/phone-build.json" || {
        status=$?
        [ "$status" -eq 2 ] && [ -s "$WORK/phone-build.json" ] || exit "$status"
        echo "Review unresolved modules in $WORK/phone-build.json" >&2
    }
```

The command checks the ZIP, tool hashes, configurations, symbol lists
and module paths. It checks every byte of the kernel outside the GNU
build ID and the build's public certificate. The certificate must match
the local kernel's public file. The report gives both original and local
hashes. The command never needs a private key.

The tool strips debug sections from temporary copies and checks all 169
installed paths. Eight copies repeat in the ramdisk. Each distinct module
gets one result.

| Result | What matched |
| --- | --- |
| `exact` | All bytes of the installed driver |
| `beforeSigning` | All bytes before Android appended a module signature. The tool reads the signature length from the pinned file. It does not verify the signature. |
| `reordered` | The ELF contents outside the final BTF section and its size and offset fields, plus every type, name and ordered reference after matching type IDs one to one |
| `unresolved` | All bytes outside those BTF fields and section. The tool could not match every type and reference. |

Exit 2 with a JSON report means at least one module has unresolved type
metadata. The shell keeps that report for the replay below. Both clean
builds gave 105 `beforeSigning`, five `exact`, 50 `reordered` and one
`unresolved` result, `cfg80211.ko`. Investigate any other unresolved module.
An invalid input or other binary difference stops the comparison
with an error. Exit 0 allows the first three results. Use [the release
check](#check-the-kernel-and-modules) to verify the actual installed files.
It still requires all original hashes.

### Replay the device driver build

Use this optional [offline check](replay_phone_drivers.py) to investigate
the device modules that differ in BTF. It relinks each driver from the
original object files in `$out`. It leaves the two build trees and the
standard comparison report unchanged. It needs no private key.

Use the x86-64 Linux setup above, GNU patch, the completed phone build
and the original `TARGET_FILES` ZIP. Fetch these two source trees from
the [manifest for Android's host tools](https://android.googlesource.com/kernel/prebuilts/build-tools/+/484fbc79adb06e140839221736e08bd5939db17e/manifest.xml).
The source export includes the diagnostic, [patch](pahole-order.patch)
and [compilation orders](phone-driver-order.txt). Supply these two extra
tool sources separately. The exported `tools/dwarves` tree builds pahole
1.31 for the generic kernel. Replay needs 1.27 in `driver-tools/dwarves`.

```bash
set -euo pipefail
sources="$WORK/driver-tools"
mkdir "$sources"
for entry in dwarves:bd664d9efa0826ade58e5cd68da92c2961dcd5dc \
             libbpf:4da3600e7890ac8761bb10c45e0da18c2e61dce0; do
    name=${entry%:*}
    mkdir "$sources/$name"
    url="https://android.googlesource.com/platform/external/$name/+archive/${entry#*:}.tar.gz"
    curl --proto '=https' --proto-redir '=https' -fLsS "$url" | tar -xz -C "$sources/$name"
done
```

Run offline from the checkout or the exported directory.

```sh
python3 -B Android/Image/release/replay_phone_drivers.py \
    "$WORK" "$out" "$sources" "$TARGET_FILES" > "$WORK/driver-replay.json"
```

The tool verifies the phone inputs and both extra Git trees. It builds
pahole 1.27 with a change to how the DWARF loader schedules work. With
that change disabled, the new tool and Android's prebuilt must reproduce
the same shorter Wi-Fi module with `-j --reproducible_build`. Its
`controlSha256` starts with `9c99770bb403`. Replay then uses `-jN` with
one encoder for each of the N compilation units and an explicit order.

Each row in the order file lists a module and the zero-based positions
of its compilation units in the linked ELF. The first unit starts the
primary encoder. Each other unit gets its own encoder. To find matching
orders we compared the sequence of function names in Android's BTF with
the symbols in the local object files, then tried different positions
for units with few or no functions. Several orders can produce identical
bytes, so this cannot tell us which one Android used.

The diagnostic runs the original BTF encoder, resolves type IDs and strips
debug sections. It compares the result with every installed copy in the
target files. Any byte difference fails the command. It reports the
driver sizes, paths and SHA-256 hashes and discards the temporary binaries.
Our `driver-replay.json` reported `exact=51`. The rebuilt Wi-Fi module's
hash starts with `2b6712370f3e`. Check all 169 installed paths separately
with [the release check](#check-the-kernel-and-modules).

### Rebuild both nested kernels

The [offline rebuild](rebuild_avf_kernels.py) checks the two ARM64 Linux
kernels inside Android's full virtualisation module. Each uses its own
kernel sources, Rust toolchain and build timestamp. Neither enables Rust,
but the compiler probes affect the recorded configuration. Both builds
use the same Clang, NDK sysroot and five host files. Those five files have
identical contents in both manifests.

On x86-64 Linux, use Bash, GNU Make, a C development environment, Python
3.10 or later, Perl, Flex, Bison, bc, pigz, Git, curl, GNU tar and GNU
coreutils. Start in the Emulatte checkout. Set `WORK` to a new absolute
path outside the checkout, free of whitespace and colons. The two source
trees, shared tools and outputs used about 5.6 GiB on Ubuntu 22.04.
Allow additional space for the bare Git repository and downloads.

Fetch the inputs once. The kernel exports use Git so the build directory
contains only the tracked source files.

```bash
set -euo pipefail
mkdir "$WORK"
android=https://android.googlesource.com
ci=https://ci.android.com/builds/submitted
git init --bare -q "$WORK/kernel.git"

export_kernel_source() {
    local dir="$WORK/$1" build=$2 commit=$3
    mkdir -p "$dir/common"
    curl -fLsS "$ci/$build/kernel_${1}_aarch64/1/raw/manifest_$build.xml" -o "$dir/manifest.xml"
    git --git-dir="$WORK/kernel.git" fetch --depth=1 --no-tags "$android/kernel/common" "$commit"
    git -c core.autocrlf=false --git-dir="$WORK/kernel.git" archive "$commit" | tar -x -C "$dir/common"
}
export_kernel_source microdroid 15373265 6302a0abb9ea64263f0297145ba7c13819e4313e
export_kernel_source crashdump 14882719 9d9c7472ef9e4400d2d360e19df0fade98591607

export_kernel_tool() {
    mkdir -p "$WORK/$1"
    curl -fLsS "$android/$2/+archive/$3.tar.gz" | tar -xz -C "$WORK/$1"
}
export_kernel_tool tools/clang-r536225 platform/prebuilts/clang/host/linux-x86 77c95e8253c2c82ffd4fee92c0ad9f5ac1e8ca04/clang-r536225
export_kernel_tool tools/ndk-26 toolchain/prebuilts/ndk/r26 e535051ebc04204cec44bde38f62385d63180388/toolchains/llvm/prebuilt/linux-x86_64/sysroot
export_kernel_tool microdroid/rust platform/prebuilts/rust 4c613cfb8c5ca9689614fb2110bfd03a2a2f641a/linux-x86/1.82.0.p1
export_kernel_tool crashdump/rust platform/prebuilts/rust 8d38f3f31e9a0c9a5cb537b9f73da400bedb9a75/linux-x86/1.82.0

host="$WORK/tools/avf"
mkdir -p "$host/bin" "$host/lib64"
export_kernel_file() {
    curl -fLsS "$android/$1/+/$2/linux-x86/$3?format=TEXT" | base64 -d > "$host/$3"
    chmod +x "$host/$3"
}
export_kernel_file platform/prebuilts/clang-tools c03d5bc912878cdcbdc38fcb003e94116b978956 bin/bindgen
for file in bin/dtc bin/pahole lib64/libc++.so lib64/libfdt.so; do
    export_kernel_file kernel/prebuilts/build-tools 811c6e2938d53b3c318d7635b03931601a68c765 "$file"
done
```

Run either build offline. The script checks the manifest and SHA-256 Git
trees before running the tools. It creates a fresh `out` directory under
the selected kernel. Keep the relative output path as shown. It appears
in debug data that affects the vDSO build ID.

Microdroid embeds its compressed configuration. Use pigz with standard
zlib. Pigz 2.6 with zlib 1.2.11 and pigz 2.8 with zlib 1.3.1 produced
the same 17,749 bytes as Android. GNU gzip and a build of pigz with
zlib-ng produced different bytes. The script checks the compressed
stream before compiling Microdroid. The crash dump kernel omits it.

```bash
python3 -B Android/Image/release/rebuild_avf_kernels.py microdroid "$WORK"
python3 -B Android/Image/release/rebuild_avf_kernels.py crashdump "$WORK"
```

The script checks the expanded configuration before and after compilation,
then compares `out/android16-6.12/common/arch/arm64/boot/Image` with
[Android's hashes](../../../Docs/Licences.md#the-virtualisation-module).
On 29 December 2026 both outputs matched the complete kernel payloads.
This check leaves the phone images and their verified boot metadata untouched.

### Rebuild the stock bootloader

The [offline rebuild](rebuild_uboot.py) checks the ARM64 U-Boot that Android
ships inside `com.android.virt`. It uses the same binary hash as
[`kernel.py`](#check-the-kernel-and-modules). It leaves the Android images
alone. Keep the [licence review](../../../ThirdParty/Android/Boot.md#boot-configuration-needs-a-licence-review)
open even if both checks pass.

On x86-64 Linux, use Bash, GNU Make, a host C development environment,
Python 3.10 or later, Perl, Flex, Bison, bc, xxd, the device tree compiler,
curl and GNU tar. Start in the Emulatte checkout. Set `WORK` to a new
absolute path without spaces, outside any Git checkout. The unpacked
sources, tools and build occupied 1.9 GiB on Ubuntu 22.04. Keeping the
compressed archives separately took another 1.1 GiB.

```bash
set -euo pipefail
mkdir "$WORK"
ci=https://ci.android.com/builds/submitted/16106771/u-boot_crosvm_aarch64/1/raw
curl -fLsS "$ci/manifest_16106771.xml" -o "$WORK/manifest.xml"
fetch_bootloader_source() {
    mkdir -p "$WORK/$1"
    curl -fLsS "https://android.googlesource.com/platform/$2.tar.gz" |
        tar -xz -C "$WORK/$1"
}
fetch_bootloader_source u-boot external/u-boot/+archive/9d63f7b17f6915f6fccf9f7941df675449466b27
fetch_bootloader_source bootable/libbootloader/libxbc bootable/libbootloader/+archive/e51122a59fb87ff25079cfd0980b49a6b4f78649/libxbc
fetch_bootloader_source external/dtc/libfdt external/dtc/+archive/6ab7e35a241f6b1513c4701c66fe479ab040eafb/libfdt
fetch_bootloader_source clang prebuilts/clang/host/linux-x86/+archive/d0df21740e19a86de8e0b82b07f1d506af64093a/clang-r596125
python3 -B Android/Image/release/rebuild_uboot.py "$WORK"
```

The script checks the manifest and each exported tree, including executable
bits and symlinks, before running the compiler or build scripts. Gitiles
leaves the unused mbedTLS framework submodule empty. The U-Boot hash covers
that export. Use the source directories as shown so the relative links to
`libxbc` and `libfdt` work.

The script runs Make with the [Android configuration fragments](https://android.googlesource.com/platform/external/u-boot/+/9d63f7b17f6915f6fccf9f7941df675449466b27/BUILD.bazel#15).
It requires a new `out` directory and checks the expanded configuration
before compilation. In the 29 December 2026 rebuild, all 769,192 bytes of
`out/u-boot.bin` and the complete [System.map](https://ci.android.com/builds/submitted/16106771/u-boot_crosvm_aarch64/1/raw/System.map)
matched Android CI. The unstripped ELF differed in debug information.
Keep `out/.config`, `out/u-boot.map` and the object command files for the
source review. The link map identifies the object behind each symbol.

### Find nested VM components in a signed image

On the Linux builder, run this on a trusted release folder. Use the work
directory from `release.py` with the pinned OTA tools and JDK in its cache.
The check runs offline and writes its temporary files under that directory.

```sh
Android/Image/release/virt_inventory.py "$RELEASE" --work "$HOME/emulatte-release" \
  --expect full > "$RELEASE.avf.json"
```

Match `identity` and `avbKey` to the release records. The command checks
Android Verified Boot before extraction and hashes all nine images again
afterwards. It accepts only the empty data template from build `17174557`.
We checked the expanded F2FS image with `fsck.f2fs` and found only the
root directory and three quota inodes. Inspect a new template separately
before updating its hash.

The report lists both slots of each logical partition, including empty
ones. It reads the kernel, the boot and init_boot ramdisks and every
vendor ramdisk fragment. Within populated EROFS partitions and regular
files it follows APEX payloads, compressed APEXes, ZIPs including APKs,
gzip streams, nested EROFS images and Android newc ramdisks. A `!/` in a
path marks a container boundary. The APEX names come from their manifests.

With `--expect full`, check `binaries` for the two pinned Microdroid
kernels and U-Boot at their expected paths. Review every additional copy
and every entry in `indicators`. A name or an arm64 boot header can also
belong to a different program. Use [the kernel comparison](#check-the-kernel-and-modules)
to check the signing key and compare against the original target files.

`avf.microdroid.elfSha256` lists files with an ELF header under
`etc/fs/microdroid.img` and both Microdroid initrds. Paths start at the
AVF payload and include the nested runtime APEX and crash dump ramdisk.
To add build module names, directories and project revisions, pass
`--microdroid-inputs DIR` with the unmodified
[module-info.json](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/module-info.json)
and [manifest_17174557.xml](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/manifest_17174557.xml)
in that directory. This option checks both inputs and all 104 ELF paths
and hashes against build 17174557. On a mismatch, omit the option to
inspect the new hashes. The 31 projects in `avf.microdroid.origins` own
the build rules. Static dependencies and prebuilt sources need separate checks.

The full report also identifies the Linux guest media inside Android
Terminal. `avf.terminal` records the asset path, guest build ID, byte count,
SHA-256 and the ten arm64 programs and libraries inside it. The byte
ranges apply only to the [reviewed ISO](../../../Docs/Licences.md#android-terminal-guest-media).
The check rejects an unexpected build ID, a changed ISO or another
unreviewed ISO identified by its extension or ISO 9660 signature.
Review new media independently before replacing those ranges.

For a [reduced build](../reduced-virt.md), use `--expect reduced`. It
requires the smaller AVF layout and rejects any remaining indicator,
including CompOS. Neither mode recognises arbitrary containers or proves
that a renamed and rebuilt program is absent. Review the source inputs,
licences and notices separately. This check does not sign images, change
the upgrade policy or authorise distribution.

### Check display composer inputs

Use [composer_inputs.py](composer_inputs.py) to check which files the
compiler read against the [composer credits](../../../ThirdParty/Android/Composer/NOTICE).
Keep the dependency records from a single build and use its original
compilation directory as the root. For example, after running
`ninja -t deps` on the ARM64 composer objects and saving its output, run

```sh
python3 -B Android/Image/release/composer_inputs.py \
  --aosp-root "$ANDROID_BUILD_TOP" --ninja-deps "$REVIEW/composer.deps"
```

The standalone builder normally discards its intermediate files.
For a separate review build, pass `-MD -MF <object>.d` to Clang for
each native object under `out/obj` and keep the files before cleanup.
Use `--depfile "$REVIEW"/*.d` in place of `--ninja-deps` for the saved
files. Check the service hash against [inputs.ini](../composer/inputs.ini).

The report lists each path with an individual credit under `listed`.
For each `unlisted` path it names the objects that used it, the pinned
directory and whether that directory appears in the
[project table](../../../Docs/Licences.md#code-in-the-patched-composer).
Review these paths alongside project notices and linker output. A header
can appear in many dependency records without contributing any code.

### Compare VNDK libraries with the pinned binaries

Extract the four VNDK modules from one image into a new directory. Set
`APEXES` to its unpacked `system_ext/apex` directory, `TOOLS` to the
matching OTA tools' `bin` directory and `OUTPUT` to the new directory.

```sh
mkdir "$OUTPUT" || exit 1
for version in 31 32 33 34; do
  name="com.android.vndk.v$version.apex"
  "$TOOLS/deapexer" --debugfs_path "$TOOLS/debugfs_static" \
    --fsckerofs_path "$TOOLS/fsck.erofs" extract "$APEXES/$name" "$OUTPUT/$name" || exit 1
done
python3 -B Android/Image/release/vndk_prebuilts.py "$OUTPUT"
```

The report lists the eight ARM64 copies of `libexif.so` and `libnl.so`
and their Git object IDs. It checks each file against the prebuilt tree
pinned by Android CI build 17174557. Repeat with a separate directory
for each image. Matching files do not verify APEX signatures or identify
the [sources used to build the libraries](../../../Docs/Licences.md#gpl-and-lgpl-userspace).

### Check notice coverage

Run this on the Linux builder with the finished release folder. Use the
same work directory as `release.py` to reuse its checked tool downloads.

```sh
Android/Image/release/notices.py "$RELEASE" --work "$HOME/emulatte-release" > "$RELEASE.notices.json"
```

Check that `identity` matches the [facts file](#facts-for-the-packaging-step).
The command checks verified boot and unpacks `system`, `system_ext`,
`product` and `vendor` in a temporary directory. It leaves the images
alone. Other partitions such as `odm` are outside this report. An unreadable
directory stops the count.

- `programFiles` counts regular files under `bin`, `lib`, `lib64`, `app`
  and `priv-app` in each partition. `unlisted` names files without an
  exact path in that partition's `etc/NOTICE.xml.gz`. Check for credits
  inside the file as well. A path in the index can still lack a text.
  Check `missingContentIds` for references to missing or empty texts.
- `strictXml` is false if the reader had to replace form feeds or invalid
  UTF-8 in a copy of the licence bodies to read the index. Check the
  originals before publishing. This fallback covers the build's CDATA
  sections inside `file-content`. The reader rejects malformed XML outside
  those sections, nested entries and missing content IDs.
- `sdkAgreement` groups references to the 2009 SDK text in build 17174557
  by regular file, link and absent path. Here `absent` means the exact path
  names neither a regular file nor a link. A later agreement can have a
  different content ID.
- `apexes` lists regular `.apex` files by Android path. It skips compressed
  `.capex` packages and links. A null entry means the
  archive lacks `assets/NOTICE.html.gz`. The hashes here and in the
  partition entries cover the compressed notices. `lgplPhrase` looks for
  the uppercase words GNU Lesser or Library General Public License in the
  raw HTML. It can match prose and miss words separated by HTML entities.
  Inspect the actual libraries to find out which terms apply.

The command succeeds when it can produce a report, even if entries are
missing. It does not check kernel sources, licence compliance or permission
to redistribute the image.

### Compare SDK notice paths with the original files

Add `--compare-sdk` to check the signed image against the original target
files for build 17174557. This mode works offline. It requires the cached
target files, JDK and OTA tools from `release.py` and checks their hashes.

```sh
Android/Image/release/notices.py "$RELEASE" --work "$HOME/emulatte-release" --compare-sdk > "$RELEASE.notices.json"
```

The command compares the SDK paths in the original and installed indexes.
It checks every APK entry by name and uncompressed bytes except
`META-INF/MANIFEST.MF` and signature files directly under `META-INF` ending
in `.SF`, `.RSA`, `.EC` or `.DSA`. JARs, compiled files, native library links
and their targets must match exactly. The Thread network demo app must be
absent. A mismatch stops the comparison.

`sdkPayload` gives SHA-256 values for the files and link targets and the
number of APK entries compared. `targetFilesSha256` identifies the input
archive. A match tells you which files survived signing. Read the library
declarations separately.

### Save WebView credits

The partition index omits WebView. For build 17174557, extract the credits
from the signed APK on the Linux builder. Use a new file outside the image
folder. This runs offline with the cached JDK and OTA tools. Install the
`brotli` Python module or command first.

```sh
Android/Image/release/notices.py "$RELEASE" --work "$HOME/emulatte-release" \
  --webview-credits "$RELEASE.webview.bin" > "$RELEASE.notices.json"
```

You can combine this with `--compare-sdk`. To check the original APK from
the target files separately, run the following command.

```sh
Android/Image/release/webview_credits.py PRODUCT/app/webview/webview.apk
```

To check the rest of the APK, use a local copy of the
[AOSP ARM64 prebuilt](https://android.googlesource.com/platform/external/chromium-webview/+/d623e7b66d22b878a13763e88c9b154bab22438f/149.0.7827.5/arm64/webview.apk).
Run this once for the target files and again for the extracted signed APK.

```sh
Android/Image/release/webview_credits.py "$APK" --compare-prebuilt "$PREBUILT"
```

The reader checks the full prebuilt SHA-256, then compares the names and
contents of every entry except the signing files under `META-INF`. Expect
`prebuilt.nonSignatureEntries` to be 882. A mismatch stops the check before
it decodes or saves the credits. Verify the APK signatures separately.

Compare `pakSha256` and `htmlSha256` with the values under `webviewCredits`
in the image report. Re-signing changes `apkSha256`. The reader checks the
resource pack before decompressing resource 41561, then verifies the
length and hash of the original HTML. Treat the saved bytes as data. Review
the licence texts and the actual [WebView dependencies](../../../Docs/Licences.md#android-image)
before distributing them.

### Collect supplemental notices

The export includes the [Emulatte contributor credit](../../GuestService/NOTICE)
and licence for both guest APKs and their JNI library. The source build
lists these files in [Android.bp](../../GuestService/Android.bp). The
repack keeps Android's original index, which omits the added binaries.
The export also includes notices for Protobuf, Guava,
[libfuse](../../../ThirdParty/Android/libfuse/) and
[FEC](../../../ThirdParty/Android/FEC/NOTICE).

Keep the original WebView credits with the [FreeType and CLDR notices](../../../ThirdParty/Android/WebView/NOTICE),
the [better_any credit and licence](../../../ThirdParty/Android/WebView/Rust/better_any/)
and the [V8 supplement](../../../ThirdParty/Android/WebView/V8/NOTICE)
with its two licence files. The V8 supplement identifies six tables in
each of the two native libraries.

The export preserves the [copyright statements in the system fonts](../../../ThirdParty/Android/Fonts/NOTICE)
and the [Roboto licence](../../../ThirdParty/Android/Fonts/Roboto-OFL.txt).
The system notice index gives the Apache text for `Roboto-Regular.ttf`
and `RobotoStatic-Regular.ttf`, but
[the two versions have different licences](../../../Docs/Licences.md#system-fonts).

It includes the [kernel and bootloader texts](../../../ThirdParty/Android/Boot.md)
for build 17174557, including the two Microdroid kernels, U-Boot,
[its libraries](../../../ThirdParty/Android/U-Boot/NOTICE) and notices
for the five external driver modules. Resolve the
[bootloader licensing question](../../../ThirdParty/Android/Boot.md#boot-configuration-needs-a-licence-review)
before distributing the full image.

The [Terminal notices](../../../ThirdParty/Android/Terminal/NOTICE) cover
the Android guest setup files and two systemd units adapted from Weston.
The export includes the [LLVM notices](../../../ThirdParty/Android/Terminal/LLVM/NOTICE)
for the guest's C++ runtime and compiler support, plus notices for the
Rust standard library and Unicode data. It also includes candidate notices
for [native libraries](../../../ThirdParty/Android/Terminal/Native/NOTICE),
the [musl C library](../../../ThirdParty/Android/Terminal/musl/NOTICE),
Binder and 35 Rust dependencies of the Linux guest manager. Check the exact
[guest runtime and linked libraries](../../../Docs/Licences.md#android-terminal-guest-media)
before distributing the media.

The [composer supplement](../../../ThirdParty/Android/Composer/NOTICE)
preserves Mesa, libdrm and libyuv credits missing from the stock APEX notice.
It includes six header notices traced through the preprocessed sources of the
[patched service](../../../Docs/Licences.md#code-in-the-patched-composer).
It refers to the Terminal LLVM and Rust notices and the guest service
licence.

Keep the [Microdroid runtime credits](../../../ThirdParty/Android/Microdroid/LLVM/NOTICE)
with the Terminal LLVM and native library notices and the guest service
licence. The credits refer to texts in all three files.

For Microdroid the export also includes the
[e2fsprogs credits](../../../ThirdParty/Android/Microdroid/e2fsprogs/README.md),
[strace credits](../../../ThirdParty/Android/Microdroid/strace/README.md),
[crosvm FUSE notices](../../../ThirdParty/Android/Microdroid/FUSE/NOTICE)
and [Rust dependencies](../../../ThirdParty/Android/Microdroid/Rust/).
The original `lib/et/com_right.NOTICE` uses ISO-8859-1. Preserve its
bytes when copying the files.

Choose a new directory outside both the checkout and the image folder.
Use the same offline tools as above. Add
`--compare-sdk` when the original target files are in the cache.

```sh
Android/Image/release/notices.py "$RELEASE" --work "$HOME/emulatte-release" \
  --compare-sdk --supplemental-notices "$RELEASE.review" > "$RELEASE.notices.json"
```

The command checks the repository files against their pinned hashes.
It saves them under their repository paths and writes the WebView
credits to `webview-credits.bin`. Use either this option or
`--webview-credits` in one run. The new directory's `manifest.json` records
the identity of the nine images and each file's size and SHA-256. The
command refuses an existing directory.

Only the WebView credits come from the supplied image. The repository
files describe the full CI build. Run the [kernel comparison](#check-the-kernel-and-modules)
separately and compare the image identities. Recheck the files for any
other build, including the reduced virtualisation experiment.

Keep the original partition, app and APEX notices. Before distributing
the image, confirm permission and meet the
[source and relinking requirements](../../../Docs/Licences.md#what-a-binary-distribution-of-the-image-has-to-provide).

### Trace SDK library inputs

Use the [SPDX inventory](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/sbom/sbom.spdx.json)
from CI 17174557 and the [SDK directory](https://android.googlesource.com/platform/prebuilts/sdk/+/a4fe57362cba2d33571a7ade0d96d84ba6d5f6b7/)
from the matching AOSP checkout. The command reads local files only.

```sh
Android/Image/release/sdk_inputs.py sbom.spdx.json "$ANDROID_BUILD_TOP/prebuilts/sdk" --archives > sdk-inputs.json
```

The command checks the inventory's SHA-256 and follows `STATIC_LINK` from
the product files to libraries under `prebuilts/sdk`. It reads the generated
rules in 163 `Android.bp` files and 203 Maven POMs. It checks the group,
name and version against each archive path. Two legacy wrappers group
dependencies without importing their own archive.

- `paths` lists stock product paths that reach a module. Intersect this list
  with `sdkAgreement.files` from the [notice report](#check-notice-coverage)
  to narrow the review to regular files in the signed image. Paths can
  refer to symlinks or to files removed during signing.
- `inputs` describes intermediate files. A null `sha1` means the inventory
  gives the hash of an empty file. `spdxLicense` comes from the inventory
  and `licenses` from the POM. Neither identifies the code that survived
  compilation.
- `--archives` also checks all 203 AAR and JAR files and records the names
  and hashes of possible credits inside each archive and its immediate JARs.
  For example, `lint.jar!` marks a file in a build tool. An empty `credits`
  list means no matching names. Omit `--archives` for a metadata-only run.

The two aggregate hashes cover metadata and archives separately. Each
hash uses lines of `SHA256  relative/path` with two spaces and a final
newline, sorted by path under `prebuilts/sdk`. The reader is specific to
this build. Check the [findings and limitations](../../../Docs/Licences.md#android-sdk-notices)
before using the report.

## Licences

See the [image inventory](../../../Docs/Licences.md#android-image) for the pinned sources, the guest service's native code and the notice gaps in the test image. Get legal advice before the first release.

- **Kernel, GPL-2.0.** The kernel in `boot.img` and 161 distinct modules in 169 locations come from [kernel build 16041044](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/latest). Its `manifest_16041044.xml` pins [all three source trees and the build tools](../../../Docs/Licences.md#kernel-and-modules). The NOTICE files in the image omit the kernel and its modules, so the release must include them.
- **Two more kernels and U-Boot, GPL-2.0.** They sit inside `com.android.virt.apex`, version 372899999, for nested VMs that the engine turns off. They ship all the same, so they carry the same duties. The notices of the partition and of the module both list these files as Android under Apache 2.0. Don't rely on them here.
  - `etc/fs/microdroid_kernel` is Linux 6.12.77 from [build 15373265](https://ci.android.com/builds/submitted/15373265/kernel_microdroid_aarch64/latest), `kernel/common` at `6302a0abb9ea64263f0297145ba7c13819e4313e`.
  - `system/etc/microdroid_crashdump_kernel`, inside the file system in `etc/fs/microdroid.img`, is Linux 6.12.63 from [build 14882719](https://ci.android.com/builds/submitted/14882719/kernel_crashdump_aarch64/latest), `kernel/common` at `9d9c7472ef9e4400d2d360e19df0fade98591607`.
  - `etc/u-boot.bin` is U-Boot 2025.01 from [build 16106771](https://ci.android.com/builds/submitted/16106771/u-boot_crosvm_aarch64/latest), `platform/external/u-boot` at `9d63f7b17f6915f6fccf9f7941df675449466b27`.
- **GPL and LGPL userspace.** Examples are iptables, iproute2, dnsmasq, e2fsprogs, f2fs-tools, exfatprogs, bpftool, sgdisk, libexif, libnl and v4l-utils. The [CI manifest](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/latest) pins each project.
- **Source offer.** Links to Google's servers can disappear. Keep our own copy of the manifest of each build named here and of the complete source for the copyleft projects, build scripts included, and offer that.
- **Notices.** Android keeps them in `etc/NOTICE.xml.gz` on each partition and shows them under Settings, About phone, Legal information. Put the same texts in the app or the download, with the GPL for all three kernels and U-Boot.
- **Our changes.** The guest service and overlays are Apache-2.0. The composer is Apache-2.0 with our patch marked as a change. Signing changes no licence. We leave the GPL code in the Android image unchanged. The optional driver replay patches GPL-2.0-only pahole 1.27 on the build host.

## Check on a Mac

Use a fresh instance, the release engine and the key file from the same run.

1. Android boots to the home screen. The engine prints `verified boot: key` with the SHA-256 that the tool printed.
2. `ro.boot.verifiedbootstate` is `green`, `ro.boot.vbmeta.device_state` is `locked` and `ro.boot.veritymode` is `enforcing`.
3. `kernel.log` has no `Compiling SELinux policy` line, no AVB error and no APEX activation failure. That line means init rejected the precompiled policy.
4. Install an app and save a file. After a clean shutdown and a second start both are still there.
5. The stored rollback index is the one the tool printed. `avo-vmm state --instance DIR` shows it as `rollback=`.
6. The guest service answers the app. Open two apps, resize them, type and touch in both.
7. The composer, KeyMint, Gatekeeper and camera APEXes are active.
8. Fingerprint, `ro.build.type`, `ro.debuggable`, `ro.adb.secure` and `ro.emulatte.*` have the released values.
9. Nothing listens on port 5555 over TCP or vsock, and `adbd` is not running. `getprop` shows none of `init.svc.seriallogging`, `init.svc.socket_vsock_proxy` or `init.svc.tombstone_transmit`. The engine can create an empty `logcat.log`. Check that it stays empty.
10. An APK signed with the public AOSP platform key installs as an ordinary app. It gets no signature permission and cannot join `android.uid.system`.
11. WebView, networking, sound, camera, clipboard, file sharing and clean shutdown work.
12. With `updates-in-place`, `update` to release 2 with the same keys keeps release 1's data, and so does `--revert` before it is confirmed. [Check a marker](../../../Tests/Acceptance/README.md#check-data-across-a-signed-update) on both paths.
13. On the first boot `kernel.log` has a `Built verity table` line for `system_b`, `/postinstall` is mounted, and the log says `cppreopts took` with a time.

Then check the refusals, each on a copy of a stopped instance.

- One changed byte in `boot.img` gives exit 78 and `boot: hash`. Another key file gives `vbmeta: key`.
- `--avb-min-rollback` with the release's index plus one gives exit 78 and `rollback`, if the engine lists `min-rollback`.
- Damage in a partition that dm-verity guards gives exit 78 and `hash`. The engine names the partition, or `super` if it is an older one or can't tell. One changed byte is not enough. The partitions carry error correction and the kernel repairs small damage, then boots. Overwrite a block and the partition's error correction data too.

Run the offline tests from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Android
```
