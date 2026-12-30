# Android compatibility corpus

This directory holds a pinned set of 125 open-source Android apps and games (6.20 GiB total across all packages and expansion files) for repeatable compatibility and performance checks on Emulatte. Each entry in [apps.json](apps.json) pins one release URL, its exact byte size, SHA-256 digest, package metadata, native ABI status, detected engine and graphics API, APK-declared requirements, a short smoke test, and first-minute playtest steps for games.

Emulatte runs one ARM64 AOSP 17 guest without Google services. Every entry ships either `arm64-v8a` native libraries or pure Java and Kotlin bytecode. No 32-bit-only native packages are included.

## Licence position

This corpus records where to fetch each package and its SHA-256 hash. Emulatte never redistributes binary packages. Every app's source code is open source under the SPDX licence recorded in its `license` field in [apps.json](apps.json), while bundled assets or third-party runtimes (such as artwork, audio, fonts, or the Unity, Unreal Engine, and GameMaker runtimes) can carry separate terms recorded in `asset_or_runtime_terms`.

URLs point only to each project's own GitHub releases, official download server, or F-Droid. Nothing comes from Google Play, APK mirror sites, or third-party repackagers. Binary packages stay out of this repository; `fetch.py` downloads them on demand into a cache directory you provide outside the checkout.

## Fetch packages and run tests

Use `fetch.py` with Python 3.9 or later to download a subset into an external cache folder. The script verifies byte size and SHA-256 on every package and any companion `.obb` expansion file declared under `obb`, resumes partial downloads, refuses to write inside the repository, refuses missing or mismatched files, and never executes downloaded files.

```sh
python3 Tests/Compatibility/fetch.py --list
python3 Tests/Compatibility/fetch.py --cache-dir /tmp/emulatte-apks --apps markor,cromite,supertuxkart
python3 Tests/Compatibility/fetch.py --cache-dir /tmp/emulatte-apks --exercise vulkan
python3 Tests/Compatibility/fetch.py --cache-dir /tmp/emulatte-apks --all
```

Run the manifest, fetcher, predictor and simulator tests offline.

```sh
python3 -B -m unittest discover -s Tests/Compatibility
```

## Predict compatibility from a probe report

Collect a report from a running guest with the [Android capability probe](../Probe/README.md).
The predictor accepts schemas 1 and 2. Run it before downloading or installing the full set.
Schema 1 leaves library requirements unknown. Schema 2 checks `sharedLibraries` and
`nativeLibraries`. If the probe could not read a library list in full, an unlisted
library stays unknown.

For schema 2, a Vulkan compute requirement needs variable pointers, at least
16 storage buffer descriptors per stage and a compute queue on one device.
For an app requiring Vulkan 1.1 or later, the predictor checks sampler YCbCr conversion
and the Android hardware buffer extension. The probe does not test external
sync handles.

```sh
python3 -B Tests/Compatibility/predict.py report.json
python3 -B Tests/Compatibility/predict.py report.json --json
python3 -B Tests/Compatibility/predict.py report.json --exercise vulkan
```

The predictor compares each APK's manifest with the probe report. It prints
one line per app and groups the results by the first reason for each verdict.
It exits 0 on valid input.

| JSON status | Meaning for a sideloaded APK |
| --- | --- |
| `expected_to_fail` | The guest lacks a matching ABI or a required shared or native library, the app needs a newer SDK, or its target API is too old for this image. |
| `may_not_work` | The guest misses a declared feature, OpenGL ES version, texture format, screen size or maximum SDK constraint. These declarations are store filters. Android allows sideloading despite a mismatch. |
| `unknown` | The report lacks evidence needed to decide. |
| `expected_to_run` | The checks found no unmet requirement. Run the app to confirm. |

An installation blocker takes priority over a store filter, then missing
evidence. JSON keeps every finding in `reasons`. A `may_not_work` entry includes
a `note` about sideloading. The `summary` includes the new count and reason group.

For example, Azahar declares OpenGL ES 3.2 and the Android Extension Pack.
A guest reporting OpenGL ES 3.1 without that pack gets a "may not work"
warning. Only a device run can establish which graphics path the app uses.
If the OpenGL ES 2 driver query fails, the predictor can use the version
from an ES 3 context. If neither query returns a version, a failed ES 2
query leaves support unknown even when Android advertises ES 2.

The predictor applies the same rules to every app, including entries marked
`expected_failure` in [apps.json](apps.json).

