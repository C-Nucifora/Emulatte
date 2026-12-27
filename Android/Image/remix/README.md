# Repack a development image

Use a disposable instance on an isolated network. Never distribute these images or put personal data in them. The stock Android 17 Cuttlefish `userdebug` build starts adb automatically, sets port 5555 and may accept unauthenticated connections. Anyone can use its public test keys.

Start this image with `avo-vmm-dev`. Android saves system and app messages on the Mac even if you never collect diagnostics. Stop Android before deleting `logcat.log` and `logcat.1.log` from the instance folder.

## Build on Linux

Use x86-64 Linux with a case-sensitive filesystem that supports sparse files and hard links. Allow about 40 GB free for the first run. You need a Git checkout, Python 3.10 or newer, Bash, curl, GNU tar, gzip, zip, unzip, coreutils, diffutils, binutils and OpenSSL. The tool downloads its own JDK, Android tools, platform classes and test keys, and the sources and toolchains for [the composer](../composer/README.md). It needs no root access or AOSP checkout.

Run from the Emulatte root. Choose a private directory outside the repository.

```sh
work="$HOME/emulatte-dev"
Android/Image/remix/remix.py "$work"
```

The command prints nine SHA-256 values and the path to a new `images-17174557-*` folder. [Copy that folder to the Mac](#copy-the-images-to-a-mac) and [boot a fresh instance](../README.md#boot-on-apple-silicon). Keep the files together. Never copy the userdata template over an existing disk.

For lab builds, update the checkout and keep the same command, work directory and cache. New builds already produce raw `super.img`. Use `rsync -aS` for transfer and send the nine printed hashes with the folder.

For an older build, run `Android/Image/verify-images.sh "$images"` with `images` set to its folder. If it reports `super.img: sparse liblp image`, the folder still boots, but each new instance writes about 1.9 GB to expand it. [Convert that folder once](#convert-an-existing-development-folder-once) to avoid the repeated writes. If it reports `super.img: raw liblp image`, leave it as it is. Neither case requires a rebuild.

Each run reads the checkout, including uncommitted edits. It checks every input against [inputs.ini](inputs.ini) before unpacking anything. Downloads go under `$work/cache`. The composer build checks its sources against [its own pins](../composer/inputs.ini) and keeps them and its results in `$work/cache/composer`. If curl fails through a proxy it retries directly over HTTPS. A digest mismatch stops the run. Check the source before removing a bad cached file. A failed build leaves previous image folders alone. Remove old folders when you no longer need them.

The equivalent explicit command is

```sh
Android/Image/remix/remix.py --build 17174557 \
  --target aosp_cf_arm64_only_phone-userdebug "$work"
```

Only pinned pairs work. For another compatible CI build, add a section with the image, target-files and OTA tools URLs and SHA-256 values. Check the archive names, EROFS layout, AVB chains, platform signer and policy versions before changing the default. The tool assumes Android 17 arm64, virtual A/B and this Cuttlefish partition layout.

On the 12.9 GB Ubuntu builder a run with cached downloads and a cached composer took about 100 seconds. The first run also transfers about 5.7 GB for the images and tools and 2.7 GB for the composer's inputs. Download time depends on the connection. The first composer build took 7 minutes with its downloads. A changed composer patch costs the next run about 22 seconds.

| Step | Seconds |
| --- | ---: |
| Check hashes and unpack tools | 20 |
| Build and sign both APKs | 3 to 4 |
| Unpack stock | 22 to 23 |
| Build the composer, cached | under 1 |
| Install files and compile policy | 10 to 12 |
| Rebuild EROFS, sign and assemble super | 8 to 9 |
| Read back, verify and hash images | 33 to 42 |

## Copy the images to a Mac

The repacker writes raw `super.img`. Its logical size is 8 GiB. About 1.95 GB is data. The rest is mostly holes that read as zeros. Put the folder on the same APFS volume as the instances so the engine can clone it instead of expanding the Android sparse format for every new instance.

From the Mac, use a fresh destination. Replace the host and source path with the folder printed by the builder. The trailing slash copies its contents.

```sh
images=$(mktemp -d "$HOME/emulatte-dev.XXXXXXXX")
rsync -aS builder:/path/to/images-17174557-example/ "$images/"
stat -f '%z bytes' "$images/super.img"
du -k "$images/super.img"
(cd "$images" && shasum -a 256 *.img)
Android/Image/verify-images.sh "$images"
```

Expect 8,589,934,592 bytes from `stat` and roughly 1.9 million KiB from `du`. Compare all nine hashes with the builder's output. Matching hashes confirm the contents but cannot tell you whether holes survived. If allocation is near 8 GiB, repeat the transfer to a fresh folder with a tool that preserves holes.

| Method | What happens to the holes |
| --- | --- |
| Same-volume APFS clone | The clone shares the original blocks until either copy changes. |
| `rsync -aS` | The receiver creates holes for zero runs. Add `-z` to compress the network transfer. |
| Sparse-aware archive | Both the archiver and the extractor must support holes to restore them. |
| Plain copy that writes every byte | The destination can allocate the full 8 GiB. |
| Ordinary compressed archive | Zeros compress well but extraction can write all 8 GiB. |
| Backup without hole support | Each independent copy or restore can consume 8 GiB. |

## Convert an existing development folder once

Use this only on a trusted development image folder from an older repack. Keep the original build hashes to check the source first. Stop anything using the folder. Never run this on an instance, a signed package or the app's installed images.

From the checkout on a Mac with Python 3.10 or later, run this once for each folder.

```sh
images=/path/to/images-17174557-example
python3 -B Android/Image/remix/raw_super.py "$images"
```

Allow about 2 GB of free space on APFS for the temporary file. The command checks the source folder, writes a raw file beside the original, compares every byte with the expanded source and checks the liblp geometry before replacing `super.img` atomically. It prints the new SHA-256. The other eight files stay unchanged. Repeat the size and allocation checks above. Existing instances keep their own disks.

Only one conversion can run in a folder at a time. If the process is killed, rerun the command to remove its private `.raw-super-*` staging folder and retry. It reports what it removes. On a volume that stores every zero, conversion can use the full 8 GiB. The tool warns and prints the allocated bytes if holes saved no space.

## Virtual windows

The [lab option](../../GuestService/vdm/README.md) is off by default. Build it in a private work folder with the same pinned inputs plus two Android 17 headers.

```sh
Android/Image/remix/remix.py "$work" --vdm
```

The release audit rejects this variant, including its extra permissions and GPU policy. Boot with fresh data and check for `vdm` in `image.info`. Run [Gate 2](../../GuestService/vdm/Gate2.md) with `--image`. The image already has the service. No update or reboot is needed. For an APK alone use `Android/Image/remix/guest.sh "$work" --vdm`. The stamp still hashes the base payload. Use the feature word and revision to identify the extra [fragment](../../GuestService/vdm/payload.json).

## Identify a booted image

The repacker prints five read-only properties and writes them to `system_ext/etc/build.prop`. Read them on the Mac with adb connected to the guest.

```sh
adb shell getprop ro.emulatte.revision
adb shell getprop ro.emulatte.payload_sha256
adb shell getprop ro.emulatte.stock_build
adb shell getprop ro.emulatte.features
adb shell getprop ro.emulatte.composer_sha256
```

The revision is the full Git commit. A `-dirty` suffix means the checkout had staged, unstaged or untracked changes. The hash covers the bytes of [payload.json](payload.json). Use the commit to recover the referenced makefiles, resources and guest code. A dirty build cannot be reconstructed from the stamp alone. The stock build is the Android CI number, such as `17174557`. The last property is the hash of [the composer APEX](../composer/README.md#which-composer-an-image-carries), or `stock`. A source build sets it too. An APK update leaves the image stamp alone.

Send `{"v":1,"op":"image.info"}` to read the [image metadata](../../GuestService/README.md#image-identity). The reply's `image` object includes `revision`, `payloadSHA256`, `stockBuild` and `features`. Missing build strings are empty. A missing feature list gives an empty array. The source build still records the checkout in `out/dist/player-revision.txt` when you follow the [build instructions](../README.md#build-and-record-the-inputs).

## Update the guest service

For a guest already running this development image, build just the APK on Linux.

```sh
Android/Image/remix/guest.sh "$work"
```

A guest-only update cannot install the separate log reader or grant its permission. Rebuild the image for Android log diagnostics.

This took 16 to 18 seconds with cached inputs. It skips the image and OTA tools, but still needs the target-files archive for the stock framework. It replaces `$work/EmulatteGuestService.apk` and prints the install and reboot commands. Run them on the machine with adb connected to the intended guest. Copy the APK there first if needed.

```sh
adb install -r --allow-persistent "$work/EmulatteGuestService.apk" && adb reboot
```

Android 17 requires `--allow-persistent` for this update on userdebug. Unlock user 0 after reboot. The package manager stores the signed update on the data partition. It needs the same package and signer as the preinstalled app. Use it for Java, resources and the bundled JNI library. It cannot add a privileged app to the base image, grant new allowlisted permissions, change SELinux rules or replace partition files. Repack for those changes. An installed update can mask a new system APK when reusing userdata.

## Product parity

[product.py](product.py) reads literal `PRODUCT_*_PROPERTIES`, `PRODUCT_COPY_FILES` and `LOCAL_AUDIO_PRODUCT_COPY_FILES` from the makefiles listed in [payload.json](payload.json). Change a property or local file mapping there once. The repacker handles line continuations and the partition macros in copy destinations. It does not evaluate Make expressions. [The parity test](../../../Tests/Android/test_remix_parity.py) uses GNU Make to evaluate the product independently, with stubs for the AOSP tree. It checks the resolved payload in both directions. Review the stock exceptions when changing the [Cuttlefish pin](../README.md#source-revisions).

The table lists changes from CI build 17174557. Product variables come from [aosp_player_cf_arm64.mk](../aosp_player_cf_arm64.mk) unless another file is named.

| Product setting or source | Repacked image |
| --- | --- |
| `PRODUCT_SYSTEM_EXT_PROPERTIES` | Set `ro.egl.blobcache.multifile=true`, `ro.egl.blobcache.multifile_limit=134217728` and keep `ro.audio.ihaladaptervendorextension_enabled=true` on system_ext |
| `PRODUCT_SYSTEM_EXT_PROPERTIES` | Set `debug.sf.isolate_display_refresh=true` on system_ext so [SurfaceFlinger](https://android.googlesource.com/platform/frameworks/native/+/593e3052380a5890d9c5fcefcda1e7275f6a2c01/services/surfaceflinger/SurfaceFlinger.cpp#3537) can skip idle displays when another display refreshes |
| `PRODUCT_PRODUCT_PROPERTIES` | Turn [frame rate override off](../README.md#display-events) with `ro.surface_flinger.enable_frame_rate_override=false` on product |
| `PRODUCT_PRODUCT_PROPERTIES` | Clear the [game frame rate default](../README.md#game-frame-rate) with `ro.surface_flinger.game_default_frame_rate_override=0` on product |
| `PRODUCT_PRODUCT_PROPERTIES`, `LOCAL_AUDIO_PRODUCT_PACKAGE` | Set `aaudio.mmap_policy=1`, `aaudio.mmap_exclusive_policy=1` and, for [Bluetooth](../README.md#bluetooth), `bluetooth.profile.bap.broadcast.assist.enabled=false` and `bluetooth.profile.bap.broadcast.source.enabled=false` on product. Drop the inherited `aaudio.hw_burst_min_usec` |
| `audio_hal.fcm_version=SYSTEM`, `audio_effects.mk` and audio packages | Stock already built the system_ext `android.hardware.audio.parameter_parser.example_service`, vendor `com.android.hardware.audio` APEX and effects |
| `LOCAL_AUDIO_PRODUCT_COPY_FILES` | Keep stock `vendor/etc/audio_policy_configuration.xml` and `bluetooth_with_le_audio_policy_configuration_7_0.xml`. Replace `primary_audio_policy_configuration.xml` there from [audio](../audio) |
| `BOARD_HAVE_BLUETOOTH=false`, [Bluetooth](../README.md#bluetooth) | Remove vendor `com.google.cf.bt`, `vendor.ser.bt-uart` and the channel sounding feature XML. Keep the Bluetooth feature in stock `vendor/etc/permissions/handheld_core_hardware.xml`. [cuttlefish.patch](../cuttlefish.patch) stops the source build installing [Cuttlefish's exclusion](https://android.googlesource.com/device/google/cuttlefish/+/2258630a0f683a875b0d84c387e9c4cddd69c406/shared/bluetooth/excluded_hardware.xml), so there is no file to add here |
| `CF_VENDOR_NO_UWB=true` | Remove vendor `com.android.hardware.uwb`, `ro.vendor.uwb.dev`, the UWB feature XML and `cuttlefish_overlay_uwb_gsi`. Remove product `cuttlefish_overlay_uwb` |
| `CF_VENDOR_NO_THREADNETWORK=true` | Remove vendor `com.android.hardware.threadnetwork` and system_ext `ThreadNetworkDemoApp` with its privileged grants |
| `PRODUCT_VENDOR_PROPERTIES`, [heap rules](../init/init.emulatte-heap.rc) | Replace the vendor heap defaults with the [4096 profile](../README.md#java-heap-by-guest-memory). Install the rules in `system_ext/etc/init` to select 6144 at boot for whole GiB from 6 through 16 |
| `PRODUCT_VENDOR_PROPERTIES` | Set `ro.boot.vendor.apex.com.android.hardware.nfc=none` on vendor |
| `PRODUCT_COPY_FILES`, [camera sharing](../README.md#camera-sharing) | Install `vendor/etc/external_camera_config.xml` for the virtio-media provider selected by `--cameras` |
| `PRODUCT_COPY_FILES`, [keyboard/keyboard.mk](../keyboard/keyboard.mk) | Install `system_ext/etc/sysconfig/emulatte-keyboard.xml` and `product/etc/display_settings.xml`. Ports 1 to 15 keep input local and drop tasks on removal |
| `PRODUCT_COPY_FILES`, [init.emulatte.rc](../init/init.emulatte.rc) | Install `vendor/etc/init/init.emulatte.rc` to [load the balloon driver](../README.md#return-free-memory-to-the-mac) and remove the bug report shortcut |
| `PRODUCT_COPY_FILES`, [init.emulatte-milestones.rc](../init/init.emulatte-milestones.rc) | Install `vendor/etc/init/init.emulatte-milestones.rc` to report four [boot milestones](../README.md#boot-milestones) on the kernel console. Each write ends with a newline |
| `PRODUCT_COPY_FILES`, [obb-access.sh](../init/obb-access.sh) | Install `system_ext/etc/emulatte/obb-access.sh`. On each boot, init allows the guest service's [installer app-op](../../GuestService/README.md#expansion-file-access) if its mode is still `default` |
| `PRODUCT_COPY_FILES`, [input/input.mk](../input/input.mk) | Install `system_ext/etc/permissions/emulatte-absent-hardware.xml` and `vendor/etc/input-port-associations.xml` |
| `PRODUCT_PACKAGE_OVERLAYS`, [framework resources](../overlay/frameworks/base/core/res/res/values/config.xml) | Set `config_localDisplaysMirrorContent=false` via the static system_ext `EmulatteDisplays` APK |
| Same variable, [settings defaults](../overlay/frameworks/base/packages/SettingsProvider/res/values/defaults.xml) | Set `def_bluetooth_on=false` via the static system_ext `EmulatteSettingsDefaults` APK |
| Same variable, [Quick Settings](../overlay/frameworks/base/packages/SystemUI/res/values/config.xml) | Leave `bt` out of both tile lists via the static system_ext `EmulatteQuickSettings` APK. Compare the lists when changing builds |
| `PRODUCT_PACKAGES`, [EmulatteFrameworkOverlay](../overlay/EmulatteFrameworkOverlay/res/values/config.xml) | Install on system_ext with priority 1, `config_disableLockscreenByDefault=true`, `config_multiuserMaximumUsers=1`, `config_enableMultiUserUI=false` and `config_defaultFirstUserRestrictions=[no_bluetooth]` |
| `PRODUCT_PACKAGES`, [GuestService](../../GuestService/Android.bp), [BoardConfig.mk](../player_arm64/BoardConfig.mk) | Install system_ext privileged `EmulatteGuestService`, `libplayerguest_jni.so`, permission allowlist and private SELinux rules and app mapping from `SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS` |
| `PRODUCT_PACKAGES`, [LogReader](../../GuestService/LogReader/AndroidManifest.xml) | Install `EmulatteLogReader` and its `READ_LOGS` allowlist on `system_ext` |
| `EMULATTE_VDM=true`, Soong guest defaults | Only with `--vdm`, add the Java sources, dispatch, supplemental manifest, `libplayer_vdm_jni.so` and extra permissions XML |
| Optional `PRODUCT_PACKAGE_OVERLAYS` and `SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS` | Add the signed EmulatteCompanion overlay, GPU rules and `vdm` feature word with the same switch |
| `BOARD_VENDOR_SEPOLICY_DIRS`, [setup_wifi.te](../sepolicy/vendor/setup_wifi.te) | Append the two [VirtWifi route messages](../../GuestService/README.md#networking) to `vendor/etc/selinux/vendor_sepolicy.cil` |
| `PRODUCT_PACKAGES`, [emulatte-composer.rc](../composer/Android.bp) | Set `ro.emulatte.composer_sha256` to the SHA-256 of the installed composer APEX. The source build sets it from init, the repack in system_ext `build.prop` |
| `PRODUCT_BUILD_PVMFW_IMAGE=false` | Omit the firmware disk and its AVB descriptors |
| [cuttlefish.patch](../cuttlefish.patch) | Remove product `ro.com.google.locationfeatures` and vendor `remote_provisioning.hostname` and `remote_provisioning.tee.rkp_only` |
| Same patch and board adb checks | Development exception. Keep stock `set_adb`, product `persist.adb.tcp.port` and stock behaviour for product `ro.adb.secure` and system `service.adb.listen_addrs` |
| [AndroidProducts.mk](../AndroidProducts.mk), `PRODUCT_NAME`, `PRODUCT_DEVICE`, `PRODUCT_SOONG_ONLY` | Source build only. The lunch target selects the user variant, board and build graph. Repack keeps the stock userdebug identity |
| [goldfish-hwc3.patch](../goldfish-hwc3.patch) | Compile the patched composer [outside AOSP](../composer/README.md) and replace vendor `com.android.hardware.graphics.composer.ranchu.apex`, signed with the same AOSP test key as stock. [External displays](../goldfish-external-display.patch) stay opt-in on both paths. They need that patch and vendor `ro.vendor.emulatte.external_displays=true` |

## Add a payload

For settings outside the product makefiles, edit [payload.json](payload.json). Source paths start at the checkout root. The tool rebuilds only affected logical partitions. Destinations start with `system_ext`, `product` or `vendor`.

- Add a `files` entry such as `{"source":"Android/Audio/policy.xml","destination":"vendor/etc/audio_policy_configuration.xml"}`. Existing paths keep their stock filesystem configuration. List individual stock files to omit under `remove_files`. A missing path stops the build. New files use root ownership and mode 0644, directories 0755. The stock file contexts supply labels. Check that a loose file is actually used on this device, especially when an APEX provides the same service.
- Set `properties` to a partition map such as `{"product":{"persist.example.enabled":"true"}}`. Use strings to set values and `null` to remove a stock property. The tool rejects duplicate keys from the product makefiles. It replaces matching assignments in that partition's build.prop and appends missing ones. Other partitions and saved persistent settings may override them.
- Add an `overlays` entry such as `{"name":"LocalDefaults","package":"org.local.defaults","partition":"product","resources":"Android/Defaults/res","priority":500}`. Supply an Android resource directory. The tool generates a static overlay targeting `android` by default. Set `target` for a different package. Priority defaults to 999. Check activation in the running guest.
- Add an `apps` entry such as `{"name":"LocalIme","source":"Android/Ime","partition":"system_ext","allowlist":"Android/Ime/grants.xml"}`. Supply AndroidManifest.xml, Java under src and optional res. The tool signs the APK with the platform key and puts it in priv-app. The optional permissions XML must name the manifest package. Grants merge into the same partition's privapp-permissions file for that package. Conflicting grants and denials fail. Only GuestService has a native build step.
- Set `composer` to `{"patches":["Android/Image/goldfish-hwc3.patch"]}` to compile the hardware composer from the pinned goldfish source with those patches, applied in order. The tool replaces the Ranchu composer APEX on vendor and keeps its stock file name, owner and label. `null` keeps the stock composer. [The composer build](../composer/README.md) describes the cache and the checks.
- Append paths to `policy` for system_ext rules and app mappings. Use CIL files ending in `.cil`, files named `seapp_contexts` or `property_contexts`, or the small TE subset used by GuestService. The translator accepts a type with one attribute, typeattribute, app_domain and simple allow rules. It rejects unknown syntax. [app_domain.cil](app_domain.cil) expands the userdebug app_domain and userfaultfd_use macros at [system/sepolicy 7e7e42e3](https://android.googlesource.com/platform/system/sepolicy/+/7e7e42e3ff01369c815bc4d4bd9d80e032f92d2b/public/te_macros). Review it when changing builds.
- List vendor TE files under `vendor_policy`. The translator also accepts `allowxperm` for an explicit list of hexadecimal route message numbers on the domain's own socket.

The Java build uses JDK 21 with Java 17 output and Robolectric's Android 17 platform classes. Build Tools 37.0.0 links against the stock framework. Both SDK levels are 37. D8 uses minimum API 36 because this version warns on 37. NDK r27d builds the arm64 library against API 35 with 16 KiB alignment.

## What the checks cover

The tool updates the system_ext CIL and mapping digest. The old ODM digest makes init compile split policy on each boot. The offline build runs secilc with neverallow checks before packing and again on the extracted result.

The repack omits the pvmfw descriptor because the Mac has no firmware disk. It signs the four vbmeta images with the AOSP test key. During assembly lpmake can print `Invalid sparse file format at header magic` while probing raw EROFS inputs. Check the command's exit status and final verification.

[verify-images.sh](../verify-images.md) checks the nine files and chain layout. The tool then unpacks the new super image, checks the AVB signatures, hashes and five chain slots, compares both slots against the assembly inputs and compares the extracted trees. It reads back each payload file, removal and property, including the image stamp and the composer APEX. It checks the four unchanged top-level images against target-files, APK signatures against the framework, alignment, JNI bytes and symbol, and the display overlay's mirroring value.

The repacker keeps the raw super image it used to extract both slots. It compares the raw bytes with the expanded Android sparse image, runs the structural check again on the final folder and prints the raw file's SHA-256 before publishing the folder.

The original target-files ZIP describes stock. The repack produces no matching distribution archive. A boot test still needs to check grants, SELinux enforcement, service startup, overlay activation, touch routing and [the rebuilt composer](../composer/README.md#what-a-device-still-has-to-show). Use the [full source build](../README.md) for the player product and its adb settings. Repacking keeps Google's product identity.

Run the offline tests with Python and GNU Make from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Android
```

To repeat the [heap and game frame rate tests](../../../Tests/Android/test_machine_defaults.py) on a finished image, set `EMULATTE_IMAGE_FS` to the extracted partition tree in the repacker's `audit/fs` layout. Without it the tests use the product payload and stock game rates.

```sh
EMULATTE_IMAGE_FS=/path/to/extracted/fs python3 -B -m unittest Tests.Android.test_machine_defaults
```
