# Android compatibility corpus

This directory holds a pinned set of 53 open-source Android apps and games for repeatable compatibility and performance checks on Emulatte. Each entry in [apps.json](apps.json) pins one release URL, its exact byte size, SHA-256 digest, package metadata, native ABI status, and a short smoke test.

Emulatte runs one ARM64 AOSP 17 guest without Google services. Every entry ships either `arm64-v8a` native libraries or pure Java and Kotlin bytecode. No 32-bit-only native packages are included.

## Licence position

Every package in this set is free and open-source software whose licence permits redistribution and automated download. URLs point only to each project's own GitHub releases, official download server, or F-Droid. Nothing comes from Google Play, APK mirror sites, or proprietary vendors.

Binary packages stay out of this repository. `fetch.py` downloads them on demand into a cache directory you provide outside the checkout.

## Fetch packages and run tests

Use `fetch.py` with Python 3.9 or later to download a subset into an external cache folder. The script verifies byte size and SHA-256 on every file, resumes partial downloads, refuses to write inside the repository, refuses mismatched hashes, and never executes downloaded files.

```sh
python3 Tests/Compatibility/fetch.py --list
python3 Tests/Compatibility/fetch.py --cache-dir /tmp/emulatte-apks --apps markor,cromite,supertuxkart
python3 Tests/Compatibility/fetch.py --cache-dir /tmp/emulatte-apks --exercise vulkan
python3 Tests/Compatibility/fetch.py --cache-dir /tmp/emulatte-apks --all
```

Run the manifest, fetcher and simulator tests offline.

```sh
python3 -B -m unittest discover -s Tests/Compatibility
```

## Run against Android

Use a disposable guest. Installation can replace an existing app. Uninstalling
it deletes its data. Start Emulatte as described in [First run](../../Docs/FirstRun.md).
Unlock Android, disable automatic pause and close app windows. Leave Android
System open for prompts on display 0. Do not open other app windows or run
another display manager during the test.

Set `RUNTIME` to the running engine's private socket folder. It contains
`control.sock` and `vsock.sock`. Use the **Socket folder** in attach mode.
For a managed session, use the folder in the `runtime` file URL in Emulatte's
`Session.json` under Application Support. The folder changes on restart.
Use the directory path, without the `file://` prefix. macOS allows 103 bytes
per socket path.

Set `CACHE` and `OUT` to private directories outside the checkout. Keep the
reports private. The pictures and logs can contain personal data. Set
`SERIAL` to the entry for this same disposable guest in `adb devices`.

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
It checks each cached file's size and SHA-256 before sending it. For App Manager
it sends the base, ARM64, language and density APKs in one guest request.

To continue with the full set, use the same output folder.

```sh
python3 -B Tests/Compatibility/fetch.py --cache-dir "$CACHE" --all
python3 -B Tests/Compatibility/run.py --runtime "$RUNTIME" --cache-dir "$CACHE" \
  --output "$OUT" --all --adb "$SERIAL"
```

The runner saves each completed app. A repeat skips every recorded ID,
including failures. After checking for free ports, `--redo` removes the selected
records and pictures before testing those apps again. If interrupted, repeat
the selection without `--redo` to finish the missing rows.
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
- The runner observes frames for 20 seconds from the launch request.
  It uses the final 2 seconds to distinguish ongoing changes from startup.
  Each timestamp belongs to the frame event received by the Mac. If the
  three-slot ring has already reused its slot, the runner skips that event.
  A slow reader can miss the first change.

### Read the reports

Open `results.md` for totals and a table sorted by outcome and app ID.
Follow the PNG links to inspect the last frames. A stable nonblank app with
a resumed activity on its display is `healthy_stable`. It can be waiting at
a menu or a first-run dialog. The runner cannot identify a particular dialog
or prove that it responds. Without foreground evidence it reports `stable`.
A recorded crash or ANR overrides `healthy_stable`. A changing splash can
still hide a failed startup. Use `--redo` to replace old timing records.