`inspect_apk.py` follows [Android 17's filename rules](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/libs/androidfw/ApkParsing.cpp#36).
Tools such as `lib/x86/ffmpeg` count toward the ABI check alongside `.so` files.
For APKS and XAPK, the inspector reads each selected APK's manifest to find the
base, even when a configuration split is named `base.apk`. It uses the XAPK
file list when present. For split bundles, it leaves out standalone, universal
and instant alternatives. If several base APKs remain, select one variant first.
[Android checks only the APKs sent for installation](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/core/java/com/android/internal/content/NativeLibraryHelper.java#234).
The predictor combines the ABIs of the selected APKs. To check one device's
language, density and ABI selection, inspect a bundle containing just those APKs.

## Install checks on 28 December 2026

We checked ten signed APKs without executable code on the Android 17
development image (API 37, build `CP4A.261205.010`). Android accepted
targets 24, 25 and 26. It refused target 23 on a fresh install and on
an update, leaving the installed version in place. The Mac inspector
and the SDK check in the predictor agreed with all ten results.

The [package manager in this build](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/services/core/java/com/android/server/pm/InstallPackageHelper.java#1877)
checks the target separately from the minimum Android version. If the
base APK omits its target, Android uses the minimum from that APK.
We saw a target of 1 for an empty `<uses-sdk>` and 0 when the element
was absent. Android refused both.

`inspect_apk.py` preserves the declared `target_sdk` and reports
`effective_target_sdk` separately. A missing target in a saved record
alone tells us too little to apply the default. The predictor reports
that check as unknown. Other images can apply a different policy.

## Launch checks on 27 December 2026

We ran all 125 pinned packages on a disposable Android 17 development
guest with six virtual CPUs and 4 GiB of memory on an M3 Pro Mac. The lab
used Android's package installer through adb. All packages installed,
accepted a launch request and were removed. The runner watched each launch
for 20 seconds and left permission prompts unanswered.

In 124 launches the runner saw content for at least 150 ms. The median
time to that first picture was 286 ms. A splash screen or permission
prompt can count. The test did not try the controls or check sound.

- **Dolphin Emulator 2603a** crashed before drawing on both attempts.
  Both Android crash events reported a `NullPointerException` when
  [startup](https://github.com/dolphin-emu/dolphin/blob/2603a/Source/Android/app/src/main/java/org/dolphinemu/dolphinemu/DolphinApplication.kt#L23-L25)
  cast a null value to `UsbManager`. The APK declares no USB requirement.
  Check `usbManagerAvailable` in a new [probe report](../Probe/README.md)
  when testing another image. Keep the crash record alongside the manifest
  prediction and the blank screen result.
- **Krita** drew an early picture but was blank at 20 seconds. In two
  60-second runs at different sizes, the final stretch of visible content
  started after 43 and 52 seconds. Check `visible_since_ms` before treating
  the first picture as a measure of readiness.

## Run against Android

Use a disposable guest. Installation can replace an existing app. Uninstalling
it deletes its data. Start `avo-vmm-dev` for a development image or use the
[test starter](../Acceptance/README.md#use-an-engine-without-named-sockets)
for a release image. Connect a development build of Emulatte with
[Running engine](../../Docs/FirstRun.md#running-engine). Unlock Android,
disable automatic pause and close app windows. Leave Android System open
for prompts on display 0. Keep the app ports free for the runner.

Set `RUNTIME` to the running engine's private socket folder. It contains
`control.sock` and `vsock.sock`. Use the **Socket folder** selected above.
A release engine managed by Emulatte has neither socket, even if
`Session.json` lists a runtime folder. macOS allows 103 bytes per socket path.

Set `CACHE` and `OUT` to private directories outside the checkout.
Logs and any screenshots saved by older versions can contain personal data.
On a development image with adb enabled, set `SERIAL` to the entry for
this same guest in `adb devices`. On a release image omit `--adb "$SERIAL"`
from both commands below.

### Try five apps

Run these commands at the repository root. The set includes a split install.

```sh
APPS=markor,sgtpuzzles,binary-eye,fossify-calculator,app-manager
python3 -B Tests/Compatibility/fetch.py --cache-dir "$CACHE" --apps "$APPS"
python3 -B Tests/Compatibility/run.py --runtime "$RUNTIME" --cache-dir "$CACHE" \
  --output "$OUT" --apps "$APPS" --adb "$SERIAL"
```

Confirm each install in Android System. Android 17 may also ask you to allow
the source for that session. The runner waits for your answer with no deadline.
Ctrl-C closes pending install connections before waiting for workers to exit.
Android can still finish an install you already confirmed. Check the disposable
guest for leftover apps before restarting an interrupted run.
It checks each cached file's size and SHA-256 before sending it, including any companion `.obb` expansion file. For App Manager it sends the base, ARM64, language and density APKs in one guest request. For apps with a companion `.obb` (such as `ue-pong`), it installs the APK first, checks free space via `obb.list`, and streams the `.obb` with `obb.import`.

To continue with the full set, use the same output folder.

```sh
python3 -B Tests/Compatibility/fetch.py --cache-dir "$CACHE" --all
python3 -B Tests/Compatibility/run.py --runtime "$RUNTIME" --cache-dir "$CACHE" \
  --output "$OUT" --all --adb "$SERIAL"
```

The runner saves each completed app. A repeat skips every recorded ID,
including failures. After checking for free ports, `--redo` removes the selected
records before testing those apps again. It leaves any existing screenshot
files untouched. If interrupted, repeat the selection without `--redo` to
finish the missing rows.
Resume checks the package, version and pinned SHA-256 for each selected record.
Use a fresh output folder for another build or guest, or if an older report
lacks the hash and you want to keep it.

Without adb, omit `--adb "$SERIAL"`. The runner cannot identify the
foreground app and only unplugs its display. The app stays installed and may keep running. With adb, the runner
reads the resumed activity on that display, collects crash and ANR events,
force-stops the package and uninstalls it after a confirmed install.

### Display and timing settings

- `--parallel` defaults to 1 so only one app needs confirmation at a time.
  Use `--parallel N` for up to N pending apps on separate free displays.
  The engine has 15 app ports, numbered 1 to 15. The run stops before
  installing if it cannot fit the requested workers.
- `--size 720x1280 --hz 60` sets the default dimensions and rate. The runner
  orders the sides to match each app's `landscape_only` or `portrait_only`
  tag in `apps.json`. For example, SuperTuxKart gets 1280 by 720. Apps with
  neither tag keep the requested shape. The engine accepts 64 to 8192 pixels per side
  and 24 to 240 Hz.
- `--timeout 10` gives each socket operation, display lookup loop and adb
  command 10 seconds to respond. The install reply is exempt. The runner
  checks for display changes every 150 ms, as the Mac window does.
- `--observe 20` watches frames for 20 seconds from the launch request.
  The final 2 seconds distinguish ongoing changes from startup. Allow at
  least 2 seconds. For a slow first launch, try `--observe 60` in a new
  output folder. Use `--redo` to replace selected rows in an existing report.
  Changing the duration alone leaves recorded apps untouched.
  Each timestamp belongs to the frame event received by the Mac. If the
  three-slot ring has already reused its slot, the runner skips that event.
  A slow reader can miss the first change.

### Read the reports

Open `results.md` for totals and a table sorted by outcome and app ID.
The runner measures frame changes in memory. Android cannot guarantee
redaction on these displays, so the runner saves no screenshots. Only
records from older runs can link to a PNG.

A stable nonblank app with a resumed activity on its display is
`healthy_stable`. It can be waiting at a menu or a first-run dialog.
A resumed Android permission activity gives
`permission_prompt` when its caller or task ties it to the tested app on
that display. For older apps, Android can ask about notifications on the
app's behalf. The runner checks that the system opened that dialog and
that the app is directly underneath it in the same task.
The runner never answers it. The current manifest has no
permission response instructions. Other dialogs and responsiveness still
need a person. Without foreground evidence, the runner reports a stable
picture as `stable`.

If the engine reports `frames-off` after a readable frame and the display
stays disconnected, the runner reports `observation_failed`. A frame that
disappears before it meets the visibility interval earns no draw time.
Check `errors` for the cause of a failed stage.
When an exception has no message, the runner records its type, such as
`ConnectionResetError` or `TimeoutError`.

The runner checks for crashes and ANRs in the package and its subprocesses
since installation began. A match gives `crash_or_anr` in place of `healthy_stable`,
`permission_prompt`, `stable` or `changing`. The `frames` field keeps the
original observation. A changing splash can still hide a failed startup.
The table counts matching events for every outcome, including blank frames.
A dash means the log was unavailable. Zero means the runner found no matches.
Use `--redo` to replace old records.

The runners share the [launch measurement rules](../Acceptance/README.md#launch-measurements).
Prefer `draw_ms`. Android reports when the activity drew. The fallback uses
150 ms of visible content. It ignores edge bars and requires two pairs of
touching pixels at least 24 levels apart in one RGB channel. A single bright
or dark pixel cannot establish a draw.
A splash can earn a draw time before the screen goes blank. Compare
`visible_since_ms` with `frame_draw_ms` to see when sustained content
returned. Either picture can be a loading screen. Check interaction separately.

`results.json` has `schema_version` 1 and a `results` array sorted by ID.
Each object contains the fields below. A JSON null or a dash in the table
means the measurement was unavailable or the step did not run.

| Fields | Meaning |
| --- | --- |
| `id`, `package`, `version` | Manifest ID, Android package and pinned version strings. |
| `sha256` | Expected SHA-256 of the pinned download. A cache failure can mean the file did not match. |
| `size` | Actual ordered width and height in pixels. |
| `observe_s` | Requested observation time in seconds. Older reports omit this field. |
| `port`, `display`, `activity` | Engine port number, Android display ID and launcher activity. The runner picks the pinned activity or the only launcher listed for the package. |
| `install`, `launch` | Boolean results of the guest requests. Launch success means Android accepted the request. |
| `install_ms`, `launch_ms` | Elapsed milliseconds for each operation. Install includes archive preparation and confirmation. Launch starts after the connection handshake, just before sending the request. |
| `first_rgb_change_ms` | First raw RGB change after launch. It can be a transition. |
| `first_change_ms` | First sustained content change. This equals `frame_draw_ms`. When resuming old reports the runner moves the previous raw value to `first_rgb_change_ms`. |
| `frame_draw_ms`, `displayed_ms`, `draw_ms` | Sustained picture estimate, Android duration from the package's `Displayed` log, and the preferred duration. A transition alone produces no frame estimate. |
| `visible_since_ms` | Time from launch to the start of the last continuous stretch of visible content still on screen at the end. Blank, unreadable and retired frames break that stretch. Null if the last picture fails the 150 ms check. Older reports omit this field. |
| `foreground`, `permission_prompt` | Whether the package or its permission prompt is foreground on the requested display, and whether that was a prompt. Missing or unreadable activity details leave both unknown. |
| `frames` | `blank` for one solid colour, `transition` for no sustained content, `changing` for content that changes in the final window, otherwise `stable`. |
| `png` | `null` for new runs. Older records can contain a relative path such as `frames/<id>.png`. |
| `logcat` | Array of `am_crash` and `am_anr` event lines for the package and its subprocesses since install began. An empty array means no matches in the available log. |
| `closed` | Whether the engine accepted unplugging the display and Android stopped listing it. If the attach reply was lost, the runner sends the unplug request on a fresh connection. |
| `removal` | `not_attempted` without a confirmed install, `left_installed` without adb, `removed` on success or `failed` if removal could not be confirmed. |
| `errors` | Array of error strings, including failed diagnostics and cleanup. |
| `outcome` | `cache_failed`, `install_failed`, `launch_failed` or `observation_failed` for a failed stage. Otherwise `not_foreground` if confirmed, `permission_prompt`, `healthy_stable`, the frame classification or `no_frame` if none was readable. See above for when `crash_or_anr` takes precedence. |

A completed run exits successfully even when individual apps fail. Check
the records for those failures. A setup or report error stops the run.

## Coverage by engine

`inspect_apk.py` detects each app's engine, engine version (when present in binaries or metadata), and graphics API (`opengl_es`, `vulkan`, `both`, or `none`) from native libraries, asset layouts, and manifest components. Print the current engine counts and uncovered target engines from [apps.json](apps.json):

```sh
python3 -B Tests/Compatibility/inspect_apk.py --engines
python3 -B Tests/Compatibility/inspect_apk.py --engines --json
```

| Engine | Apps |
| --- | --- |
| `android-sdk` | 73 |
| `sdl` | 8 |
| `flutter` | 5 |
| `godot` | 5 |
| `libgdx` | 4 |
| `qt` | 4 |
| `react-native` | 4 |
| `dotnet` | 3 |
| `love` | 3 |
| `unity` | 3 |
| `ebitengine` | 2 |
| `gecko` | 2 |
| `allegro` | 1 |
| `android-ndk` | 1 |
| `arc` | 1 |
| `chromium` | 1 |
| `cocos` | 1 |
| `gamemaker` | 1 |
| `libretro` | 1 |
| `renpy` | 1 |
| `unreal` | 1 |

Of the 14 target engines (`unity`, `unreal`, `godot`, `cocos`, `libgdx`, `sdl`, `flutter`, `react-native`, `dotnet`, `qt`, `defold`, `gamemaker`, `renpy`, `love`), 13 are covered:

- Uncovered target engine (0 apps): `defold` (no open-source `arm64-v8a` Android APK release found upstream).
- Target engines with fewer than 3 apps: `unreal` (1), `cocos` (1, Axmol fork), `gamemaker` (1), `renpy` (1).

`ue-pong` also pins a verified 89 MB companion `.obb` expansion (`main.9.br.com.nfsindustries.Pong.obb`), which `fetch.py` downloads and verifies alongside the APK and `run.py` installs via `obb.list` and `obb.import`. No open-source upstream project was found publishing an `arm64-v8a` `.xapk` bundle; `inspect_apk.py` supports inspecting `.xapk` archives when one is added.

## Inspector safety bounds

`inspect_apk.py` reads untrusted archives strictly in memory (never extracting files to disk) and rejects hostile inputs before allocating unbounded memory. Path traversal (`..`), absolute paths, drive prefixes, backslashes, and control characters in archive member names are rejected in both outer and nested archives. So are repeated names and any compression except stored and DEFLATE, because `zipfile` does not bound what one bzip2 or LZMA read returns. A damaged package raises `ValueError`.

| Bound | Limit | Purpose |
| --- | --- | --- |
| `MAX_ARCHIVE_ENTRIES` | 65,536 | Maximum ZIP entries in one outer or nested archive |
| `MAX_TOTAL_ARCHIVE_ENTRIES` | 65,536 | Shared cap on total entries across the outer archive and all nested split APKs |
| `MAX_CENTRAL_DIRECTORY_BYTES` | 16 MiB | Largest single read `zipfile` may make, which bounds the ZIP central directory |
| `MAX_NESTED_APKS` | 32 | Maximum nested `.apk` splits inside one `.apks` or `.xapk` |
| `MAX_NESTED_DEPTH` | 1 | Nested `.apks`/`.xapk` bundles or manifest-less archive wrappers are rejected; `.apk` assets inside a valid APK are not opened |
| `MAX_DECLARED_ENTRY_BYTES` | 4 GiB | Maximum declared uncompressed size for any archive entry |
| `MAX_MANIFEST_BYTES` | 16 MiB | Maximum size of `AndroidManifest.xml` |
| `MAX_META_JSON_BYTES` | 4 MiB | Maximum size of XAPK `manifest.json` |
| `MAX_MEMBER_BYTES` | 256 MiB | Maximum size of a single inspected binary or asset member |
| `MAX_NESTED_APK_BYTES` | 512 MiB | Maximum size of a single nested split `.apk` |
| `MAX_TOTAL_READ_BYTES` | 512 MiB | Shared cap on all decompressed bytes read from one package |
| `MAX_COMPRESSION_RATIO` | 100:1 | Zip-bomb limit applied once a member decompresses past 1 MiB (`COMPRESSION_RATIO_MIN_BYTES`) |
| `MAX_AXML_STRINGS` | 65,536 | Maximum string pool entries in binary XML |
| `MAX_AXML_STRING_BYTES` | 32 MiB | Maximum string pool bytes decoded in one binary XML document |
| `MAX_CLASS_NAME_CHARS` | 4,096 | Maximum package plus component name |
| `MAX_AXML_CHUNKS` | 200,000 | Maximum chunks parsed in binary XML |
| `MAX_AXML_DEPTH` | 128 | Maximum element nesting depth in binary XML |
| `MAX_ELF_SECTIONS` | 4,096 | Maximum ELF64 section headers |
| `MAX_ELF_DYNAMIC_ENTRIES` / `MAX_ELF_DYNAMIC_BYTES` | 4,096 / 64 KiB | Maximum entries and size of the one `SHT_DYNAMIC` section; a second section is rejected |
| `MAX_ELF_STRTAB_BYTES` | 16 MiB | Maximum referenced ELF `.dynstr` table size |
| `MAX_ELF_SONAME_BYTES` | 512 bytes | Maximum length of one `DT_NEEDED` soname string |

## Missing Google services checks

Fourteen entries are official open-source builds whose bytecode references Google Play Services or Firebase Cloud Messaging (`GoogleApiAvailability`, `FusedLocationProviderClient`, or `FirebaseMessaging`). They test how Emulatte's AOSP guest handles apps that probe for missing GMS:

- `organic-maps` (Organic Maps): Contains GoogleApiAvailability and FusedLocationProviderClient; falls back to Android LocationManager when GMS is absent.
- `gpstest` (GPSTest): Google flavor checks GoogleApiAvailability for FusedLocationProvider; reports missing GMS and still reads Android GNSS APIs.
- `ntfy` (ntfy): Play flavor checks FirebaseMessaging and GoogleApiAvailability; falls back to WebSocket Instant Delivery when GMS is absent.
- `home-assistant` (Home Assistant): Full flavor checks FirebaseMessaging and GoogleApiAvailability for push notifications; remains usable over local WebSocket without GMS.
- `element` (Element): GPlay flavor includes FirebaseMessaging; detects missing GMS and falls back to background sync.
- `vita3k` (Vita3K): Contains GoogleApiAvailability classes; runs setup and Vulkan renderer without GMS.
- `comaps` (CoMaps): Contains GoogleApiAvailability and FusedLocationProviderClient; falls back to Android LocationManager when GMS is absent.
- `iceraven` (Iceraven): Contains GoogleApiAvailability classes; renders pages via GeckoView without GMS.
- `ue-pong` (Simple Pong (UE4)): Contains GoogleApiAvailability from UE4 Play Games support; launches Pong gameplay without GMS.
- `wuxian` (WuXian): Contains GoogleApiAvailability from Ren'Py Android packaging; runs visual novel offline without GMS.
- `open-habit-tracker` (Open Habit Tracker): Contains GoogleApiAvailability from AndroidX/MAUI packaging; tracks habits offline without GMS.
- `keepass2android` (Keepass2Android): Contains GoogleApiAvailability for optional cloud storage plugins; creates and opens local KDBX vaults without GMS.
- `bluesky` (Bluesky): Contains GoogleApiAvailability and FirebaseMessaging for push notifications; renders onboarding and public feeds without GMS.
- `rocketchat` (Rocket.Chat): Contains GoogleApiAvailability and FirebaseMessaging for push notifications; opens workspace connection flow without GMS.

## Add an app

1. Pick a release published directly by the upstream project (GitHub, GitLab, project website, or F-Droid) under a permissive or copyleft open-source licence.
2. Download the APK, APKS, or XAPK outside this repository and run `python3 -B Tests/Compatibility/inspect_apk.py <file>` to verify that any `lib/` directory includes `arm64-v8a` (or that the package has no native libraries) and extract its manifest metadata.
3. Record the verified fields from `inspect_apk.py`, the UTC verification date, and 1 or 2 concrete smoke-test checks in [apps.json](apps.json), and update the count, total size, and tables in this README.
4. Run `python3 -B -m unittest discover -s Tests/Compatibility` to verify the schema, README counts, and coverage checks pass.

## Corpus entries

### Graphics, 3D games, and emulators

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `supertuxkart` | SuperTuxKart | `org.supertuxkart.stk` | `1.5` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, sensors_tilt, landscape_only, large_assets, audio_output, gamepad |
| `luanti` | Luanti | `net.minetest.minetest` | `5.18.1` | LGPL-2.1-or-later | arm64-v8a / apk | opengl_es, heavy_3d_game, landscape_only, network_access, hardware_keyboard |
| `jslide2` | jSlide2 | `fdr.ioi.jslide2` | `1.0.11000_FDroid` | GPL-3.0-or-later | arm64-v8a / apk | vulkan, opengl_es, heavy_3d_game, landscape_only, audio_output |
| `ppsspp` | PPSSPP | `org.ppsspp.ppsspp` | `v2.0.2` | GPL-2.0-or-later | arm64-v8a / apk | vulkan, opengl_es, emulator_jit, audio_output, saf_file_picker, gamepad |
| `flycast` | Flycast | `com.flycast.emulator` | `v2.7-1-g44e4c7b50` | GPL-2.0-or-later | arm64-v8a / apk | vulkan, opengl_es, emulator_jit, audio_output, landscape_only, gamepad |
| `dolphin` | Dolphin Emulator | `org.dolphinemu.dolphinemu` | `2603a` | GPL-2.0-or-later | arm64-v8a / apk | vulkan, opengl_es, emulator_jit, audio_output, saf_file_picker, gamepad |
| `vita3k` | Vita3K | `org.vita3k.emulator` | `0.2.0-12` | GPL-2.0-or-later | arm64-v8a / apk | vulkan, emulator_jit, audio_output, saf_file_picker, gms_check, gamepad |
| `azahar` | Azahar | `org.azahar_emu.azahar` | `2127.1.1-vanilla` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, vulkan, emulator_jit, gamepad, audio_output, saf_file_picker |
| `melonds` | melonDS | `me.magnum.melonds` | `2.0.1 GH` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, emulator_jit, audio_output, saf_file_picker, notifications, gamepad |
| `lemuroid` | Lemuroid | `com.swordfish.lemuroid` | `1.17.0` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, emulator_jit, audio_output, saf_file_picker, notifications, gamepad |
| `eightbitwonders` | 8-Bit Wonders | `de.rainerhock.eightbitwonders` | `0.8.11` | GPL-2.0-or-later | arm64-v8a / apk | opengl_es, emulator_jit, audio_output, notifications, gamepad, hardware_keyboard |
| `voxel-game` | Voxel Game | `com.SV.VoxelGame` | `1.1.2` | MIT | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, landscape_only, gamepad, hardware_keyboard |
| `run01` | Run01 | `com.lcscout.Run01` | `1.0.0-beta` | GPL-3.0-only | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, landscape_only, large_assets, audio_output |
| `burrowbay` | Burrowbay | `com.lotnine.burrowbay` | `1.1` | MIT | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, landscape_only, large_assets, audio_output |
| `ue-pong` | Simple Pong (UE4) | `br.com.nfsindustries.Pong` | `1.6` | BSD-3-Clause | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, landscape_only, large_assets, gms_check |
| `ied` | IED (3D Minesweeper) | `at.krixec.ied` | `Ad Nauseam +2` | MIT | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, portrait_only, large_assets |
| `3d-militia` | 3D Militia | `com.ironmilitia.game` | `0.2.0` | MIT | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, landscape_only, large_assets, audio_output, network_access |
| `open-golf` | Open Golf | `me.mgerdes.open_golf` | `1.0` | MIT | arm64-v8a / apk | opengl_es, heavy_3d_game, portrait_only, large_assets, audio_output |
| `krita` | Krita | `org.krita` | `5.3.5` | GPL-3.0-only | arm64-v8a / apk | opengl_es, vulkan, large_assets, saf_file_picker, tablet_layout, hardware_keyboard |

### 2D games

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `shattered-pixel-dungeon` | Shattered Pixel Dungeon | `com.shatteredpixel.shatteredpixeldungeon` | `4.0.4` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, audio_output |
| `mindustry` | Mindustry | `io.anuke.mindustry` | `8-fdroid-160.8` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, large_assets, network_access, audio_output |
| `unciv` | Unciv | `com.unciv.app` | `5.0.9` | MPL-2.0 | arm64-v8a / apk | opengl_es, 2d_game, network_access |
| `supertux` | SuperTux | `org.supertux.supertux2` | `0.7.0` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, landscape_only, large_assets, audio_output, gamepad |
| `anuto-td` | Anuto TD | `ch.logixisland.anuto` | `0.13` | GPL-2.0-only | none / apk | 2d_game, portrait_only |
| `sgtpuzzles` | Simon Tatham's Puzzles | `name.boyle.chris.sgtpuzzles` | `2025-09-12-1919-23762278` | MIT | arm64-v8a / apk | 2d_game |
| `collective-club-maze` | Collective Club Maze | `com.qwde.ccm` | `first` | GPL-3.0-or-later | arm64-v8a / apk | vulkan, opengl_es, 2d_game, portrait_only, large_assets |
| `ball2box` | Ball2Box | `com.simondalvai.ball2box` | `4.1.9` | AGPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, portrait_only, audio_output |
| `pixel-wheels` | Pixel Wheels | `com.agateau.tinywheels.android` | `1.0.1` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, landscape_only, audio_output, gamepad |
| `destination-sol` | Destination Sol | `com.miloshpetrov.sol2.android` | `2.1.0` | Apache-2.0 | arm64-v8a / apk | opengl_es, 2d_game, landscape_only, large_assets, audio_output |
| `open-surge` | Open Surge | `org.opensurge2d.surgeengine` | `6.1.3.0-fdroid` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, landscape_only, large_assets, audio_output, gamepad |
| `wesnoth` | The Battle for Wesnoth | `org.wesnoth.Wesnoth` | `1.19.29` | GPL-2.0-or-later | arm64-v8a / apk | opengl_es, vulkan, 2d_game, landscape_only, large_assets, audio_output |
| `openttd` | OpenTTD | `org.openttd.fdroid` | `14.1.rev128` | LGPL-2.1-or-later | arm64-v8a / apk | opengl_es, 2d_game, large_assets, audio_output, network_access, hardware_keyboard |
| `dcss` | Dungeon Crawl Stone Soup | `org.develz.crawl` | `0.35.0-2-g68a83ab4c3` | GPL-2.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, large_assets, hardware_keyboard |
| `privacy-friendly-2048` | 2048 (Privacy Friendly) | `org.secuso.privacyfriendly2048` | `1.4.2` | GPL-3.0-or-later | none / apk | 2d_game |
| `vector-pinball` | Vector Pinball | `com.dozingcatsoftware.bouncy` | `1.16.0` | GPL-3.0-only | arm64-v8a / apk | opengl_es, 2d_game, portrait_only, audio_output, gamepad |
| `jetbrawl` | JetBrawl | `com.nikhilbhatt.jetbrawl` | `1.0` | MIT | arm64-v8a / apk | opengl_es, 2d_game, landscape_only, audio_output, network_access |
| `legendary-chess` | Legendary Chess | `ir.ahmadrezadl.legendarychess` | `1.3.1` | MIT | arm64-v8a / apk | opengl_es, 2d_game, audio_output |
| `wuxian` | WuXian | `com.sukakanger.wuxian` | `1.28.21` | MIT | arm64-v8a / apk | opengl_es, vulkan, 2d_game, landscape_only, large_assets, audio_output, gms_check |
| `cat-a-shooter` | Cat a shooter | `org.xolatgames.catashoot` | `1.0.0` | Apache-2.0 | arm64-v8a / apk | opengl_es, vulkan, 2d_game, portrait_only, audio_output |
| `aaaaxy` | AAAAXY | `io.github.divverent.aaaaxy` | `1.8.34+20261016.4235.88c7a979` | Apache-2.0 | arm64-v8a / apk | opengl_es, 2d_game, landscape_only, audio_output, gamepad, hardware_keyboard |
| `osu-lazer` | osu! (lazer) | `sh.ppy.osulazer` | `2026.1223.1-lazer` | MIT | arm64-v8a / apk | opengl_es, vulkan, 2d_game, large_assets, audio_output, low_latency_audio, network_access |
| `gcompris` | GCompris | `net.gcompris.full` | `26.2` | AGPL-3.0-only | arm64-v8a / apk | opengl_es, vulkan, 2d_game, large_assets, audio_output, tablet_layout |
| `lichess` | Lichess | `org.lichess.mobileV2` | `0.32.4` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, vulkan, 2d_game, large_assets, network_access, notifications, tablet_layout |
| `cards-with-cats` | Cards with Cats | `com.dozingcatsoftware.cardswithcats` | `1.7.0` | GPL-3.0-only | arm64-v8a / apk | opengl_es, vulkan, 2d_game, portrait_only, large_assets |
| `sanmill` | Mill (Sanmill) | `com.calcitem.sanmill` | `7.4.6` | AGPL-3.0-or-later | arm64-v8a / apk | opengl_es, vulkan, 2d_game, audio_output |
| `endless-sky` | Endless Sky | `com.github.thewierdnut.endless_mobile` | `0.11.4-64` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, vulkan, 2d_game, landscape_only, large_assets, audio_output, hardware_keyboard |

### Video, audio, low-latency audio, and microphone

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `mpv-android` | mpv-android | `is.xyz.mpv` | `2026-09-17-release` | MIT | arm64-v8a / apk | video_decode, audio_output, saf_file_picker |
| `vlc` | VLC for Android | `org.videolan.vlc` | `3.7.2` | GPL-3.0-or-later | arm64-v8a / apk | video_decode, audio_output, background_service, notifications, saf_file_picker, tablet_layout |
| `newpipe` | NewPipe | `org.schabi.newpipe` | `0.29.3` | GPL-3.0-or-later | arm64-v8a / apk | video_decode, audio_output, network_access, background_service, notifications |
| `antennapod` | AntennaPod | `de.danoeh.antennapod` | `3.13.0` | GPL-3.0-only | arm64-v8a / apk | audio_output, background_service, notifications, network_access |
| `accordion` | Accordion | `org.billthefarmer.accordion` | `1.22` | GPL-3.0-or-later | arm64-v8a / apk | low_latency_audio, audio_output, portrait_only |
| `siggen` | Signal Generator | `org.billthefarmer.siggen` | `1.37` | GPL-3.0-or-later | none / apk | low_latency_audio, audio_output, landscape_only |
| `tuner` | Tuner | `de.moekadu.tuner` | `10.1.0` | GPL-3.0-or-later | arm64-v8a / apk | microphone, low_latency_audio |
| `metronome` | Metronome | `de.moekadu.metronome` | `4.14.0` | GPL-3.0-or-later | none / apk | low_latency_audio, audio_output, notifications |
| `fossify-voice-recorder` | Fossify Voice Recorder | `org.fossify.voicerecorder` | `1.7.5` | GPL-3.0-only | arm64-v8a / apk | microphone, audio_output, notifications, saf_file_picker |
| `moonlight` | Moonlight | `com.limelight` | `12.2` | GPL-3.0-or-later | arm64-v8a / apk | video_decode, audio_output, network_access, gamepad, hardware_keyboard |
| `nova-video-player` | NOVA Video Player | `org.courville.nova` | `6.4.3` | Apache-2.0 | arm64-v8a / apk | video_decode, audio_output, multi_window, notifications, network_access, tablet_layout |
| `libretube` | LibreTube | `com.github.libretube` | `32.1` | GPL-3.0-or-later | none / apk | video_decode, audio_output, network_access, background_service, notifications |
| `phocid` | Phocid | `org.sunsetware.phocid` | `20261214` | GPL-3.0-or-later | arm64-v8a / apk | audio_output, background_service, notifications, multi_window |
| `phiola` | phiola | `com.github.stsaz.phiola` | `2.16` | BSD-2-Clause | arm64-v8a / apk | audio_output, microphone, notifications, saf_file_picker |
| `audio-recorder` | Audio Recorder | `com.dimowner.audiorecorder` | `2.6.0` | Apache-2.0 | arm64-v8a / apk | microphone, audio_output, background_service, notifications, portrait_only, share |
| `audiofilus` | Audiofilus | `io.github.juanvillacortac.audiofilus` | `0.26.1` | MIT | arm64-v8a / apk | opengl_es, audio_output, saf_file_picker |

### Camera and barcode scanning

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `open-camera` | Open Camera | `net.sourceforge.opencamera` | `1.57` | GPL-3.0-or-later | none / apk | camera, microphone, sensors_tilt, saf_file_picker |
| `grapheneos-camera` | GrapheneOS Camera | `app.grapheneos.camera` | `95` | MIT | arm64-v8a / apk | camera, microphone |
| `libre-camera` | Libre Camera | `com.iakmds.librecamera` | `2.0.2` | GPL-3.0-or-later | arm64-v8a / apk | camera, microphone, saf_file_picker |
| `binary-eye` | Binary Eye | `de.markusfisch.android.binaryeye` | `1.77.4` | MIT | arm64-v8a / apk | camera, saf_file_picker |
| `aegis` | Aegis Authenticator | `com.beemdevelopment.aegis` | `3.4.3` | GPL-3.0-only | arm64-v8a / apk | camera, saf_file_picker |
| `catima` | Catima | `me.hackerchick.catima` | `2.46.1` | GPL-3.0-or-later | arm64-v8a / apk | camera, saf_file_picker |

### Location and tilt sensors

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `organic-maps` | Organic Maps | `app.organicmaps.web` | `2026.12.23-1-Web` | Apache-2.0 | arm64-v8a / apk | opengl_es, vulkan, location, sensors_tilt, large_assets, network_access, gms_check |
| `comaps` | CoMaps | `app.comaps.fdroid` | `2026.11.07-16-FDroid` | Apache-2.0 | arm64-v8a / apk | opengl_es, vulkan, location, sensors_tilt, large_assets, network_access, gms_check |
| `osmand` | OsmAnd~ | `net.osmand.plus` | `5.4.11` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, location, background_service, notifications, large_assets, network_access |
| `gpstest` | GPSTest | `com.android.gpstest` | `3.11.0` | Apache-2.0 | none / apk | location, sensors_tilt, gms_check |
| `phyphox` | phyphox | `de.rwth_aachen.phyphox` | `1.3.0` | GPL-3.0-only | arm64-v8a / apk | sensors_tilt, microphone, location, network_access |
| `trail-sense` | Trail Sense | `com.kylecorry.trail_sense` | `8.3.1` | MIT | arm64-v8a / apk | sensors_tilt, location, camera, notifications, portrait_only |
| `aat` | AAT Another Activity Tracker | `ch.bailu.aat` | `v1.30.1` | GPL-3.0-or-later | none / apk | location, background_service, notifications, network_access |
| `qfield` | QField | `ch.opengis.qfield` | `4.4.2 - Euphrates` | GPL-2.0-or-later | arm64-v8a / apk | opengl_es, location, saf_file_picker, large_assets, network_access, tablet_layout |

### Rich text editors and non-Latin input

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `markor` | Markor | `net.gsantner.markor` | `2026.10.0` | Apache-2.0 | none / apk | rich_text_editor, saf_file_picker, multi_window, hardware_keyboard |
| `joplin` | Joplin | `net.cozic.joplin` | `3.7.14` | AGPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, webview, saf_file_picker, network_access, large_assets, hardware_keyboard, tablet_layout |
| `quillpad` | Quillpad | `io.github.quillpad` | `1.5.17` | GPL-3.0-only | arm64-v8a / apk | rich_text_editor, saf_file_picker |
| `emacs` | GNU Emacs | `org.gnu.emacs` | `31.1` | GPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, large_assets, multi_window, notifications, hardware_keyboard, non_latin_input |
| `squircle-ce` | Squircle CE | `com.blacksquircle.ui` | `2025.1.3` | Apache-2.0 | arm64-v8a / apk | rich_text_editor, saf_file_picker, multi_window, notifications, hardware_keyboard |
| `orgzly-revived` | Orgzly Revived | `com.orgzlyrevived` | `1.26.0` | GPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, saf_file_picker, notifications, multi_window, hardware_keyboard, tablet_layout |
| `ankidroid` | AnkiDroid | `com.ichi2.anki` | `2.25.3` | AGPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, webview, notifications, saf_file_picker, multi_window, hardware_keyboard, non_latin_input, tablet_layout |
| `trime` | Trime | `com.osfans.trime` | `3.3.13` | GPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, saf_file_picker, notifications, non_latin_input |
| `kakugo` | Kakugo | `org.kaqui` | `1.46.1` | GPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, non_latin_input |

### Full browsers and WebView apps

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `cromite` | Cromite | `org.cromite.cromite` | `153.0.8010.37` | GPL-3.0-only | arm64-v8a / apk | full_browser, network_access, multi_window, large_assets, tablet_layout |
| `fennec` | Fennec F-Droid | `org.mozilla.fennec_fdroid` | `162.0.1` | MPL-2.0 | arm64-v8a / apk | full_browser, network_access, multi_window, large_assets, tablet_layout |
| `iceraven` | Iceraven | `io.github.forkmaintainers.iceraven` | `iceraven-2.55.0` | MPL-2.0 | arm64-v8a / apk | full_browser, network_access, multi_window, large_assets, notifications, gms_check, tablet_layout |
| `privacy-browser` | Privacy Browser | `com.stoutner.privacybrowser.standard` | `3.20.1` | GPL-3.0-or-later | none / apk | webview, network_access, saf_file_picker |
| `einkbro` | EinkBro | `info.plateaukao.einkbro` | `16.7.1` | GPL-3.0-or-later | arm64-v8a / apk | webview, network_access, multi_window, saf_file_picker, hardware_keyboard, tablet_layout |
| `kiwix` | Kiwix | `org.kiwix.kiwixmobile.standalone` | `4.0.1` | GPL-3.0-or-later | arm64-v8a / apk | webview, saf_file_picker, network_access, documents |
| `wikipedia` | Wikipedia | `org.wikipedia` | `r/50625-r-2026-12-14` | Apache-2.0 | arm64-v8a / apk | webview, network_access, multi_window, large_assets |

### File pickers, documents, sharing, and split APKs

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `material-files` | Material Files | `me.zhanghai.android.files` | `1.7.5` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, multi_window, background_service, notifications, share |
| `keepassdx` | KeePassDX | `com.kunzisoft.keepass.libre` | `4.6.2` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, rich_text_editor |
| `amaze-file-manager` | Amaze File Manager | `com.amaze.filemanager` | `3.11.5` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, background_service, notifications, share |
| `amaze-file-utilities` | Amaze File Utilities | `com.amaze.fileutilities` | `1.94` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, background_service, notifications, portrait_only, share |
| `ghost-commander` | Ghost Commander | `com.ghostsq.commander` | `1.64.2b5` | GPL-3.0-only | none / apk | saf_file_picker, share, tablet_layout, multi_window |
| `teyin` | Teyin | `com.rama.teyin` | `2026.8` | GPL-3.0-or-later | none / apk | saf_file_picker, multi_window |
| `app-manager` | App Manager | `io.github.muntashirakon.AppManager` | `4.1.1` | GPL-3.0-or-later | arm64-v8a / apks | split_apk, saf_file_picker, multi_window |
| `mupdf-viewer` | MuPDF viewer | `com.artifex.mupdf.viewer.app` | `1.28.5a` | AGPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, multi_window, documents |
| `librera-reader` | Librera Reader | `com.foobnix.pro.pdf.reader` | `10.3.1-fdroid` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, multi_window, notifications, share, tablet_layout, documents |
| `koreader` | KOReader | `org.koreader.launcher` | `v2026.07.1` | AGPL-3.0-only | arm64-v8a / apk | documents, saf_file_picker, hardware_keyboard, tablet_layout, multi_window |
| `libreoffice-viewer` | LibreOffice Viewer | `org.documentfoundation.libreoffice` | `26.2.7.3` | MPL-2.0 | arm64-v8a / apk | saf_file_picker, large_assets, multi_window, tablet_layout, documents |
| `localsend` | LocalSend | `org.localsend.localsend_app` | `1.19.1` | Apache-2.0 | arm64-v8a / apk | network_access, saf_file_picker, notifications, multi_window, share |
| `keepass2android` | Keepass2Android | `keepass2android.keepass2android` | `1.16-r2` | GPL-3.0-only | arm64-v8a / apk | saf_file_picker, notifications, multi_window, gms_check |

### Notifications, background services, and polling

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `ntfy` | ntfy | `io.heckel.ntfy` | `1.26.0` | Apache-2.0 | arm64-v8a / apk | notifications, background_service, network_access, gms_check |
| `syncthing-fork` | Syncthing-Fork | `com.github.catfriend1.syncthingfork` | `2.2.1.0` | MPL-2.0 | arm64-v8a / apk | background_service, saf_file_picker, network_access, notifications |
| `feeder` | Feeder | `com.nononsenseapps.feeder` | `2.26.0` | GPL-3.0-only | arm64-v8a / apk | background_service, notifications, network_access, webview |
| `breezy-weather` | Breezy Weather | `org.breezyweather` | `6.2.3` | LGPL-3.0-only | arm64-v8a / apk | notifications, background_service, location, network_access |
| `thunderbird` | Thunderbird for Android | `net.thunderbird.android` | `26.1` | Apache-2.0 | arm64-v8a / apk | notifications, background_service, network_access, rich_text_editor, saf_file_picker |
| `kde-connect` | KDE Connect | `org.kde.kdeconnect_tp` | `1.37.6` | GPL-2.0-or-later | arm64-v8a / apk | background_service, network_access, notifications, saf_file_picker, share |
| `f-droid` | F-Droid | `org.fdroid.fdroid` | `2.0.3` | GPL-3.0-or-later | arm64-v8a / apk | network_access, background_service, notifications, tablet_layout |
| `fossify-clock` | Fossify Clock | `org.fossify.clock` | `1.6.0` | GPL-3.0-only | arm64-v8a / apk | notifications, background_service |
| `home-assistant` | Home Assistant | `io.homeassistant.companion.android` | `2026.12.4-full` | Apache-2.0 | arm64-v8a / apk | webview, notifications, background_service, network_access, gms_check |
| `element` | Element | `im.vector.app` | `1.6.68` | AGPL-3.0-only | arm64-v8a / apk | network_access, notifications, background_service, gms_check |
| `loop-habit-tracker` | Loop Habit Tracker | `org.isoron.uhabits` | `2.3.2` | GPL-3.0-only | none / apk | notifications, background_service, multi_window |
| `tasks-org` | Tasks.org | `org.tasks` | `15.14.2` | GPL-3.0-only | arm64-v8a / apk | notifications, background_service, share, tablet_layout, rich_text_editor, multi_window |
| `bluesky` | Bluesky | `xyz.blueskyweb.app` | `1.139.1` | MIT | arm64-v8a / apk | network_access, notifications, large_assets, share, gms_check |
| `rocketchat` | Rocket.Chat | `chat.rocket.android` | `4.79.0` | MIT | arm64-v8a / apk | opengl_es, network_access, notifications, large_assets, share, gms_check |

### Terminal and multi-window utilities

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `termux` | Termux | `com.termux` | `0.119.0-beta.3` | GPL-3.0-only | arm64-v8a / apk | terminal_emulator, multi_window, background_service, notifications, network_access, hardware_keyboard |
| `connectbot` | ConnectBot | `org.connectbot` | `v1.12.2` | Apache-2.0 | arm64-v8a / apk | terminal_emulator, network_access, background_service, notifications, multi_window, hardware_keyboard |
| `fossify-calculator` | Fossify Calculator | `org.fossify.math` | `1.4.0` | GPL-3.0-only | arm64-v8a / apk | multi_window |
| `mtg-counter` | MTG Counter | `org.shagu.mtgcounter` | `1.1` | MIT | arm64-v8a / apk | opengl_es, vulkan, landscape_only |
| `compy` | Compy | `com.example.loveputer.love` | `0.0.2.3` | GPL-3.0-only | arm64-v8a / apk | opengl_es, vulkan, landscape_only, hardware_keyboard |
| `open-habit-tracker` | Open Habit Tracker | `net.openhabittracker` | `1.2.7` | GPL-3.0-only | arm64-v8a / apk | multi_window, saf_file_picker, gms_check |
