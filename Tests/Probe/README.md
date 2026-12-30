# Android capability probe

Run this on an unlocked Android 17 arm64 guest. The probe is an ordinary app. It
does not need root, a platform signature or a guest service connection. It shows
the output path, writes one JSON file and closes its activity.

## Collect with adb

Download the `EmulatteProbe` artifact from the Android guest workflow and unzip
it. Each build uses a new signing key. Pull any previous report before removing
an older installation with `adb uninstall org.local.emulatte.probe`.

```sh
adb install EmulatteProbe.apk
adb shell am start -W -n org.local.emulatte.probe/.ProbeActivity
```

Wait for the activity to close. The `-W` option waits for launch only. Then run

```sh
adb pull /sdcard/Android/data/org.local.emulatte.probe/files/report.json new.json
python3 -B Tests/Probe/compare.py old.json new.json
```

A fresh install reads camera characteristics without opening a camera.
To test opening each camera, use `adb install -g EmulatteProbe.apk` instead.
The `-g` flag grants the camera permission. Opening a camera **can prompt
for camera access on the Mac**. The probe closes each camera without a
capture session. It waits up to 10 seconds for each callback. If you granted
access on an earlier run, revoke it in Android settings to skip opening.

The probe replaces its last report on each run. If no report appears, check
`adb logcat -d -s EmulatteProbe` for a storage error. Reports include the build
fingerprint and device names. Review them before sharing.

## Collect on a release image

