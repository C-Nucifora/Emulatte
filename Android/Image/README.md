# Build the Android image

The player adds a [guest service](../GuestService/README.md), display settings and touch routing to AOSP's ARM64 Cuttlefish phone. Two source patches change the development defaults and let the hardware composer resize attached displays. Both patches apply to the pinned sources. We have yet to build and boot the full product from AOSP source.

To make a release image without an AOSP build, [re-sign Google's CI build](release/README.md) with private keys. Two test releases booted on an M3 Pro. Read [what stays different from a source build](release/README.md#what-stays-different-from-a-source-build) before using this route.

For guest development, [repack a stock CI image](remix/README.md) in about two minutes with cached inputs. It keeps userdebug, automatic adb and public test keys. Never distribute it. The repack compiles the composer patch [without an AOSP checkout](composer/README.md).

## Source revisions

Use `refs/tags/android-17.0.0_r2`, Android 17 QPR2, build `CP4A.261205.010` with the 2026-12-05 security patch. A branch has the same name, so keep the tag prefix. The product derives from `aosp_cf_arm64_only_phone` and selects the `cp4a` release and `user` build variant.

| Repository | Commit |
| --- | --- |
| `platform/manifest` | `8946a827cad2f74782fc4aa96ce9196e56a40d15` |
| `platform/build` | `db2af4273fbe327f4d082f92e42193fbbedc3d1b` |
| `platform/build/release` | `1dd4bb079b8d31788dded6bb16758b868944e225` |
| `platform/build/soong` | `dd2b84ae971545ef09410d658e19cc83722e4c9a` |
| `platform/frameworks/base` | `008444ab4b0b846a884dcbe6de97d8d5cd4e7451` |
| `device/google/cuttlefish` | `2258630a0f683a875b0d84c387e9c4cddd69c406` |
| `device/generic/goldfish` | `6d6774dfaa9afa24226c088e2a454e864b253c28` |

## Prepare the Linux builder

Use x86-64 Linux with a case-sensitive filesystem. [AOSP's requirements](https://source.android.com/docs/setup/start/requirements) list 400 GB free disk space and at least 64 GB RAM. The checkout accounts for about 250 GB and the build another 150 GB. Install the packages listed there and the `repo` launcher. AOSP includes a JDK.

In Bash, set `PLAYER` to an absolute path to a clean checkout of this project on the builder. Use Python 3.10 or later for the archive checks. The preflight only reads the machine's configuration. Low memory and insufficient disk space produce warnings even when the command succeeds. On Linux it checks physical RAM and any lower `memory.max` it can see in the build's cgroup v2 hierarchy. Other processes may share that allowance.

Set any custom `OUT_DIR`, `OUT_DIR_COMMON_BASE` or `DIST_DIR` before preflight. Unset them for the defaults. An explicit `OUT_DIR` takes precedence over the common base. Relative paths start at the AOSP root. By default the build writes to `out` and puts the archives in its `dist` subdirectory.

Preflight counts 400 GB on a shared filesystem or 250 GB for source and 150 GB for output on separate filesystems. Once it finds the manifest, build rules and phone product, it counts only the 150 GB build estimate. These files do not guarantee that `repo sync` finished. Check the space needed for any separate distribution directory yourself.

```bash
PLAYER=/absolute/path/to/Emulatte
"$PLAYER/Android/Image/preflight.sh" "$HOME/aosp17"
```

Once the machine has capacity, [sync the pinned source](https://source.android.com/docs/setup/download) into a fresh directory.

```bash
mkdir -p "$HOME/aosp17" && cd "$HOME/aosp17"
repo init --partial-clone --no-use-superproject \
  -b refs/tags/android-17.0.0_r2 \
  -u https://android.googlesource.com/platform/manifest
repo sync -c -j"$(nproc)"
git -C .repo/manifests rev-parse HEAD
```

Check the manifest commit against the table. Stop on any mismatch or failed command. Run the remaining Linux commands from the AOSP root.

## Install the product and both patches

Copy both project directories once. The product already includes the guest service, its platform permissions and its SELinux policy. Keep `vendor/emulatte` separate from any other local changes.

```bash
git -C "$PLAYER" status --short
git -C "$PLAYER" rev-parse HEAD
mkdir -p vendor &&
  mkdir vendor/emulatte &&
  cp -R "$PLAYER/Android/Image" "$PLAYER/Android/GuestService" vendor/emulatte/
```

The function checks all revisions and patches before editing either checkout. It skips patches already in the requested state. If a later Git command fails, it tries to undo only the changes it made this time. Check any reported rollback failure with `git diff` before continuing. Keep the function in the current shell for the reversal step.

```bash
player_patches() (
  if [[ $# -lt 1 || $# -gt 2 || ( $1 != apply && $1 != remove ) ||
        ( $# == 2 && $2 != reduced-virt && $2 != microg ) ]]; then
    echo "Usage: player_patches apply|remove [reduced-virt|microg]" >&2
    exit 1
  fi
  forward=()
  backward=(--reverse)
  if [[ $1 == remove ]]; then
    forward=(--reverse)
    backward=()
  fi
  entries=(
    'device/google/cuttlefish 2258630a0f683a875b0d84c387e9c4cddd69c406 cuttlefish'
    'device/generic/goldfish 6d6774dfaa9afa24226c088e2a454e864b253c28 goldfish-hwc3'
  )
  if [[ ${2:-} == reduced-virt ]]; then
    entries=(
      'device/google/cuttlefish 2258630a0f683a875b0d84c387e9c4cddd69c406 cuttlefish-reduced-virt'
    )
  elif ! git -C device/google/cuttlefish apply --check \
      "$PWD/vendor/emulatte/Image/cuttlefish-reduced-virt.patch" 2>/dev/null; then
    echo "Check the phone makefile. Run player_patches remove reduced-virt after a comparison." >&2
    exit 1
  elif [[ ${2:-} == microg ]]; then
    entries=(
      'device/google/cuttlefish 2258630a0f683a875b0d84c387e9c4cddd69c406 microg/cuttlefish-microg'
      'frameworks/base 008444ab4b0b846a884dcbe6de97d8d5cd4e7451 microg/frameworks-base-microg'
    )
  fi
  pending=()
  for entry in "${entries[@]}"; do
    read -r project pin name <<< "$entry"
    if [[ $(git -C "$project" rev-parse HEAD) != "$pin" ]]; then
      echo "Unexpected revision in $project" >&2
      exit 1
    fi
    patch="$PWD/vendor/emulatte/Image/$name.patch"
    if git -C "$project" apply "${backward[@]}" --check "$patch" 2>/dev/null; then
      continue
    fi
    git -C "$project" apply "${forward[@]}" --check "$patch" || exit 1
    pending+=("$entry")
  done
  for ((i=0; i<${#pending[@]}; i++)); do
    read -r project pin name <<< "${pending[i]}"
    if ! git -C "$project" apply "${forward[@]}" "$PWD/vendor/emulatte/Image/$name.patch"; then
      echo "Could not $1 $name in $project" >&2
      for ((j=i-1; j>=0; j--)); do
        read -r project pin name <<< "${pending[j]}"
        git -C "$project" apply "${backward[@]}" "$PWD/vendor/emulatte/Image/$name.patch" ||
          echo "Rollback failed for $name in $project" >&2
      done
      exit 1
    fi
  done
)
player_patches apply
```

- [cuttlefish.patch](cuttlefish.patch) removes `set_adb`, unauthenticated adb and fixed adb listeners for the player product. It also removes the preproduction remote provisioning settings and Google's location flag, and keeps the Bluetooth feature declared. The board configuration checks for development adb defaults during the build.
- [goldfish-hwc3.patch](goldfish-hwc3.patch) lets the composer resize a scanout without detaching it. It serialises hotplug callbacks and allocates any new software buffers before committing the plane and mode changes together. If allocation or the atomic commit fails, the previous mode stays active and the next hotplug event can retry. The common DRM flush path skips frames of the wrong size. The composer also respects software buffer stride, omits DPI when the physical size is zero, frees old mode blobs and reports the current vsync period until the new one takes effect. The DRM client keeps the composer client alive during a hotplug report and lets go of it after its event lock. A client that ends while SurfaceFlinger restarts then cannot block the next one. The module now fails to compile on a thread-safety warning.
- [The product](aosp_player_cf_arm64.mk) disables local display mirroring and sets Android's multi-file EGL cache to 128 MiB. [The touchscreen map](input/README.md) ties each touchscreen to a physical port. The guest service resolves each port to the current logical display ID.
- `PRODUCT_BUILD_PVMFW_IMAGE := false` omits firmware for nested protected VMs. The engine has no `pvmfw` partition. Keep Android Verified Boot checks enabled.

The default still builds the full Android Virtualization Framework (AVF).
Use the [separate source comparison](reduced-virt.md) to test the framework
without the nested VM binaries. Keep that patch out of normal builds.

[goldfish-external-display.patch](goldfish-external-display.patch) makes Android treat the player's secondary scanouts as external displays. Android 17 may keep a new external display disabled until the user gives consent. This patch stays opt-in until tested on a booted guest. The patched composer reports a secondary display as external only while `ro.vendor.emulatte.external_displays` is true, and nothing sets that property by default.

To try it, add `ro.vendor.emulatte.external_displays=true` to `PRODUCT_VENDOR_PROPERTIES` in [the product](aosp_player_cf_arm64.mk). Both image paths take vendor properties from there. For a source build, also apply the patch to `device/generic/goldfish` after `player_patches apply` and reverse it before `player_patches remove`. For a repack, also append the patch to `composer.patches` in [payload.json](remix/payload.json). [The parity test](../../Tests/Android/test_remix_parity.py) fails while the property is set, which keeps it out of the defaults.

Before changing source revisions, running another `repo sync` or building a different product, run `player_patches remove` against the same two patch files. Check both repositories with `git status --short`. Preserve unrelated edits. To update the player sources, compare the old overlay with the new checkout and replace only the files from this project.

### Defaults for a new instance

Nobody should need Android's own screen before opening an app. The product sets these defaults on top of Cuttlefish's. Joining Wi-Fi is the [guest service's job](../GuestService/README.md#networking).

[The repack payload](remix/payload.json) reads properties and file destinations from the product makefiles. It applies the same defaults to a stock image without an AOSP build. A repacked image still starts adb.

- **Lock screen.** [EmulatteFrameworkOverlay](overlay/EmulatteFrameworkOverlay/res/values/config.xml) disables swipe so Android can open straight into apps until a credential is set. Choosing **Swipe** in Settings cannot override the image default. The [swipe sharing rules](../../Tests/Lab/README.md#sharing-checks) are therefore tested off-device on the JVM.
- **Radios.** The product leaves out Cuttlefish's Bluetooth, UWB and Thread HALs and tells `apexd` to skip the NFC one. [emulatte-absent-hardware.xml](permissions/emulatte-absent-hardware.xml) also withdraws the UWB, Thread, NFC and Bluetooth LE features, so Android does not start the services that would wait for them. The plain Bluetooth feature stays, and [Bluetooth stays off](#bluetooth). The repack removes the same three vendor HALs and skips NFC. See the [partition inventory](remix/README.md#product-parity).
- **Bug report shortcut.** Cuttlefish starts a bug report when A and B are held together. `init` acts on key chords only while `adbd` runs, so it already did nothing in this product but works in a repacked image. [init.emulatte.rc](init/init.emulatte.rc) removes it from both. `init` rejects the override from any other partition except `odm`.
- **One user.** The same overlay APK allows one user and hides the user switcher, because the guest service only works for user 0. Cuttlefish's phone overlay on `vendor` allows four. Android's default order applies `system_ext` last. [Check the compiled overlays](release/README.md#check-a-source-build-before-signing) and confirm the active values on a fresh boot.
- **Audio.** [primary_audio_policy_configuration.xml](audio/primary_audio_policy_configuration.xml) is Cuttlefish's file without the MMAP and compressed offload ports. Its audio HAL accepts those streams and discards the sound, so low-latency AAudio and Oboe games would be silent. The HAL works out its MMAP policy from this file. With this HAL Android ignores `aaudio.mmap_policy`, which the product still sets to 1, never. The HAL also reports a fixed 85 ms latency for ordinary output, compiled into `ModulePrimary::getNominalLatencyMs`. This product leaves that alone.
- **USB.** The engine has no USB controller. The absent-hardware file withdraws USB host mode and Cuttlefish declares no USB accessory feature. Apps on the development guest received `null` for `UsbManager`. [Android 17 can also start the USB service for an emulator](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/java/com/android/server/SystemServer.java#2574), so check `usbManagerAvailable` in the [probe report](../../Tests/Probe/README.md) for each image.
- **Keyboard.** [Two files](keyboard/README.md) make Emulatte Keyboard, the guest service's input method, the only one Android finds and put it on whichever display has the editor. `emulatte-keyboard.xml` turns off the input method in AOSP's keyboard package. `display_settings.xml` gives every app display a local IME policy, which is how the service learns which Mac window an editor belongs to. Typing then follows the Mac's layout and input methods. Without them Android keeps its own keyboard and the Mac sends raw keys.

### Java heap by guest memory

The [engine](https://github.com/nizwar/avo/blob/8758854f168bcc1f13e9988e3177d2f03407994a/engine/hvf/vmm/src/cuttlefish.rs#L234) reports the guest's memory in MiB with an `MB` suffix. The [init rules](init/init.emulatte-heap.rc) match each whole GiB from 6 through 16, including `8192MB` and `9216MB`. Every other value, including `4096MB`, fractional GiB, sizes above 16 GiB and a missing property, keeps the [product defaults](aosp_player_cf_arm64.mk).

| AOSP phone profile | Start | Ordinary app limit | Large heap limit | Target utilisation | Minimum free | Maximum free |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [4096](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/build/phone-xhdpi-4096-dalvik-heap.mk) | 8 MiB | 192 MiB | 512 MiB | 0.6 | 8 MiB | 16 MiB |
| [6144](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/build/phone-xhdpi-6144-dalvik-heap.mk) | 16 MiB | 256 MiB | 512 MiB | 0.5 | 8 MiB | 32 MiB |

Android [imports boot properties](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/init/property_service.cpp#1404) before `early-init`. That event queues the heap change before [late-init queues Zygote](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/rootdir/init.rc#484). The free space values guide garbage collection. Android does not reserve the full limit for every app.

After a cold boot, check `adb shell getprop ro.boot.ddr_size` and `adb shell getprop | grep dalvik.vm.heap`. Compare an app's `ActivityManager.getMemoryClass()` and `getLargeMemoryClass()` with the table.

### Game frame rate

Cuttlefish sets `ro.surface_flinger.game_default_frame_rate_override=60` on both system and vendor. [Android loads product last](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/init/property_service.cpp#1208), so the player's `0` wins. Removing the property would restore [GameManagerService's 60 Hz default](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/app/GameManagerService.java#1590).

Zero [clears the fallback vote](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/services/surfaceflinger/Scheduler/LayerHistory.cpp#453). A game without a request can follow the display rate set in Emulatte. On a 120 Hz display it can draw twice as many frames as at 60 Hz and use more power. The game and hardware still determine the actual rate.

Check `adb shell getprop ro.surface_flinger.game_default_frame_rate_override` for `0`. Check that a game with no request follows a 120 Hz display. The developer option to disable the default sends zero too, so toggling it cannot restore the stock vote.

### Display events

The product sets `ro.surface_flinger.enable_frame_rate_override=false`. Unset means on. Each time a display connects, [SurfaceFlinger's scheduler](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/services/surfaceflinger/Scheduler/Scheduler.cpp#1843) can then post one `ModeAndFrameRateOverridesChanged` event for every display that is on. From about seven displays those events alone fill `system_server`'s 7-message buffer. SurfaceFlinger [drops](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/services/surfaceflinger/Scheduler/EventThread.cpp#793) a connected `Hotplug` that arrives at that moment, and the Mac window waits for a display that Android never announces.

The composer offers one mode per display. With the override off, a selector [has nothing to switch](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/services/surfaceflinger/Scheduler/RefreshRateSelector.h#351) and works out no per-app rates. The same property sets the defaults for the touch timer and content detection, which turn off too. Neither has another mode to choose here.

In a development guest, ten rounds of fifteen windows with the property unset lost 2 hotplug and 1,276 mode events on `system_server`'s connection. With `false` they lost none, and the median time to the last picture stayed 6.5 s.

The price:

- An app can no longer ask Android to hold it below the display's frame rate. `Surface.setFrameRate` does not slow its callbacks.
- Game Mode's frame rate override has no effect, because it depends on the same switch.

To check an image, confirm that `adb shell getprop ro.surface_flinger.enable_frame_rate_override` prints `false`. Record the log to a file while you test, with `adb logcat > display.log` started first, because the log buffer holds only about the last 20 seconds of such a test. Then open and close fifteen windows ten times. Every window must show a picture. Take the system server's process ID from `adb shell pidof system_server` and search the file for `Failed dispatching`. There must be no line for `Hotplug` or `ModeAndFrameRateOverridesChanged` whose connection names that `pid`.

### Bluetooth

The engine gives Android no Bluetooth controller. Android gets an adapter that is always off.

The adapter has to exist. Without the Bluetooth feature [Android starts no Bluetooth service](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/java/com/android/server/SystemServer.java#1826) and [`getDefaultAdapter()` returns null](https://android.googlesource.com/platform/packages/modules/Bluetooth/+/refs/tags/android-17.0.0_r2/framework/java/android/bluetooth/BluetoothAdapter.java#976). Android's Settings then crashes. [Connected devices](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsLib/src/com/android/settingslib/bluetooth/BluetoothUtils.java#819) calls the null adapter. [Sound](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsLib/src/com/android/settingslib/media/LocalMediaManager.java#151) uses a media manager that is only created when there is an adapter. No setting avoids either call.

The native stack must never start. It [aborts when the controller does not answer](https://android.googlesource.com/platform/packages/modules/Bluetooth/+/refs/tags/android-17.0.0_r2/system/gd/hci/hci_layer.cc#100), and also [when the HAL reports an error](https://android.googlesource.com/platform/packages/modules/Bluetooth/+/refs/tags/android-17.0.0_r2/system/gd/hal/hci_backend_aidl.cc#47), so a stub HAL would not help. Two defaults keep it off.

- [EmulatteFrameworkOverlay](overlay/EmulatteFrameworkOverlay/res/values/config.xml) adds `no_bluetooth` to the [restrictions Android sets when it creates user 0](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/pm/UserTypeFactory.java#548). The system service then [refuses every request to turn Bluetooth on](https://android.googlesource.com/platform/packages/modules/Bluetooth/+/refs/tags/android-17.0.0_r2/service/src/PermissionChecker.kt#138), scanning requests included. If the Bluetooth process is started some other way, it [returns before it loads the native stack](https://android.googlesource.com/platform/packages/modules/Bluetooth/+/refs/tags/android-17.0.0_r2/android/app/src/com/android/bluetooth/btservice/AdapterService.java#849).
- [`def_bluetooth_on`](overlay/frameworks/base/packages/SettingsProvider/res/values/defaults.xml) is false. Otherwise [leaving airplane mode](https://android.googlesource.com/platform/packages/modules/Bluetooth/+/refs/tags/android-17.0.0_r2/service/src/com/android/server/bluetooth/BluetoothManagerService.java#478) starts the Bluetooth process without checking the restriction.

Two more defaults hide things that could not work. [Quick Settings](overlay/frameworks/base/packages/SystemUI/res/values/config.xml) has no Bluetooth tile, because its switch [waits for a state change](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/bluetooth/qsdialog/BluetoothDetailsContentManager.kt#477) that never comes. Two properties stop Settings from offering LE audio sharing.

On the Bluetooth page the [switch is off and greyed out](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/src/com/android/settings/restriction/PreferenceRestrictionMixin.kt#52). Settings gives no reason. An app that asks to turn Bluetooth on still gets Android's question. Allow and Deny both [return a cancelled result](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/src/com/android/settings/bluetooth/RequestPermissionHelper.kt#41).

Android applies both defaults when it first creates its data. An in-place update keeps existing data. Check both settings on upgraded instances. If old data still has Bluetooth on, Android can crash. Use fresh data to test the defaults.

A controller in the engine would need the Cuttlefish HAL back and both defaults removed.

On a booted guest, check the state first. Expect `1`, `0`, `no_bluetooth` under user 0, `State: OFF` with no crashes, and no `com.android.bluetooth` process.

```sh
adb shell pm list features | grep -c '^feature:android.hardware.bluetooth$'
adb shell settings get global bluetooth_on
adb shell dumpsys user | grep no_bluetooth
adb shell dumpsys bluetooth_manager | head -40
adb shell pidof com.android.bluetooth
```

Open **Settings**, **Sound & vibration** and **Settings**, **Connected devices**, then its Bluetooth and pairing pages. Turn airplane mode on and off. Run `adb shell svc bluetooth enable`. Repeat the state checks, then look for crashes. Expect no output.

```sh
adb logcat -b all -d | grep -E 'FATAL EXCEPTION|Fatal signal|Loading JNI Library|HCI HAL backend'
```

### Return free memory to the Mac

CI build 17174557 ships `virtio_balloon.ko` in `/system_dlkm/lib/modules`, accessible through `/system/lib/modules`. [First-stage init](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/init/first_stage_init.cpp#226) loads modules from the ramdisk, which lacks this driver. At [early-init](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/config/init.vendor.rc#7), Cuttlefish's [loader](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/commands/dlkm_loader/dlkm_loader.cpp#24) reads `/vendor/lib/modules/modules.load`. That list omits the balloon. Adding it there would require rebuilding `vendor_dlkm`. The system load list is empty and the loader skips it.

Both images install [init.emulatte.rc](init/init.emulatte.rc) in [`/vendor/etc/init`](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/init/init.cpp#347). It starts a [one-shot process](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/init/builtins.cpp#286) in the same [modprobe domain as zram](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/config/init.vendor.rc#112). [Stock policy](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/private/modprobe.te#5) lets it load system modules. No boot step waits for the balloon.

The stock kernel has [`CONFIG_VIRTIO_BALLOON=m` and `CONFIG_PAGE_REPORTING=y`](https://android.googlesource.com/kernel/common/+/7db742ad9d16/drivers/virtio/Kconfig#112). [The driver](https://android.googlesource.com/kernel/common/+/7db742ad9d16/drivers/virtio/virtio_balloon.c#1092) registers for free page reporting only if the host negotiates it. Boot with `--return-free-memory` and check the development guest.

```sh
adb shell lsmod | grep virtio_balloon
adb shell 'ls -l /sys/bus/virtio/drivers/virtio_balloon/virtio*'
adb shell getenforce
adb logcat -b all -d | grep 'avc: denied'
```

Expect a loaded module, a bound virtio device and enforcing SELinux with no related denials. Compare the engine's `stats` before and after allocating, touching and freeing memory in the guest. Check that `memory.reports` rises.

### Camera sharing

Both images install [the camera configuration](camera/external_camera_config.xml) at `/vendor/etc/external_camera_config.xml`. Sharing stays off by default. Without `--cameras`, [the engine](https://github.com/nizwar/avo/blob/8758854f168bcc1f13e9988e3177d2f03407994a/engine/hvf/vmm/src/cuttlefish.rs#L266-L272) selects the emulated provider and [creates no virtio-media cameras](https://github.com/nizwar/avo/blob/8758854f168bcc1f13e9988e3177d2f03407994a/engine/hvf/vmm/src/cuttlefish.rs#L954-L964). The [emulated provider](https://android.googlesource.com/platform/hardware/google/camera/+/refs/tags/android-17.0.0_r2/devices/EmulatedCamera/hwl/ConfigUtils.cpp#467) reads its own JSON configuration. The XML has no effect on that path.

With `--cameras`, the engine selects Cuttlefish's [virtio-media provider](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/hals/virtio_media/src/provider/ExternalCameraProvider.cpp#74). Three details matter on Android 17.

- [The parser](https://android.googlesource.com/platform/hardware/interfaces/+/refs/tags/android-17.0.0_r2/camera/device/default/ExternalCameraUtils.cpp#49) returns before reading `Device` if `Provider` or `ignore` is missing. [The initial scan](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/hals/virtio_media/src/provider/ExternalCameraProvider.cpp#314) matches `0` against the suffix of `/dev/video0`, the [loopback node](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/hals/virtio_media/src/common/V4l2Utils.h#31). Android camera ID 0 starts at `/dev/video1`. [Hotplug](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/hals/virtio_media/src/provider/ExternalCameraProvider.cpp#415) bypasses the list. [Device discovery](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/hals/virtio_media/src/provider/ExternalCameraProvider.cpp#235) separately checks the virtio-media bus and capture capability.
- [The default bounds](https://android.googlesource.com/platform/hardware/interfaces/+/refs/tags/android-17.0.0_r2/camera/device/default/ExternalCameraUtils.cpp#217) are 30 fps at VGA, 7.5 at 720p and 5 at 1080p. Both HD sizes would lose all [engine rates](https://github.com/nizwar/avo/blob/8758854f168bcc1f13e9988e3177d2f03407994a/engine/hvf/vmm/src/virtio/media.rs#L39-L40). [The HAL](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/hals/virtio_media/src/device/VirtioMediaCameraDevice.cpp#1002) takes the first row that covers the width for vertical cropping or the height for horizontal cropping. One 1920×1080 row at 30 fps admits 15 and 30 fps at all three sizes.
- [Sensor orientation](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/hals/virtio_media/src/device/VirtioMediaCameraDevice.cpp#551) describes the landscape sensor relative to the natural display. The HAL recommends 270° for portrait phones. It publishes this value as metadata. The XML does not rotate pixels or mirror the front camera.

On a booted guest, compare the default camera list before and after installing the image. With sharing enabled, check that the provider stays up, the loopback node stays hidden and each enabled camera reports the right facing and orientation. Check preview and capture at both rates for each size, including portrait rotation and selfie mirroring.

## Virtual windows

The default service has no virtual window operations or extra permissions. For a lab build, export `EMULATTE_VDM=true` before lunch and keep it set through the build. Use a separate output directory and a fresh data disk. Unset the variable to select the default. The product includes the [virtual window service](../GuestService/vdm/README.md), a framework overlay and extra system_ext policy. Check for `vdm` in the feature list after boot. Run [Gate 2](../GuestService/vdm/Gate2.md) with `--image`.

## Build and record the inputs

For each build, choose a unique numeric `BUILD_NUMBER`
and export it before `lunch`. Replace the example below. Keep the same
number through `m dist`. [Soong](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/ui/build/config.go#767)
otherwise uses `eng`, which the release tools cannot use as a build number.
Keep this function in the same Bash session for either product. It asks
Soong where the files went and checks both build stamps before selecting
the two archives. Stop on any error.

```bash
player_archives() {
  local out dir number tag targets images_zip
  unset archive images dist
  if [[ $# != 1 || ! ${BUILD_NUMBER-} =~ ^[0-9]+$ || ${TARGET_PRODUCT-} != "$1" ]]; then
    echo "Check BUILD_NUMBER and the product selected by lunch" >&2
    return 1
  fi
  out=$(build/soong/soong_ui.bash --dumpvar-mode --abs OUT_DIR) || return 1
  dir=$(build/soong/soong_ui.bash --dumpvar-mode --abs DIST_DIR) || return 1
  [[ $out == /* && $dir == /* ]] || return 1
  number=$(cat -- "$out/soong/build_number.txt") || return 1
  tag=$(cat -- "$out/file_name_tag.txt") || return 1
  if [[ $number != "$BUILD_NUMBER" || $tag != "$number" ]]; then
    echo "Build stamps disagree with BUILD_NUMBER in $out" >&2
    return 1
  fi
  targets="$dir/$1-target_files-$tag.zip"
  images_zip="$dir/$1-img-$tag.zip"
  if [[ ! -f $targets || ! -s $targets || ! -f $images_zip || ! -s $images_zip ]]; then
    echo "Missing or empty archives for $1 build $tag in $dir" >&2
    return 1
  fi
  dist=$dir
  archive=$targets
  images=$images_zip
}
```

```bash
export BUILD_NUMBER=10001
source build/envsetup.sh
lunch aosp_player_cf_arm64-cp4a-user
build/soong/soong_ui.bash --dumpvar-mode TARGET_DEVICE
```

Check that `lunch` reports `TARGET_BUILD_VARIANT=user` and `TARGET_PRODUCT=aosp_player_cf_arm64`. The dump command should print `player_arm64`. If this output tree contains a build made without the patches, run `m installclean` before rebuilding.

```bash
m selinux_policy EmulatteGuestService EmulatteLogReader
m dist
player_archives aosp_player_cf_arm64
repo manifest -r -o "$dist/manifest-pinned-$BUILD_NUMBER.xml"
git -C "$PLAYER" rev-parse HEAD > "$dist/player-revision-$BUILD_NUMBER.txt"
printf '%s\n' "$BUILD_NUMBER" > "$dist/player-build-number-$BUILD_NUMBER.txt"
```

The build stamps [the composer it installs](composer/README.md#which-composer-an-image-carries) into `ro.emulatte.composer_sha256`.

Soong chooses build parallelism. Keep both patches with the recorded revisions. A repo manifest omits working tree edits and the copied product.

For the default product, [check the archive before signing](release/README.md#check-a-source-build-before-signing).
Use the paths selected by `player_archives` even if older ZIPs remain in the same directory.

```bash
python3 -B "$PLAYER/Android/Image/release/source_target.py" "$archive" \
  --build-number "$BUILD_NUMBER" --product-out "$ANDROID_PRODUCT_OUT" \
  --tools "$ANDROID_HOST_OUT/bin" > "$dist/player-target-$BUILD_NUMBER.json"
```

Read the report even on exit 1. Keep it beside the pinned manifest.
Continue with the [image checks](#check-the-output-before-boot) before
trying a private boot. The CI signing command cannot use this ZIP yet.

## Optional microG image

The [second product](microg/aosp_player_cf_arm64_microg.mk) inherits the player and installs microG Services (GmsCore) and microG Companion as privileged apps on `system_ext`. The default build needs neither the APKs nor the variant's two patches. [The Cuttlefish patch](microg/cuttlefish-microg.patch) extends the player's adb and provisioning settings to the new product name. [The framework patch](microg/frameworks-base-microg.patch) reports Google's certificate for microG's two packages. Both patches go on together. The Cuttlefish patch stops the build of every other Cuttlefish product, so the default image cannot come from the same tree. The framework change also does nothing unless the image sets `ro.emulatte.microg`, which only the variant does.

[Signature spoofing for microG](microg/README.md) covers what that change does, how to try it on a repacked stock image and what to check on a device. Try these after boot too.

- For push, open microG Settings, enable Google device registration and Cloud Messaging, then start the client app. Test delivery again after the guest goes idle. GmsCore is exempt from power saving. A suspended VM cannot receive messages.
- Test map display and a location request separately. Maps support varies by API. A location fix depends on the guest's available providers and data. The image adds no Mac location feed.
- For basic Google sign-in, add an account in microG Settings. Some apps need unsupported sign-in flows. The image does not support Play Store downloads or in-app billing. Play Integrity will not pass.

Registration, push and sign-in contact Google. Map and location providers can receive requests too. The image gives GmsCore [privileged access](microg/privapp-permissions-microg.xml) for push and location. The [revocable defaults](microg/default-permissions-microg.xml) cover notifications, account access and location, including in the background. These are a subset of [microG's self-checks](https://github.com/microg/GmsCore/blob/998388eba3cc2e09deae4a5387c962e3fc6770e4/play-services-core/src/main/java/org/microg/gms/ui/SelfCheckFragment.java). Companion cannot silently install or delete apps.

Use a fresh AOSP checkout and follow the instructions through `player_patches apply`. Define [`player_archives`](#build-and-record-the-inputs) and choose a new build number in place of the example below. Use the following commands in place of the default build. Put `curl`, `sha256sum`, `unzip`, Java and Android SDK Build Tools' `apksigner` on `PATH`.

[microG builds with Gradle](https://github.com/microg/GmsCore/wiki/Building). The pinned Cuttlefish product ignores Android.mk, and microG has no Soong build for the two apps. [fetch.sh](microg/fetch.sh) downloads the standard APKs from [v0.3.19.252432](https://github.com/microg/GmsCore/releases/tag/v0.3.19.252432). It checks each SHA-256 digest, verifies the APK signature and pins the signing certificate before installing either file under `vendor/emulatte/Image/microg/prebuilts` in AOSP. Keep this directory out of the Emulatte repository. See the [licence notes](../../ThirdParty/microG/README.md).

```bash
player_patches apply microg
vendor/emulatte/Image/microg/fetch.sh
export BUILD_NUMBER=10002
source build/envsetup.sh
lunch aosp_player_cf_arm64_microg-cp4a-user
build/soong/soong_ui.bash --dumpvar-mode TARGET_DEVICE
m selinux_policy EmulatteGuestService EmulatteLogReader EmulatteGmsCore EmulatteMicroGCompanion
m dist
player_archives aosp_player_cf_arm64_microg
repo manifest -r -o "$dist/manifest-pinned-$BUILD_NUMBER.xml"
git -C "$PLAYER" rev-parse HEAD > "$dist/player-revision-$BUILD_NUMBER.txt"
printf '%s\n' "$BUILD_NUMBER" > "$dist/player-build-number-$BUILD_NUMBER.txt"
```

Expect `player_arm64`. Stage this build's images as described [below](#check-the-output-before-boot). The verifier hard-codes the default product name. Replace only its final invocation with this command.

```bash
sed 's/^PRODUCT = "aosp_player_cf_arm64"$/PRODUCT = "aosp_player_cf_arm64_microg"/' \
  vendor/emulatte/Image/verify-images.sh | bash -s -- player-images "$archive"
```

Check both APKs in `SYSTEM_EXT/priv-app` against the downloaded files after release signing. Both have compressed dex. Soong copies them intact and skips its compression check. Android skips native library extraction for bundled apps, so the fetch step also extracts GmsCore's ARM64 libraries. Check that `EmulatteGmsCore/lib/arm64` resolves to `/system_ext/lib/EmulatteGmsCore` on the guest.

To undo the patches, run `player_patches remove microg` before `player_patches remove`. If the first command fails, the framework patch may still be there. Check `git -C frameworks/base status --short` before you build the default product. Run `m installclean` before building the default product again. Keep the variant's output and writable VM state separate from the default image. This variant has yet to be built or booted.

## Check the output before boot

By default the product output is in `out/target/product/player_arm64/` and both archives are in `out/dist/`. Use `$archive` and `$images` from the same build session. The Mac engine requires these nine regular files in one folder.

```text
boot.img          init_boot.img            vendor_boot.img
super.img         userdata.img             vbmeta.img
vbmeta_system.img vbmeta_system_dlkm.img   vbmeta_vendor_dlkm.img
```

Use a fresh staging directory. [Cuttlefish's image list](https://android.googlesource.com/device/google/cuttlefish/+/2258630a0f683a875b0d84c387e9c4cddd69c406/required_images) includes all nine. Expect the original target-files archive to include the same files under `IMAGES/` except for `super.img`. The distribution tools assemble that image from the partition inputs. Check that both super properties below are `true`.

```bash
unzip -p "$archive" META/misc_info.txt |
  grep -E '^(build_super_partition|super_image_in_update_package)='
mkdir player-images &&
  unzip "$images" -d player-images &&
  vendor/emulatte/Image/verify-images.sh player-images "$archive"
```

Read all warnings and gaps in [the verification report](verify-images.md). With the matching archive, check for `ro.debuggable=0`, `ro.adb.secure=1`, no automatic adb startup, a platform guest APK and JNI library, its privileged permission allowlist, the SELinux mapping and 16 touchscreen ports. Inspect the built framework overlay and verify SELinux enforcement on a running image separately.

The player expects zero vbmeta flags and five required one-level chains for `boot`, `init_boot`, `vbmeta_system`, `vbmeta_system_dlkm` and `vbmeta_vendor_dlkm`. A separate `vendor_boot` chain is optional. A chain to a missing partition is an image error. Fix the product configuration and rebuild. The verifier checks layout and consistency. It cannot establish image authenticity or prove a successful boot.

## Boot on Apple silicon

Move the verified image folder to the Mac and choose it in [Android Runtime](../../Docs/FirstRun.md). Supply the trusted Android public key for verified boot. For a repacked development image, use `avo-vmm-dev` and a fresh instance. The x86-64 build host produces the guest. The Mac runs it. The Cuttlefish Linux host package is unnecessary for this path.

Choose [**Android storage**](../../Docs/Instances.md#android-storage) before starting. At first start the engine copies eight system images into the instance's `disks-<n>` folder. It creates blank sparse userdata and metadata partitions for Android to format. Keep the original `userdata.img` with the image set for verification. On subsequent starts the engine reopens the existing disks together.

For a separate command-line check, use a developer engine or start a disposable release instance with the [test starter](../../Tests/Acceptance/README.md#use-an-engine-without-named-sockets). Set `RUNTIME` to the private folder containing `control.sock` and `vsock.sock`. A release engine started by Emulatte has neither socket. Once user 0 unlocks, run the development app's probe from the Mac checkout.

```bash
Tools/build-macos.sh
build/Emulatte.app/Contents/MacOS/Emulatte --probe "$RUNTIME"
```

A reply confirms access to the app and display lists over vsock. Check display 0 first, then open two apps, resize them and check that typing and touches reach the intended window. Check adb defaults, SELinux, clean shutdown and persistence before using personal data.

## Boot milestones

The `milestones` word in `ro.emulatte.features` means the image includes [four init actions](init/init.emulatte-milestones.rc). Each writes one fixed message to `/dev/kmsg`. On the Mac, look for these messages on the kernel console (`hvc0`) after the timestamp and thread ID.

Keep `\n` immediately after the closing quote in each write. Android 17's [init tokenizer](https://android.googlesource.com/platform/system/core/+/f27a8b52f9bf2b6c185c244ea0d7373df6ecfd8a/init/tokenizer.cpp#67) treats it as a newline there. Inside the quotes it copies both characters literally. Without a newline the kernel can hold the message until the next log entry.

| Message | What Android has reached |
| --- | --- |
| `emulatte-milestone: start` | Second-stage init has loaded the vendor scripts and reached `early-init`. |
| `emulatte-milestone: data` | Init has reached `post-fs-data` after the late mount of `/data`. User files can still be locked. |
| `emulatte-milestone: boot` | ActivityManager has set `sys.boot_completed=1`. User 0 can still be locked. |
| `emulatte-milestone: unlock` | Android has prepared user 0's credential-encrypted storage. The guest service may still be starting. |

On this phone build, [ActivityManager](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/services/core/java/com/android/server/am/ActivityManagerService.java#6428) signals boot before [UserController](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/services/core/java/com/android/server/am/UserController.java#2485) tries to unlock storage. Without a credential, expect `unlock` automatically. With a PIN, reboot and check that `boot` appears before entry and `unlock` after it. [UserDataPreparer](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/services/core/java/com/android/server/pm/UserDataPreparer.java#121) checks user 0 specifically. A screen relock leaves that storage available.

A framework restart can repeat property writes. Count each word once per kernel boot. Treat the messages as progress hints. A missing message alone cannot establish a hang, and `unlock` cannot confirm an update or prove that the guest service is ready.

## Release and data safety

- A plain AOSP build uses public test keys. Follow [AOSP release signing](https://source.android.com/docs/core/ota/sign_builds) for APKs, OTA certificates, APEX containers and payloads, and all AVB keys. Keep private keys outside the source tree.
- [The signing tool](https://android.googlesource.com/platform/build/+/db2af4273fbe327f4d082f92e42193fbbedc3d1b/tools/releasetools/sign_target_files_apks.py#2157) omits userdata. Preserve a pristine, empty `userdata.img` template from the corresponding original distribution archive. Regenerate the release image archive with `img_from_target_files` on the signed target files. Pair its eight images with the preserved template and verify the final set. Using the original `super.img` would restore the pre-signing partition contents. `super_empty.img` holds no system payload.
- The release engine requests enforcing SELinux and reports a green, locked boot state. The developer engine requests permissive SELinux and reports an orange, unlocked boot state. Both use Cuttlefish's software KeyMint and Gatekeeper. These provide no hardware-backed attestation. The service policy uses `unconstrained_vsock_violators` for a dedicated domain, which needs compliance review.
- The product adds no Google Play or Google Mobile Services packages. Audit inherited network services, redistribute only components with documented rights, include all notices and provide corresponding kernel source. Google Play distribution needs separate authorisation.
- Check the finished image for the [services that report to the host](release/README.md#services-that-report-to-the-host). Leave out the continuous log stream, adb proxy, crash dump transmitter and virtual window lab features.
- Keep `userdata`, `metadata`, `misc`, KeyMint state and the rest of an instance together. Changing signing keys, downgrading Android or replacing the key service can make encrypted data inaccessible. Changing the original images leaves an existing instance alone. Choose **Set Up Another Android…** to test fresh images. Use a compatible signed update to keep the data. Never replace an existing VM's writable state with a build template.