The runners share the [launch measurement rules](../Acceptance/README.md#launch-measurements).
Prefer `draw_ms`. Android reports when the activity drew. The fallback uses
150 ms of visible content after excluding grey transitions and edge bars.

`results.json` has `schema_version` 1 and a `results` array sorted by ID.
Each object contains the fields below. A JSON null or a dash in the table
means the measurement was unavailable or the step did not run.

| Fields | Meaning |
| --- | --- |
| `id`, `package`, `version` | Manifest ID, Android package and pinned version strings. |
| `sha256` | Expected SHA-256 of the pinned download. A cache failure can mean the file did not match. |
| `size` | Actual ordered width and height in pixels. |
| `port`, `display`, `activity` | Engine port number, Android display ID and launcher activity. The runner picks the pinned activity or the only launcher listed for the package. |
| `install`, `launch` | Boolean results of the guest requests. Launch success means Android accepted the request. |
| `install_ms`, `launch_ms` | Elapsed milliseconds for each operation. Install includes archive preparation and confirmation. Launch starts after the connection handshake, just before sending the request. |
| `first_change_ms` | Milliseconds from launch to the first observed RGB change from the prelaunch frame. If no baseline exists, the first nonuniform frame counts. |
| `frame_draw_ms`, `displayed_ms`, `draw_ms` | Sustained picture estimate, Android duration from the package's `Displayed` log, and the preferred duration. The first change can precede both. |
| `foreground` | Whether the package has a resumed activity on this display when adb checks after observation. Missing or unreadable activity details leave this unknown. |
| `frames` | `blank` for one solid colour, `transition` for no sustained content, `changing` for content that changes in the final window, otherwise `stable`. |
| `png` | Relative path `frames/<id>.png` for the last readable post-launch frame. |
| `logcat` | Array of `am_crash` and `am_anr` event lines for the package and its subprocesses since install began. An empty array means no matches in the available log. |
| `closed` | Whether the engine accepted unplugging the display and Android stopped listing it. If the attach reply was lost, the runner sends the unplug request on a fresh connection. |
| `removal` | `not_attempted` without a confirmed install, `left_installed` without adb, `removed` on success or `failed` if removal could not be confirmed. |
| `errors` | Array of error strings, including failed diagnostics and cleanup. |
| `outcome` | `cache_failed`, `install_failed`, `launch_failed` or `observation_failed` for a failed stage. Otherwise `not_foreground` if confirmed, `healthy_stable` or `crash_or_anr` for stable foreground content, the frame classification, or `no_frame` if none was readable. |

A completed run exits successfully even when individual apps fail. Check
the records for those failures. A setup or report error stops the run.

## Missing Google services checks

Five entries are official open-source builds whose bytecode references Google Play Services or Firebase Cloud Messaging (`GoogleApiAvailability`, `FusedLocationProviderClient`, or `FirebaseMessaging`). They test how Emulatte's AOSP guest handles apps that probe for missing GMS:

- `organic-maps` (Organic Maps): Contains GoogleApiAvailability and FusedLocationProviderClient; falls back to Android LocationManager when GMS is absent.
- `gpstest` (GPSTest): Google flavor checks GoogleApiAvailability for FusedLocationProvider; reports missing GMS and still reads Android GNSS APIs.
- `ntfy` (ntfy): Play flavor checks FirebaseMessaging and GoogleApiAvailability; falls back to WebSocket Instant Delivery when GMS is absent.
- `home-assistant` (Home Assistant): Full flavor checks FirebaseMessaging and GoogleApiAvailability for push notifications; remains usable over local WebSocket without GMS.
- `element` (Element): GPlay flavor includes FirebaseMessaging; detects missing GMS and falls back to background sync.

## Add an app

1. Pick a release published directly by the upstream project (GitHub, GitLab, project website, or F-Droid) under a permissive or copyleft open-source licence.
2. Download the APK, APKS, or XAPK outside this repository and verify that any `lib/` directory includes `arm64-v8a` (or that the package has no native libraries).
3. Record the exact byte size, lowercase SHA-256 digest, UTC verification date, `min_sdk`, launcher activity, and 1 or 2 concrete smoke-test checks in [apps.json](apps.json).
4. Run `python3 -B -m unittest discover -s Tests/Compatibility` to verify the schema and coverage checks pass.

## Corpus entries

### Graphics, 3D games, and emulators

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `supertuxkart` | SuperTuxKart | `org.supertuxkart.stk` | `1.5` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, vulkan, heavy_3d_game, sensors_tilt, landscape_only, large_assets, audio_output |
| `luanti` | Luanti | `net.minetest.minetest` | `5.18.1` | LGPL-2.1-or-later | arm64-v8a / apk | opengl_es, heavy_3d_game, landscape_only, network_access |
| `ppsspp` | PPSSPP | `org.ppsspp.ppsspp` | `v2.0.2` | GPL-2.0-or-later | arm64-v8a / apk | vulkan, opengl_es, emulator_jit, audio_output, saf_file_picker |
| `flycast` | Flycast | `com.flycast.emulator` | `v2.7-1-g44e4c7b50` | GPL-2.0-or-later | arm64-v8a / apk | vulkan, opengl_es, emulator_jit, audio_output |

### 2D games

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `shattered-pixel-dungeon` | Shattered Pixel Dungeon | `com.shatteredpixel.shatteredpixeldungeon` | `4.0.4` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, audio_output |
| `mindustry` | Mindustry | `io.anuke.mindustry` | `8-fdroid-160.8` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, large_assets, network_access, audio_output |
| `unciv` | Unciv | `com.unciv.app` | `5.0.9` | MPL-2.0 | arm64-v8a / apk | opengl_es, 2d_game, network_access |
| `supertux` | SuperTux | `org.supertux.supertux2` | `0.7.0` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, 2d_game, landscape_only, large_assets, audio_output |
| `anuto-td` | Anuto TD | `ch.logixisland.anuto` | `0.13` | GPL-3.0-or-later | none / apk | 2d_game, portrait_only |
| `sgtpuzzles` | Simon Tatham's Puzzles | `name.boyle.chris.sgtpuzzles` | `2025-09-12-1919-23762278` | MIT | arm64-v8a / apk | 2d_game |

### Video, audio, low-latency audio, and microphone

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `mpv-android` | mpv-android | `is.xyz.mpv` | `2026-09-17-release` | MIT | arm64-v8a / apk | video_decode, audio_output, saf_file_picker |
| `vlc` | VLC for Android | `org.videolan.vlc` | `3.7.2` | GPL-3.0-or-later | arm64-v8a / apk | video_decode, audio_output, background_service, notifications, saf_file_picker |
| `newpipe` | NewPipe | `org.schabi.newpipe` | `0.29.3` | GPL-3.0-or-later | arm64-v8a / apk | video_decode, audio_output, network_access, background_service, notifications |
| `antennapod` | AntennaPod | `de.danoeh.antennapod` | `3.13.0` | MIT | arm64-v8a / apk | audio_output, background_service, notifications, network_access |
| `accordion` | Accordion | `org.billthefarmer.accordion` | `1.22` | GPL-3.0-or-later | arm64-v8a / apk | low_latency_audio, audio_output, portrait_only |
| `siggen` | Signal Generator | `org.billthefarmer.siggen` | `1.37` | GPL-3.0-or-later | none / apk | low_latency_audio, audio_output, landscape_only |
| `tuner` | Tuner | `de.moekadu.tuner` | `10.1.0` | GPL-3.0-or-later | arm64-v8a / apk | microphone, low_latency_audio |
| `metronome` | Metronome | `de.moekadu.metronome` | `4.14.0` | GPL-3.0-or-later | none / apk | low_latency_audio, audio_output, notifications |
| `fossify-voice-recorder` | Fossify Voice Recorder | `org.fossify.voicerecorder` | `1.7.5` | GPL-3.0-or-later | arm64-v8a / apk | microphone, audio_output, notifications, saf_file_picker |

### Camera and barcode scanning

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `open-camera` | Open Camera | `net.sourceforge.opencamera` | `1.57` | GPL-3.0-or-later | none / apk | camera, microphone, sensors_tilt, saf_file_picker |
| `grapheneos-camera` | GrapheneOS Camera | `app.grapheneos.camera` | `95` | MIT | arm64-v8a / apk | camera, microphone |
| `binary-eye` | Binary Eye | `de.markusfisch.android.binaryeye` | `1.77.4` | Unlicense | arm64-v8a / apk | camera, saf_file_picker |
| `aegis` | Aegis Authenticator | `com.beemdevelopment.aegis` | `3.4.3` | GPL-3.0-or-later | arm64-v8a / apk | camera, saf_file_picker |
| `catima` | Catima | `me.hackerchick.catima` | `2.46.1` | GPL-3.0-or-later | arm64-v8a / apk | camera, saf_file_picker |

### Location and tilt sensors

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `organic-maps` | Organic Maps | `app.organicmaps.web` | `2026.12.23-1-Web` | Apache-2.0 | arm64-v8a / apk | opengl_es, vulkan, location, sensors_tilt, large_assets, network_access, gms_check |
| `osmand` | OsmAnd~ | `net.osmand.plus` | `5.4.11` | GPL-3.0-or-later | arm64-v8a / apk | opengl_es, location, background_service, notifications, large_assets, network_access |
| `gpstest` | GPSTest | `com.android.gpstest` | `3.11.0` | Apache-2.0 | none / apk | location, sensors_tilt, gms_check |
| `phyphox` | phyphox | `de.rwth_aachen.phyphox` | `1.3.0` | GPL-3.0-or-later | arm64-v8a / apk | sensors_tilt, microphone, location, network_access |
| `trail-sense` | Trail Sense | `com.kylecorry.trail_sense` | `8.3.1` | MIT | arm64-v8a / apk | sensors_tilt, location, camera, notifications, portrait_only |

### Rich text editors

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `markor` | Markor | `net.gsantner.markor` | `2026.10.0` | Apache-2.0 | none / apk | rich_text_editor, saf_file_picker, multi_window |
| `joplin` | Joplin | `net.cozic.joplin` | `3.7.14` | AGPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, webview, saf_file_picker, network_access, large_assets |
| `quillpad` | Quillpad | `io.github.quillpad` | `1.5.17` | GPL-3.0-or-later | arm64-v8a / apk | rich_text_editor, saf_file_picker |

### Full browsers and WebView apps

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `cromite` | Cromite | `org.cromite.cromite` | `153.0.8010.37` | GPL-3.0-or-later | arm64-v8a / apk | full_browser, network_access, multi_window, large_assets |
| `fennec` | Fennec F-Droid | `org.mozilla.fennec_fdroid` | `162.0.1` | MPL-2.0 | arm64-v8a / apk | full_browser, network_access, multi_window, large_assets |
| `privacy-browser` | Privacy Browser | `com.stoutner.privacybrowser.standard` | `3.20.1` | GPL-3.0-or-later | none / apk | webview, network_access, saf_file_picker |
| `kiwix` | Kiwix | `org.kiwix.kiwixmobile.standalone` | `4.0.1` | GPL-3.0-or-later | arm64-v8a / apk | webview, saf_file_picker, network_access |
| `wikipedia` | Wikipedia | `org.wikipedia` | `r/50625-r-2026-12-14` | Apache-2.0 | arm64-v8a / apk | webview, network_access, multi_window, large_assets |

### File pickers, Storage Access Framework, and split APKs

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `material-files` | Material Files | `me.zhanghai.android.files` | `1.7.5` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, multi_window, background_service, notifications |
| `keepassdx` | KeePassDX | `com.kunzisoft.keepass.libre` | `4.6.2` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, rich_text_editor |
| `amaze-file-manager` | Amaze File Manager | `com.amaze.filemanager` | `3.11.5` | GPL-3.0-or-later | arm64-v8a / apk | saf_file_picker, background_service, notifications |
| `app-manager` | App Manager | `io.github.muntashirakon.AppManager` | `4.1.1` | GPL-3.0-or-later | arm64-v8a / apks | split_apk, saf_file_picker, multi_window |

### Notifications, background services, and polling

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `ntfy` | ntfy | `io.heckel.ntfy` | `1.26.0` | Apache-2.0 | arm64-v8a / apk | notifications, background_service, network_access, gms_check |
| `syncthing-fork` | Syncthing-Fork | `com.github.catfriend1.syncthingfork` | `2.2.1.0` | GPL-3.0-or-later | arm64-v8a / apk | background_service, saf_file_picker, network_access, notifications |
| `feeder` | Feeder | `com.nononsenseapps.feeder` | `2.26.0` | GPL-3.0-or-later | arm64-v8a / apk | background_service, notifications, network_access, webview |
| `breezy-weather` | Breezy Weather | `org.breezyweather` | `6.2.3` | LGPL-3.0-or-later | arm64-v8a / apk | notifications, background_service, location, network_access |
| `thunderbird` | Thunderbird for Android | `net.thunderbird.android` | `26.1` | Apache-2.0 | arm64-v8a / apk | notifications, background_service, network_access, rich_text_editor, saf_file_picker |
| `kde-connect` | KDE Connect | `org.kde.kdeconnect_tp` | `1.37.6` | GPL-2.0-or-later | arm64-v8a / apk | background_service, network_access, notifications, saf_file_picker |
| `f-droid` | F-Droid | `org.fdroid.fdroid` | `2.0.3` | GPL-3.0-or-later | arm64-v8a / apk | network_access, background_service, notifications |
| `fossify-clock` | Fossify Clock | `org.fossify.clock` | `1.6.0` | GPL-3.0-or-later | arm64-v8a / apk | notifications, background_service |
| `home-assistant` | Home Assistant | `io.homeassistant.companion.android` | `2026.12.4-full` | Apache-2.0 | arm64-v8a / apk | webview, notifications, background_service, network_access, gms_check |
| `element` | Element | `im.vector.app` | `1.6.68` | Apache-2.0 | arm64-v8a / apk | network_access, notifications, background_service, gms_check |

### Terminal and multi-window utilities

| ID | App | Package | Version | Licence | ABI / Format | Exercises |
| --- | --- | --- | --- | --- | --- | --- |
| `termux` | Termux | `com.termux` | `0.119.0-beta.3` | GPL-3.0-or-later | arm64-v8a / apk | terminal_emulator, multi_window, background_service, notifications, network_access |
| `fossify-calculator` | Fossify Calculator | `org.fossify.math` | `1.4.0` | GPL-3.0-or-later | arm64-v8a / apk | multi_window |