Start a disposable release instance with the
[test starter](../Acceptance/README.md#use-an-engine-without-named-sockets).
Use its `RUNTIME` folder for `vsock.sock`. A release engine started by
Emulatte has no such socket. Connect a development build of Emulatte with
[Running engine](../../Docs/FirstRun.md#running-engine), open Android System
and unlock it. This works without adb. Unzip the workflow artifact first.
Remove a previous build in Android settings if its signing key differs.

```sh
python3 -B Tests/Probe/collect.py "$RUNTIME" EmulatteProbe.apk new.json
```

1. The script sends `install`. In Android System allow Emulatte Guest Service
   as the source if asked, then confirm installation.
2. The script sends `launch` on display 0. Wait for Emulatte Probe to appear
   and close. Press Return in the terminal.
3. The script sends `file.export`. In the Android file picker's sidebar choose
   **Emulatte Probe**, then **report.json**. The read-only provider lists the
   last completed report and any [release markers](../Acceptance/README.md#check-equal-size-marker-contents)
   in the probe's own expansion folder. The picker grants the guest service
   access to the selected file.
4. The script accepts the named document, waits for the final success frame
   and checks the JSON before creating `new.json`. Choose a new output name
   for each run. Cancel the picker or press Control-C to stop.

## Read a comparison

```sh
python3 -B Tests/Probe/compare.py old.json new.json
```

You can compare schemas 1 and 2 in either order. Mixed comparisons show
the schema change and compare shared measurements. They map the old codec
fields `hardwareAccelerated` and `softwareOnly` to their new names. Compare
two schema 2 reports to see changes to the new fields.

A plus sign marks an addition and a minus sign marks a removal. An arrow shows
an old value followed by its replacement. Codec identity includes the name,
MIME type and encoder flag. The order of extensions, profiles and devices does
not matter. ABI order matters because Android prefers the first supported ABI.
Check errors before treating a missing section as a lost capability.

For the Android Extension Pack, check both `graphics.extensionPack` and the
presence of `GL_ANDROID_extension_pack_es31a` in `graphics.es3.extensions`.
The first is a package manager declaration. The second comes from the driver.

[Android 17 can start the USB service on an emulator](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/java/com/android/server/SystemServer.java#2574)
without USB hardware. The probe never lists or opens USB devices or requests
USB permission.

## Schema 2

The root is an object with integer `schema` set to 2. A failed query can leave
a field absent or a section incomplete. Each entry in `errors` has a query
`path`, exception `class` and nullable `message`. Empty arrays mean the query
returned no entries unless an error says otherwise. Android and Vulkan enums
and masks use their API integer values.

| Field | Contents |
| --- | --- |
| `build` | `fingerprint`, integer `sdk`, `securityPatch`, ordered `abis`, `pageSize` in bytes, and literal keys `ro.emulatte.revision` and `ro.emulatte.features`. Missing or unreadable properties are null. |
| `graphics` | `reported` is the system GLES version string. `extensionPack` is the declared Android feature. `es2` and `es3` each use a separate EGL pbuffer context. |
| `graphics.es2`, `graphics.es3` | Driver `renderer`, `vendor`, actual `version`, string array `extensions`, `maxTextureSize` in pixels and integer array `compressedTextureFormats`. A driver can return a newer version than requested. |
| `graphics.vulkan` | Loader `instanceVersion` and `devices`. Each physical device has `name`, `type`, `apiVersion`, extension names in `extensions` and a `features` object with the 55 core `VkPhysicalDeviceFeatures` flags. See the additional fields below. Versions use major.minor.patch. |
| `displays[]` | `id`, active physical `width` and `height` in pixels, `densityDpi`, `refreshRate` in Hz and `modes` with width, height, refresh rate and `hdrTypes`. Active `hdr` has `types`, `min`, `max` and `maxAverage` in cd/m². `cutout` is null or has `bounds` rectangles and `safeInsets` in left, top, right, bottom order. |
| `codecs[]` | One entry per codec and MIME `type`, including aliases. Fields include `name`, `encoder` and `profileLevels` pairs of `profile` and `level`. See the identity and classification fields below. |
| `codecs[].video` | Independent `maxWidth`, `maxHeight` and `maxFps`. At maximum width, `heightAtMaxWidth` gives the largest supported height and `fpsAtMaxWidth` gives the maximum rate for that pair. The probe reads advertised limits. It does not measure throughput. |
| `audio` | `lowLatency`, `pro`, nullable string properties `android.media.property.OUTPUT_FRAMES_PER_BUFFER` and `android.media.property.OUTPUT_SAMPLE_RATE`, and `devices` with `id`, `type`, `input`, `output`, `sampleRates` in Hz, `channelMasks`, `channelIndexMasks` and `encodings`. |
| `sensors[]` | `name`, `type`, `stringType`, `vendor`, `range`, `resolution` in sensor units and `minDelayUs` in microseconds. |
| `cameras[]` | String `id`, `facing`, hardware `level`, `opened` (true for success, false for a failed attempt, null when permission was absent), and `jpeg` and `yuv` output lists for JPEG and YUV_420_888. Each size has pixel `width`, `height`, `minFrameNs` and `stallNs`. |
| `inputs[]` | `id`, `name`, `sources` mask and `keyCharacterMap` keyboard type. |
| `features` | Package manager feature names mapped to version numbers. An unnamed GLES requirement uses `reqGlEsVersion` with a version string. |
| `memory` | `classMiB`, `largeClassMiB` and Boolean `lowRam`. |
| `storage.data`, `storage.shared` | `totalBytes` is the filesystem size. `freeBytes` includes reserved blocks. `availableBytes` counts only space available to apps. Both paths can share a filesystem. |

### New fields and examples

These values illustrate the format. The device supplies the actual values.

| Field | Example | Meaning |
| --- | --- | --- |
| `sharedLibraries` | `["android.test.runner"]` | Java shared libraries from PackageManager for `uses-library`. |
| `nativeLibraries` | `["libvulkan.so"]` | Public sonames for `uses-native-library`. The probe reads `etc/public.libraries.txt` and `etc/public.libraries-*.txt` under system, vendor, system_ext and product. It skips 32-bit-only entries. Check `errors` for unreadable files before treating a name as absent. |
| `webView` | `{"package":"com.android.webview","versionName":"140.0.7339.0","versionCode":733900000}` | Current WebView provider, or null if none is available. |
| `locationProviders` | `["gps","passive"]` | All provider names, including disabled providers. The probe never requests a position. |
| `usbManagerAvailable` | `true` | `true` if `getSystemService(UsbManager.class)` returned a manager, `false` for null. Older probes omit this field. |
| `graphics.vulkan.devices[].limits.maxPerStageDescriptorStorageBuffers` | `16` | Per-stage storage buffer descriptor limit. |
| `graphics.vulkan.devices[].features` | `{"variablePointersStorageBuffer":true,"variablePointers":false,"samplerYcbcrConversion":true}` | Additional flags from Vulkan 1.1 or later. Absent on 1.0. |
| `graphics.vulkan.devices[].queueFamilies` | `[{"index":0,"flags":7,"count":1}]` | Family index, Vulkan queue flag mask and number of queues. A mask of 7 includes graphics, compute and transfer. |
| `cameras[]` | `{"flashAvailable":false,"afModes":[0,1],"capabilities":[0]}` | Flash availability, autofocus modes and request capabilities from CameraCharacteristics. |
| `codecs[]` | `{"canonicalName":"c2.example.decoder","isAlias":false,"isHardwareAccelerated":false,"isSoftwareOnly":false,"isVendor":true}` | Android reports each flag independently. Both acceleration and software flags can be false. |

[Android Vulkan compute level 0](https://developer.android.com/reference/android/content/pm/PackageManager#FEATURE_VULKAN_HARDWARE_COMPUTE)
requires `VK_KHR_variable_pointers`, the `variablePointers` feature and at least
16 storage buffer descriptors per stage on a hardware device. Check the same
device's extension list, feature flags and limit together.

## Build and test

On x86-64 Linux, use the [repacker prerequisites](../../Android/Image/remix/README.md#build-on-linux)
and a private work directory outside the checkout.

```sh
python3 -B -m unittest discover -s Tests/Probe -v
python3 -B Android/Image/remix/check_guest.py "$work" --probe
```

The second command builds the guest and probe with the same pinned tools.
The NDK library reads Vulkan device data and the two optional system properties.
The host test checks JSON serialization, service availability, failed queries,
library lists and Vulkan device data.
The temporary directory holds the unsigned guest and the disposable signing key.
Only `$work/EmulatteProbe.apk` and the input cache survive.
