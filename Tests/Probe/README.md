# Android capability probe

Run this on an unlocked Android 17 arm64 guest. The probe is an ordinary app. It
does not need root, a platform signature or a guest service connection. It shows
the output path, writes one JSON file and closes its activity.

## Collect a report

Download the `EmulatteProbe` artifact from the Android guest workflow and unzip
it. Each build uses a new signing key. Pull any previous report before removing
an older installation with `adb uninstall org.local.emulatte.probe`.

```sh
adb install -g EmulatteProbe.apk
adb shell am start -W -n org.local.emulatte.probe/.ProbeActivity
```

Wait for the activity to close. The `-W` option waits for launch only. Then run

```sh
adb pull /sdcard/Android/data/org.local.emulatte.probe/files/report.json new.json
python3 -B Tests/Probe/compare.py old.json new.json
```

The camera permission is the only runtime permission. The `-g` option grants it
at install time. Each camera opens and closes without a capture session. A
camera callback has 10 seconds to complete so a stalled device cannot block
the report. Without the grant, open attempts record a permission error.

The probe replaces its last report on each run. If no report appears, check
`adb logcat -d -s EmulatteProbe` for a storage error. Reports include the build
fingerprint and device names. Review them before sharing.

## Read a comparison

A plus sign marks an addition and a minus sign marks a removal. An arrow shows
an old value followed by its replacement. Codec identity includes the name,
MIME type and encoder flag. The order of extensions, profiles and devices does
not matter. ABI order matters because Android prefers the first supported ABI.
Check errors before treating a missing section as a lost capability.

For the Android Extension Pack, check both `graphics.extensionPack` and the
presence of `GL_ANDROID_extension_pack_es31a` in `graphics.es3.extensions`.
The first is a package manager declaration. The second comes from the driver.

## Schema 1

The root is an object with integer `schema` set to 1. A failed query can leave
a field absent or a section incomplete. Each entry in `errors` has a query
`path`, exception `class` and nullable `message`. Empty arrays mean the query
returned no entries unless an error says otherwise. Android and Vulkan enums
and masks use their API integer values.

| Field | Contents |
| --- | --- |
| `build` | `fingerprint`, integer `sdk`, `securityPatch`, ordered `abis`, `pageSize` in bytes, and literal keys `ro.emulatte.revision` and `ro.emulatte.features`. Missing or unreadable properties are null. |
| `graphics` | `reported` is the system GLES version string. `extensionPack` is the declared Android feature. `es2` and `es3` each use a separate EGL pbuffer context. |
| `graphics.es2`, `graphics.es3` | Driver `renderer`, `vendor`, actual `version`, string array `extensions`, `maxTextureSize` in pixels and integer array `compressedTextureFormats`. A driver can return a newer version than requested. |
| `graphics.vulkan` | Loader `instanceVersion` and `devices`. Each physical device has `name`, `type`, `apiVersion`, extension names in `extensions` and a `features` object with all 55 Boolean fields of the core `VkPhysicalDeviceFeatures` struct. Versions use major.minor.patch. |
| `displays[]` | `id`, active physical `width` and `height` in pixels, `densityDpi`, `refreshRate` in Hz and `modes` with width, height, refresh rate and `hdrTypes`. Active `hdr` has `types`, `min`, `max` and `maxAverage` in cd/m². `cutout` is null or has `bounds` rectangles and `safeInsets` in left, top, right, bottom order. |
| `codecs[]` | One entry per codec and MIME `type`, including aliases. Fields are `name`, `encoder`, `hardwareAccelerated`, `softwareOnly` and `profileLevels` pairs of `profile` and `level`. |
| `codecs[].video` | Independent `maxWidth`, `maxHeight` and `maxFps`. At maximum width, `heightAtMaxWidth` gives the largest supported height and `fpsAtMaxWidth` gives the maximum rate for that pair. The probe reads advertised limits. It does not measure throughput. |
| `audio` | `lowLatency`, `pro`, nullable string properties `android.media.property.OUTPUT_FRAMES_PER_BUFFER` and `android.media.property.OUTPUT_SAMPLE_RATE`, and `devices` with `id`, `type`, `input`, `output`, `sampleRates` in Hz, `channelMasks`, `channelIndexMasks` and `encodings`. |
| `sensors[]` | `name`, `type`, `stringType`, `vendor`, `range`, `resolution` in sensor units and `minDelayUs` in microseconds. |
| `cameras[]` | String `id`, `facing`, hardware `level`, Boolean `opened`, and `jpeg` and `yuv` output lists for JPEG and YUV_420_888. Each size has pixel `width`, `height`, `minFrameNs` and `stallNs`. |
| `inputs[]` | `id`, `name`, `sources` mask and `keyCharacterMap` keyboard type. |
| `features` | Package manager feature names mapped to version numbers. An unnamed GLES requirement uses `reqGlEsVersion` with a version string. |
| `memory` | `classMiB`, `largeClassMiB` and Boolean `lowRam`. |
| `storage.data`, `storage.shared` | `totalBytes`, `freeBytes` and `availableBytes` for apps. Both paths can share a filesystem. |

## Build and test

On x86-64 Linux, use the [repacker prerequisites](../../Android/Image/remix/README.md#build-on-linux)
and a private work directory outside the checkout.

```sh
python3 -B -m unittest discover -s Tests/Probe -v
python3 -B Android/Image/remix/check_guest.py "$work" --probe
```

The second command builds the guest and probe with the same pinned tools.
The NDK library reads Vulkan device data and the two optional system properties.
The host test checks JSON serialization, failed queries and Vulkan device data.
The temporary directory holds the unsigned guest and the disposable signing key.
Only `$work/EmulatteProbe.apk` and the input cache survive.
