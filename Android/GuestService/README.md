# EmulatteGuestService

`EmulatteGuestService` is the Android side of Emulatte, with package name `org.local.emulatte.guest`. It is a persistent, platform-signed, privileged system app for the Android 17 Cuttlefish image. It listens on virtio-vsock ports 5701 and 5702 and answers the macOS app without adb.

It lists and launches apps, reports displays and icons, installs and uninstalls apps, reports an app's details, force-stops apps, opens their pages and some general pages in Android's settings, transfers and watches clipboard text, imports, exports and hands dropped files or text to apps, mirrors some public notifications, shows one Mac folder in Android's file picker, passes Android's accessibility tree to VoiceOver, sets Android's clock, matches some Android settings to the Mac, switches its location setting and shuts Android down. It is also Android's input method, so that typing follows the Mac's keyboard.

## Status

The Java sources compile as Java 17 on macOS and x86-64 Linux. Both compilers produced identical class files with warnings treated as errors. AAPT2 linked the manifest, D8 produced DEX and Clang compiled the ARM64 JNI source against Android headers.

On two signed Android 17 test releases with service revision `ac00caf7`, `list` returned 11 launchable activities on each of [five boots](../../Tools/Engine/README.md#test-status). We checked the build with `image.info` and the service's own expansion file with `obb.import` and `obb.list`. These checks leave individual app fields, accessibility and the later notification and virtual display changes unverified on a signed guest.

The public API 37 SDK alone lacks `DisplayAddress`, `Display.getAddress()`, `DisplayInfo`, `WindowManagerGlobal`, `Ranking.hasSensitiveContent()`, `PowerManager.shutdown(boolean)`, `AccessibilityNodeInfo.getSourceNodeId()`, `ActivityManager.forceStopPackage()`, `LocationManager.setLocationEnabledForUser()`, `StorageManager.openProxyFileDescriptor()` with a `ThreadFactory` and `TimeManager` with its `android.app.time` argument classes. The compile check used those platform classes from `org.robolectric:android-all:17-robolectric-16653203` alongside the SDK. Soong uses platform APIs directly.

The service policy compiled on x86-64 Linux with Android 17's `checkpolicy` and `secilc`. `checkseapp` accepted the app-to-domain mapping. This standalone check used [platform policy](https://android.googlesource.com/platform/system/sepolicy/+/7e7e42e3ff01369c815bc4d4bd9d80e032f92d2b/), [AOSP SELinux tools](https://android.googlesource.com/platform/external/selinux/+/f43d51bda8d1d2e81b20af3d7cf0feb768d57d9f/), the player rules and `cp4a` release flags. The full device policy, permission grants, JNI loading and end-to-end behaviour still need a product build.

## Setup

### Image integration

Follow the [image guide](../Image/README.md). The overlay in this repository already contains both required lines.

```make
# Android/Image/aosp_player_cf_arm64.mk
PRODUCT_PACKAGES += EmulatteGuestService EmulatteLogReader

# Android/Image/player_arm64/BoardConfig.mk
SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS += vendor/emulatte/GuestService/sepolicy/private
```

The package pulls in `libplayerguest_jni` and the privapp allowlist. The app installs to `system_ext` because Soong rejects `platform_apis` on `product`.

The `player_guest_app` SELinux domain is mandatory. As `platform_app`, the service could not open a vsock socket. The policy adds the domain to `unconstrained_vsock_violators`, AOSP's exemption for domains outside `system/sepolicy`. Compliance suites will flag that attribute.

### On first use

A new instance has no lock screen. If you set a PIN, pattern or password, unlock Android after each boot.

- On Android 17, installing can ask you to allow Emulatte Guest Service as a source for that one install session. Every install also needs your confirmation. Both happen in Android on display 0.
- Notifications need notification access for Emulatte Guest Service. `notifications.request` opens that screen on display 0.

File export and folder access use Android's file picker.

## App components and permissions

| Component | Access | Purpose |
| --- | --- | --- |
| `GuestApplication` | persistent | Starts both vsock listeners. |
| `ExportPickerActivity` | not exported | Temporary, translucent activity that opens the file picker for one export. |
| `ExportGrantService` | not exported | Keeps the selected documents readable while their exports are open. |
| `UninstallPromptActivity` | not exported | Temporary, translucent activity that holds one uninstall confirmation, so closing the connection can remove it. |
| `MacFolderProvider` | exported, requires `MANAGE_DOCUMENTS`, grants URI permissions | Shows the shared Mac folder through the Storage Access Framework. |
| `A11yBridge` | not exported, requires `BIND_ACCESSIBILITY_SERVICE` | Accessibility service. Off except while `a11y.connect` is open. |
| `PublicNotifications` | not exported, requires `BIND_NOTIFICATION_LISTENER_SERVICE` | Notification listener, bound by Android after the user grants access. |
| `TextInputService` | not exported, requires `BIND_INPUT_METHOD` | Emulatte Keyboard, the input method. It shows no keyboard and types what the Mac sends. Needs no permission of its own. |

| Permission | Use |
| --- | --- |
| `START_ACTIVITIES_FROM_BACKGROUND` | Open apps, pickers, prompts and settings. Listed in the privapp allowlist. |
| `FORCE_STOP_PACKAGES` | Force-stop an app for `app.stop`, with no prompt. Listed in the privapp allowlist. |
| `REBOOT` | Shut down. The protocol has no reboot operation. Listed in the privapp allowlist. |
| `MANAGE_TIME_AND_ZONE_DETECTION` | Turn off automatic time detection and set the clock and time zone for `clock.set`. Listed in the privapp allowlist. |
| `WRITE_SECURE_SETTINGS` | Set the density of a secondary display through WindowManager, switch Android's location setting for `location.set`, set motion and contrast for `host.state`, and switch the service's own accessibility service on and off. The permission covers every secure and global setting. The service uses it only for these four. [Host state](#host-state) and [Accessibility](#accessibility) name the settings that the last two change. Listed in the privapp allowlist. |
| `MODIFY_DAY_NIGHT_MODE` | Set light or dark for `host.state`. Listed in the privapp allowlist. |
| `CHANGE_CONFIGURATION` | Set system languages and font scale for `host.state`. Listed in the privapp allowlist. |
| `WRITE_SETTINGS` | Write the time format and font scale settings, and set the system languages, for `host.state`. The platform signature grants it. |
| `REQUEST_INSTALL_PACKAGES` | Request a user-confirmed install. The app does not ask for `INSTALL_PACKAGES`. The allowed app-op gives the service its OBB mount at startup. See [expansion file access](#expansion-file-access). |
| `REQUEST_DELETE_PACKAGES` | Request a user-confirmed uninstall. The app does not ask for `DELETE_PACKAGES`. |
| `READ_CLIPBOARD_IN_BACKGROUND` | Platform signature permission for `clipboard.get` and background `clipboard.watch`. |
| `ACCESS_WIFI_STATE`, `CHANGE_WIFI_STATE` | Turn Wi-Fi on and see whether it has joined. Any app can hold these. |

### Persistent app conditions

- Android honours `android:persistent` for system apps only. A sideloaded copy would not get the same lifetime.
- The service starts after user 0 unlocks, so connections fail during early boot. The Mac gives each startup `list` attempt 10 seconds. After a timeout, an unavailable service or an expected connection error, it waits 500 ms and tries again. Startup has no overall deadline.
- If either vsock listener fails, the service tries again after 0.5, 1, 2 and 4 seconds, then every 5 seconds. When a connection from the Mac gets its own thread, the next wait goes back to 0.5 seconds. Older guests always wait 5 seconds. The wire format is unchanged.
- It runs only as user 0. On a headless system user image it would not see the foreground user's apps.
- The listener and connection threads catch every `Throwable`. A crash-looping persistent app can lead RescueParty to prompt for a factory reset.
- A process restart drops open connections, including the folder share, display, clipboard and notification watches, accessibility streams, and pickers. On startup the service abandons leftover install sessions and turns off an accessibility service that the last run left on.

## Networking

The [engine](https://github.com/nizwar/avo/blob/8758854f168bcc1f13e9988e3177d2f03407994a/engine/hvf/vmm/src/cuttlefish.rs#L242-L243) sets `androidboot.wifi_impl=virt_wifi` and [connects the third network card](https://github.com/nizwar/avo/blob/8758854f168bcc1f13e9988e3177d2f03407994a/engine/hvf/vmm/src/cuttlefish.rs#L913-L929). At [post-fs-data](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/config/init.vendor.rc#66), Cuttlefish starts [setup_wifi](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/guest/commands/setup_wifi/main.cpp#47). It renames `eth2` to `buried_eth2` and creates `wlan0` over it. The guest sees one open access point called VirtWifi. Cuttlefish's own launcher [defaults to simulated radios](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/host/commands/assemble_cvd/flags.cc#1426) and [selects a different boot path](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/host/commands/assemble_cvd/bootconfig_args.cpp#348) that skips `setup_wifi`.

Android 17 [enables per-message checks](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/private/policy_capabilities#26). The [stock rule](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/sepolicy/vendor/setup_wifi.te#8) grants only the old `nlmsg_write` permission for route changes. [The image policy](../Image/sepolicy/vendor/setup_wifi.te) lets the `setup_wifi` domain send [RTM_SETLINK and RTM_NEWLINK](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/public/nlmsg_defines#8). The guest app needs neither permission.

`VirtualWifi` runs each time the service starts:

1. It stops if airplane mode is on.
2. It asks Android to turn Wi-Fi on only when disabled. It leaves a state change in progress alone.
3. It checks at roughly 0, 5, 15 and 35 seconds. On the last two checks, if Wi-Fi is on and Android has yet to rejoin, it requests VirtWifi with `WifiManager.connect()`.
4. A framework error counts as an attempt. After the fourth check the service stops trying until its next start. Ethernet can still provide internet access while Wi-Fi is unavailable.

The explicit request matters after the first boot too. When Android's internet check fails, for example because the Mac was offline, Android can stop rejoining the network and remembers that across restarts. Connecting by request clears the block.

`WifiManager.connect()` is documented as needing `NETWORK_SETTINGS`. Android 17's [`WifiServiceImpl.isPrivileged`](https://android.googlesource.com/platform/packages/modules/Wifi/+/ad9e09123cdc332e21b4e66186d2b71d9a097f7c/service/java/com/android/server/wifi/WifiServiceImpl.java) also accepts an app signed with the platform key, so the service does not request it. Holding it would mark each join as the user's own choice, and Android could then ask in the guest whether to stay on a network without internet.

The service itself still has no `INTERNET` permission and no IP sockets.

## Trust boundaries

**Mac to Android.** The guest accepts only vsock peer CID 2, the host. `libplayerguest_jni` reads it with `getpeername()` because `Os.getpeername()` does not support `AF_VSOCK`. The app has no `INTERNET` permission, and its SELinux domain has no IP socket access or vsock `connect` rule.

The protocol has no client authentication or encryption. In a managed release session, the Mac app [passes each connection](../../Tools/Engine/README.md#connections-from-the-app) to the engine. The engine directs the manager to port 5701 and an app window to port 5702 for its own display. It creates no named socket.

The developer engine and the [test starter](../../Tests/Acceptance/README.md#use-an-engine-without-named-sockets) expose a manager socket at `<runtime>/vsock.sock`. Any process that can open it can use the manager operations below, subject to Android's prompts and lock checks. The Mac creates a managed runtime folder with mode `0700`. In attach mode it checks the folder mode and the ownership of the folder and sockets. Use these sockets only where you trust the other processes running as your Mac user.

While a `clipboard.watch` connection is open, the guest sends newly copied plain-text clips to the Mac without a per-transfer user action. That happens only while user 0 is in the foreground and unlocked, and only for a single non-empty `text/plain` item with no URI, intent, intent sender or HTML, not marked `EXTRA_IS_SENSITIVE`, and at most 1,048,576 UTF-8 bytes. Nothing copied before the watch started or while Android was locked is sent, and clips written by `clipboard.set` carry `EXTRA_IS_SENSITIVE` so they are never echoed back.

`content.offer` grants read access only to the offered, published, non-trashed files in `Downloads` owned by `org.local.emulatte.guest`. The service uses `<queries>` intent filters to resolve share and view targets and holds no permission to inspect other apps' running tasks.

### Lock state

| Requirement | Operations |
| --- | --- |
| Service running, with no further lock check | `image.info`, `list`, `displays`, `displays.watch`, `display.density`, `icon`, `app.info`, `notifications.status`, `notifications.request`, `a11y.status`, `a11y.connect`, `clock.set`, `host.state`, `location.set`, `shutdown`, connecting with `text.attach` |
| User 0 in the foreground and unlocked | `launch`, `install`, `uninstall`, `app.stop`, `app.settings`, `app.clear.request`, `settings.open`, `clipboard.get`, `clipboard.set`, `clipboard.watch` events, `file.import`, `file.export`, `diagnostics.log`, `obb.list`, `obb.import`, `obb.remove`, `content.offer`, Mac folder access, `notifications.open`, `notifications.dismiss`, `a11y.action`, the content of notifications and accessibility snapshots, and typing or hearing about an editor through `text.attach` |

The service blocks sharing in three cases.

- `ITrustManager.isDeviceLocked()`. [TrustManager](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/trust/TrustManagerService.java#1136) reports this when user 0 has a PIN, pattern or password, the keyguard is showing and nothing else has unlocked the device. It [starts as true](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/trust/TrustManagerService.java#1054) until TrustManager has checked.
- `IWindowManager.isKeyguardLocked()` and `isKeyguardSecure()` are both true. The second is true for [a credential or a SIM PIN](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/policy/keyguard/KeyguardServiceDelegate.java#418). This covers a SIM PIN, a keyguard still up on a device that a trust agent has unlocked, and the moment before TrustManager hears that the keyguard is up. If SystemUI dies, [Android assumes both](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/policy/keyguard/KeyguardServiceDelegate.java#300) until it is back.
- A nonsecure keyguard is showing and the image allows a swipe lock screen. The service checks the framework resource `config_disableLockscreenByDefault`. If it is false, the person must dismiss the keyguard before sharing resumes.

Android reported a keyguard with nothing on screen on 2 of 14 first boots. The report lasted until the display slept and woke. The [Emulatte image](../Image/README.md) disables swipe, so a nonsecure keyguard report alone can be ignored there. Even choosing **Swipe** in Settings cannot override the [framework rule](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/com/android/internal/widget/LockPatternUtils.java#742). A PIN, pattern or password still works.

The guest cannot distinguish a forced nonsecure keyguard from that false report. [Window policy](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/policy/PhoneWindowManager.java#3303) combines keyguard and restricted-input state. TrustManager requires a secure lock. The guest keeps sharing available on this image so that a false first-boot report does not silently break clipboard and file transfers. A shell that forces a nonsecure screen can therefore leave sharing active. When Android requires a SIM, a [missing or permanently disabled SIM](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/keyguard/KeyguardViewMediator.java#2696) can also show a nonsecure lock screen with sharing still active. The [headless swipe check](../../Tests/Lab/README.md#sharing-checks) measures that case.

The service does not dismiss the keyguard or put the display to sleep. The first needs `CONTROL_KEYGUARD` and did not clear the false report. The second needs `DEVICE_POWER`. With this rule, neither is worth a new permission.

The guest asks these services directly, because the public wrappers report an unlocked device on some Binder failures. A failed query denies access. An operation that the lock refuses replies with `"code":"locked"`. A failed query or another user in the foreground gives an error without that code, except in `a11y.action`. Android's own prompts and pickers still need interaction in the guest.

**Guest apps.** Apps cannot call the vsock protocol through any Android component. Apps can send text to the Mac through clipboard sync and the accessibility bridge when the user enables them. An app can post a public notification, whose label and text are untrusted. Both sides strip and cut them, and the Mac puts "Android:" in front of the label. An app that the user grants a Mac file or folder through the picker can read it, and write it if it is writable. The Mac issues new random document IDs for each share, so a saved grant does not carry over to the next one.

**Android to Mac.** The guest never opens a connection. For a folder share, the Mac opens one and then serves requests on it, limited to the folder the user picked. The Mac does the path checks. It skips hidden files, links, aliases, packages, executables, hard-linked files and other volumes. It quarantines files that Android creates or changes, and exported files.

Both sides also limit what an app can use up. `GuestLimits.java` and `GuestLimits.swift` hold the numbers, and the sections below describe them.

## Protocol v1

Open one connection per request. The guest starts a thread per connection, so a pending install or picker does not block other requests.

A frame is a big-endian `uint32` byte length followed by that many bytes of UTF-8 JSON. Request frames are 1 to 1,048,576 bytes. The Mac accepts ordinary reply frames of 1 to 16,777,216 bytes. The guest checks this limit as it encodes `app.info` and `obb.list`. If the result is too large, it sends an error instead of a partial list. Raw file bytes are not counted in a frame.

Requests are single JSON objects with integer `v` set to `1` and string `op`. Required strings must be non-empty and required integers must be JSON integers. The guest ignores unknown request fields. Replies carry `v` and boolean `ok`, plus `error` on failure.

Do not half-close a connection during an operation. The guest treats it as a disconnect or an invalid request.

| `op` | Request fields | Success reply fields |
| --- | --- | --- |
| `list` | none | `sdk`, optional `installPrompt`, `apps` as `{package, activity, label, category, system, versionName, versionCode}` |
| `image.info` | none | `image` with the fields under [Image identity](#image-identity) |
| `displays` | none | `displays` as `{id, uniqueID, width, height, port, rotation, density}` |
| `displays.watch` | none | event stream |
| `display.density` | `display`, `port`, `density` | none |
| `launch` | `package`, `activity`, `display` | none |
| `icon` | `package`, optional `size` | `png`, a square PNG in Base64, and `adaptive` |
| `install` | `package`, `parts` as `{name, size}`, optional `installPrompt`, then raw bytes | optional event stream before the final reply |
| `uninstall` | `package` | none |
| `app.info` | `package` | see [App details](#app-details) |
| `app.stop` | `package` | none |
| `app.settings` | `package`, `display`, optional `page` | none |
| `app.clear.request` | `package`, `display` | none. A person finishes it in Android. |
| `settings.open` | `page`, `display` | none |
| `obb.list` | `package` | `files` as `{name, size, allocated?}`, `free`, optional `versionCode` and `updated` |
| `obb.import` | `package`, `name`, `size`, optional `versionCode` and `updated`, then raw bytes | none |
| `obb.remove` | `package`, `name` | none |
| `clipboard.get` | none | `text` |
| `clipboard.set` | `text` | none |
| `clipboard.watch` | none | event stream |
| `file.import` | `name`, `size`, optional `modified`, then raw bytes | `name` |
| `diagnostics.log` | none | none, then raw bytes and a final reply |
| `file.export` | none, then `file.accept` | see below |
| `content.offer` | `display`, `package`, and either `files` or `text` | none |
| `notifications.status` | none | `allowed` |
| `notifications.request` | none | `allowed` |
| `notifications.watch` | none | event stream |
| `notifications.open` | `id`, `package`, `activity`, `display` | none |
| `notifications.dismiss` | `id` | none |
| `folder.attach` | `root` | reverse RPC stream |
| `text.attach` | `port` | event stream, with operations from the Mac |
| `a11y.status` | none | `instance`, `revision`, `revoked`, optional `enabled` |
| `a11y.connect` | `revision`, `grant` | event stream |
| `a11y.watch` | `grant`, `display` | event stream |
| `a11y.action` | `grant`, `display`, `node`, `action`, with `text` for `setText` and `selection` for `setSelection` | none |
| `clock.set` | `millis`, optional `timezone` | none |
| `host.state` | optional `appearance`, `languages`, `hour24`, `fontScale`, `reduceMotion`, `increaseContrast`, `resume` | `following`, `held` |
| `location.set` | `enabled` | none |
| `shutdown` | none | none |

### Window connections

Both listeners require the host CID. Port 5701 accepts every operation in the
build, including the optional virtual device operations. It reads v1 directly.
The manager checks `image.info` there for `window-port` in `image.features`.
If an older guest lacks the word, the manager requests manager connections
for launchers too and reports the missing isolation in diagnostics. A connection
failure on an image advertising the feature must never trigger that fallback.

On 5702 the engine writes one unsigned byte before forwarding the client's
v1 stream. The manager supplies it in the connection record. The engine chooses
the listener by role regardless of the client's `CONNECT` number. Neither a
JSON field nor a subsequent byte can change that choice.

Only **1 through 15** are valid. There is no pre-lease access. Byte 255,
zero and EOF are refused. From accept the engine byte and the complete first
frame have **5 seconds total**. Partial reads do not renew that deadline.
A refused request can drain only until this deadline. Later stream frames
have no new timeout. Engines with [`passed-connections`](../../Tools/Engine/contract.json)
admit up to 32 open guest connections per window. Older engines have no
per-window limit.

The guest resolves the panel to one enabled Android display ID before
reading client data. It filters lists, events, editor operations and actions
by this pair. Removal ends the connection even if a replacement has the
same port and `uniqueID`. Resizing in place keeps the connection while the
Android ID is unchanged. The manager must end the lease in the engine too.

A disallowed operation gets `unknown operation` without a code before the
guest reads its arguments. A display mismatch gets the same refusal. Ask
the private link for a fresh descriptor for the next request.

The manager checks the activity and occupied panels before granting a lease.
It launches only the package and activity in the bundle it verified. For
a drop it imports the files itself and passes only those returned names to
`content.offer` for that window. A window never supplies guest file names
or chooses a target package. These rules apply on older images too.

A developer engine with a named socket lets a lab client send `CONNECT 5702`
and supply the byte itself. Anyone with access to that socket can also select
5701. This is why the release engine must have no named listeners. A starter
that passes window connections must have the engine supply the byte exactly once.

The two ports share the same handlers, lock checks, consent, password rules
and size limits. The clipboard is Android-wide.
Windows can read it while Android is unlocked, except for sensitive clips.
Downloads remain shared Android storage. Only the manager imports files. Accessibility still needs a
live grant from the manager. The list below matches [protocol.json](protocol.json).
The call sites are in [macOS/Player](../../macOS/Player) unless a helper is
named. A **No** row identifies the manager path. `WindowControls` sends
engine input and needs no extra guest operation.

| Operation | 5702 | Mac call site |
| --- | --- | --- |
| `list` | No | `LauncherDelegate.swift:93` checks the activity |
| `image.info` | No | `RuntimeManager.swift:795` reads image features |
| `displays` | Leased | `LauncherDelegate.swift:97` finds occupied ports, `DisplayWindow.swift:320` confirms the panel |
| `displays.watch` | Leased | `DisplayWindow.swift:410` follows panel changes |
| `display.density` | Leased | `DisplayWindow.swift:344,490` sets the scale |
| `launch` | No | `DisplayWindow.swift:349` opens or reopens the app |
| `icon` | No | `LibraryLaunchers.swift:39` writes launcher icons |
| `install` | No | `LibraryModel.swift:365` installs an archive |
| `uninstall` | No | `AppInfoActions.swift:115` removes an app |
| `app.info` | No | `AppInfoSheet.swift:61` reads app details |
| `app.stop` | No | `AppInfoActions.swift:118` stops an app |
| `app.settings` | No | `AppInfoActions.swift:75,77` opens app settings |
| `app.clear.request` | No | `AppInfoActions.swift:79` requests data removal |
| `settings.open` | No | `AppInfoActions.swift:73` opens Android settings |
| `location.set` | No | `LocationFeed.swift:136` switches location |
| `obb.list` | No | `AppGameData.swift:31` lists game data |
| `obb.import` | No | `LibraryModel.swift:365` via `GuestObb.swift:37` imports game data |
| `obb.remove` | No | `AppGameData.swift:71` removes game data |
| `clipboard.get` | Leased | `DisplayWindow.swift:560` via `TextTransfer.swift:30` copies from Android |
| `clipboard.set` | Leased | `DisplayWindow.swift:560` via `TextTransfer.swift:28` copies to Android |
| `clipboard.watch` | No | `ClipboardSync.swift:57` starts automatic sync |
| `content.offer` | No | `DropView.swift:52` via `GuestOffer.swift:68` delivers a drop |
| `clock.set` | No | `RuntimeManager.swift:780` starts clock sync |
| `host.state` | No | `RuntimeManager.swift:783` starts settings sync |
| `file.import` | No | `DropView.swift:52` via `GuestOffer.swift:36–38` saves a file before offering it |
| `diagnostics.log` | No | `DiagnosticsView.swift:48` requests Android logs |
| `file.export` | No | `FileTransfers.swift:164` receives a picked file |
| `folder.attach` | No | `SharedFolder.swift` calls `shareFolder` to share a Mac folder |
| `notifications.status` | No | `NotificationRelay.swift:133` checks access |
| `notifications.request` | No | `NotificationRelay.swift:138` requests access |
| `notifications.watch` | No | `NotificationRelay.swift:207` mirrors notifications |
| `notifications.open` | No | `NotificationRelay.swift:461` opens a notification |
| `notifications.dismiss` | No | `NotificationRelay.swift:405` dismisses a notification |
| `text.attach` | Leased | `DisplayWindow.swift:108` connects the window's input method |
| `a11y.status` | No | `LibraryModel.swift:151` via `AccessibilitySession.swift:93` checks consent |
| `a11y.connect` | No | `LibraryModel.swift:151` via `AccessibilitySession.swift:108` opens a grant |
| `a11y.watch` | Leased | `DisplayWindow.swift:187` via `AccessibilityWatch.swift:79` reads the tree |
| `a11y.action` | Leased | `DisplayWindow.swift:187` via `AccessibilityWatch.swift:48` acts on a node |
| `shutdown` | No | `RuntimeManager.swift:1123` stops Android |

### Virtual windows

Only images built with the [virtual window option](vdm/README.md) advertise `vdm` in
`image.info`. The operations below form the `features.vdm.operations` group in
[protocol.json](protocol.json). Without the option both return `unknown operation`.
Both require sharing access and an awake display 0. A confirmed lock returns
`code: "locked"`. A check that cannot run returns `unavailable`. Sleep ends both streams.

| `op` | Request fields | Success reply fields |
| --- | --- | --- |
| `vdm.session` | none | event stream with `pending`, `ready`, `top`, `empty`, `stopped` and `blocked` |
| `vdm.frames` | `session`, `window`, `generation` | event stream with `ready` and `FRAME`, then raw bytes for CPU frames |

Only `vdm.session` starts companion setup. On first use, approve streaming on display 0. Physical displays remain available. Use [Gate 2](vdm/Gate2.md) to test the guest before the engine and Mac clients are ready. The [host contract](vdm/Host.md)
lists control commands, events, reply fields, replay tickets and frame ownership.
Only a native frame acquisition error uses a negative integer for `code`.
The `frame_errors` map lists those values. Read exactly `bytes` after each
`FRAME` and send `vdm.release` when done.

### Apps and displays

`list` returns exported launcher activities, so one package can appear more than once. Pass `activity` back to `launch` unchanged.

`category` is the integer `ApplicationInfo.category`, or -1 if the app does not declare one. `versionName` is a string, empty if the package has none. `versionCode` is the long version code as a JSON integer, so read it as 64 bits.

`system` is true for apps that came on a system partition, including their updates. Older guests omit this field.

`icon` takes `size` in pixels, an integer from 48 to 1024. The default is 192. Any other value gets an error reply. `adaptive` says how to treat the image:

- `true` means the app has an adaptive icon. The guest draws the background and foreground layers over black and applies no mask, so the square is opaque to its edges. It shows the area a launcher would cut its shape from, which is the middle two thirds of each layer. Apply your own shape.
- `false` means any other icon. The guest scales it to the square and keeps its transparency.

Older guests ignore `size`, return 192 pixels, mask adaptive icons and send no `adaptive` field. Android picks bitmap icons for its own display density, so a larger `size` can make those blurry rather than sharper. A 1024 pixel icon needs a 4 MiB bitmap in the guest while it is drawn, and its Base64 stays under 6 MiB even if PNG cannot compress it.

`launch` checks the lock state on arrival and again just before `startActivity()`. If Android is [locked](#lock-state), the error reply includes `"code":"locked"` at the top level. All other failures omit `code`, including failed user checks and lock-state queries.

`displays` returns enabled displays that have a physical port. `width` and `height` are the current mode's panel size and do not change with rotation. `launch` accepts only these IDs and replies once Android accepts `startActivity()`, before the app draws. Android may leave a new external display disabled, or refuse a launch on a mirroring display.

### Display changes

`rotation` is Android's rotation in degrees, one of 0, 90, 180 or 270. `density` is the logical density in dpi from the same `DisplayInfo` snapshot as the mode. Older guests omit both fields. The Mac then skips the watch and density requests.

`displays.watch` sends frames containing `v`, `ok: true` and `event`. Each Mac window can open a separate watch. Send nothing after the request. Close the connection to stop. Writes are nonblocking. If a frame cannot fit in the socket, the guest closes that stream. Reconnect for a new snapshot.

| `event` | Other fields |
| --- | --- |
| `displays` | The full `displays` array, first on connection and then whenever the reported values or membership change. |

Match windows by `port`. A missing port means the display is gone. Android can assign a different `id` when it returns.

`display.density` takes the current Android ID as `display` and checks it against `port`. Both must be positive. The service excludes the system display and accepts integer densities from 72 to 640 dpi, the minimum in `wm density` through Android's XXXHIGH density. The request carries no app data and works while locked so moving a window can update its scale before unlock.

The service calls `IWindowManager.setForcedDisplayDensityForUser` for user 0. A reply means WindowManager accepted the call. Watch for the resulting configuration. Android saves the override for the display and clears it when the value matches the initial density. The Mac checks it again when a new app uses the port.

A new density is an ordinary configuration change. Android [starts the activity again](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/wm/ActivityRecord.java#8958) unless the app's manifest lists `density` in `configChanges`. An app can end its own process when that happens. The service only sets the density and never stops the app.

On Android 17, [WindowManagerService.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowManagerService.java#6775) checks `WRITE_SECURE_SETTINGS`. [DisplayContent.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayContent.java#3696) applies the density. [LocalDisplayAdapter.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/LocalDisplayAdapter.java#603) can derive the initial value from a density mapping or the internal display's static density.

The [ranchu composer](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-17.0.0_r2/hals/hwc3/Display.cpp#310) marks each panel internal. [LocalDisplayAdapter.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/display/LocalDisplayAdapter.java#889) sets `FLAG_ROTATES_WITH_CONTENT`. [DisplayRotation.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayRotation.java#1158) ignores the sensor on secondary displays but still checks the app's orientation. [DisplayContent.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayContent.java#3599) reconfigures the [natural orientation](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayRotation.java#395) after a mode change. Touches stay in panel coordinates. [TouchInputMapper.cpp](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/services/inputflinger/reader/mapper/TouchInputMapper.cpp#811) accounts for viewport rotation.

### Image identity

`image.info` takes no arguments. The Mac calls `GuestClient.imageInfo()`. The reply's `image` object contains only build metadata, so the service can return it while locked. `features` lists the space-separated words in `ro.emulatte.features` as a JSON array. This service adds `window-port` even if the property is missing. Older guests may omit the field. Ignore unknown words.

| Word | What the image includes |
| --- | --- |
| `window-port` | The guest service supports [window connections](#window-connections) on 5702 |
| `external-camera` | The external camera configuration in `vendor/etc` |
| `keyboard` | Both input method files for Emulatte Keyboard |
| `virtio-balloon` | An init command to load `virtio_balloon.ko` |
| `vdm` | Virtual windows and companion setup on first use |
| `microg` | microG in place of Google Play Services, with its [signature change](../Image/microg/README.md). The default image never lists it |
| `milestones` | Init writes four [boot milestones](../Image/README.md#boot-milestones) to the kernel console |
| `quiet-display-events` | Frame rate override is off, so a display connection does not [flood the system server with rate events](../Image/README.md#display-events) |

The other fields are strings, including `sdk`. A missing property gives an empty string.

| Field | Android property |
| --- | --- |
| `revision` | `ro.emulatte.revision` |
| `payloadSHA256` | `ro.emulatte.payload_sha256` |
| `stockBuild` | `ro.emulatte.stock_build` |
| `features` | `ro.emulatte.features` plus the service capability `window-port` |
| `fingerprint` | `ro.build.fingerprint` |
| `release` | `ro.build.version.release` |
| `sdk` | `ro.build.version.sdk` |
| `type` | `ro.build.type` |
| `securityPatch` | `ro.build.version.security_patch` |

[SystemProperties.get](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/android/os/SystemProperties.java#138) reads each key. The [system_ext mappings](sepolicy/private/property_contexts) label the Emulatte keys as `build_prop`. [Android init](https://android.googlesource.com/platform/system/core/+/android-17.0.0_r2/init/property_service.cpp#1292) loads this file. [Platform policy](https://android.googlesource.com/platform/system/sepolicy/+/android-17.0.0_r2/private/domain.te#528) already allows all domains to read `build_prop` and `fingerprint_prop`.

### Package installs

`install` takes the complete APK set for one package:

- `package` is a valid Android package name of at most 223 ASCII characters. The same check applies to app management and OBB requests. [PackageInstallerService](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/pm/PackageInstallerService.java#841) drops names that fail [Android's filename check](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/android/content/pm/parsing/FrameworkParsingPackageUtils.java#100).
- `parts` is non-empty. Each `name` is a unique, plain `.apk` file name matching `[A-Za-z0-9_][A-Za-z0-9._-]*\.apk`. Each `size` is positive.
- Send each part's bytes in array order, straight after the JSON frame.

The guest uses a full-install session with the expected package name and requires user action. On Android 17, committing the session can first ask the user to allow this source, for this session only. Installation still needs confirmation. The guest opens each prompt Android sends on display 0, in a new task, so a cancelled session's prompt is not reused. The final reply comes after installation finishes. There is no decision deadline.

When `list` advertises `installPrompt: true`, the Mac can include `installPrompt: true` in the install request. The `install` request then gets one event after the guest opens the first prompt. Only the final reply confirms installation.

| `event` | Other fields |
| --- | --- |
| `installPrompt` | none |

The guest checks for a lock before starting, before commit and before opening each prompt. A lock at these checks ends the attempt with code `locked`. Once a question is open, the lock screen protects it. Locking after confirmation does not interrupt the installation. Android reports a cancelled installation with code `aborted`.

Close the connection to cancel. `requireConnected` checks the connection before commit, before opening a prompt and about once a second while waiting. If it finds the connection closed, or unexpected bytes after the last APK, the guest abandons the session.

These checks cannot rule out a race. The connection can close just after a check, so a commit or prompt may still go ahead, and a confirmed install may finish. Call `list` afterwards to see whether the app was installed.

### App details

`app.info` describes one installed package.

```json
{"v":1,"op":"app.info","package":"com.example.app"}
```

| Field | Value |
| --- | --- |
| `label`, `versionName`, `versionCode` | As in `list`, but the label is the app's own, not an activity's. |
| `installed`, `updated` | First install and last update, in milliseconds since the epoch. |
| `targetSdk`, `minSdk` | Integers. |
| `system` | True if the app came with Android, updated or not. `uninstall` refuses these. |
| `enabled` | False if the whole app is disabled. |
| `languageSettings` | Whether the app offers a language choice. Optional. Older guests omit it. |
| `activities` | Launcher activities as `{activity, label}`, the same set that `list` reports. It can be empty. |
| `permissions` | Requested permissions as `{name, granted}`. `granted` is Android's permission grant. It does not show the separate on or off switches that some special access has. |
| `storage` | `{appBytes, dataBytes, cacheBytes}`. `dataBytes` includes `cacheBytes`. Android keeps these figures with some delay. Optional. |

`storage` is left out when the service does not hold `PACKAGE_USAGE_STATS`, or Android refuses it the figures. The rest of the reply is the same. This build does not request the permission, so `storage` is always missing. The storage page that `app.clear.request` opens still shows the sizes.

### Removing apps

`uninstall` removes one package for user 0, with its data. If the app declares that its data is worth keeping, Android's prompt offers a box for that.

```json
{"v":1,"op":"uninstall","package":"com.example.app"}
```

The guest refuses its own package, active device admins and every system app, including an updated one, with `"code":"refused"`. It then asks `PackageInstaller.uninstall()`, which answers a caller without `DELETE_PACKAGES` with a confirmation. The guest opens it on display 0. It replies after Android reports the result, with no deadline or progress frame. If the user presses Cancel or Back, or taps outside the prompt, the error has `"code":"cancelled"`.

Only one uninstall can wait for confirmation. A second request gets `"code":"refused"`. Locking Android ends the wait. The guest targets the [AOSP uninstaller](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/PackageInstaller/AndroidManifest.xml#114) on display 0.

Home can finish the uninstaller without a cancellation callback. Android can hold the activity result until the guest task resumes. The guest also checks whether the confirmation is still in its task. If it closes and no installer status arrives within about 5 seconds, the request fails with an unknown outcome.

Close the connection to cancel. Android cannot withdraw a pending uninstall, so the guest removes the prompt's task instead, within about a second. A confirmation tapped just before that still removes the app, and so can one followed at once by Cancel. Call `list` after any failure to see what happened.

### Stopping apps

`app.stop` force-stops one package, as the Force stop button in Android's settings does. Android asks the user nothing.

```json
{"v":1,"op":"app.stop","package":"com.example.app"}
```

The guest refuses its own package, persistent apps, active device admins and stops barred by Android's app control policy. Other system apps are allowed. Android ignores a force stop for a protected package. The guest checks the stopped flag afterwards and replies with `"code":"refused"` if the flag is clear. An already stopped package can still have the flag set.

Android finishes foreground activities and stops the app's processes. The package stays stopped until something starts it again. Android sends a restart broadcast that removes alarms for a non-system UID and cancels jobs the app scheduled. This can affect alarms of other packages sharing the UID. Jobs scheduled on the app's behalf stay queued but cannot run while it is stopped. The reply does not wait for broadcast receivers.

### Settings pages

`app.settings` opens Android's own details page for a package, where the user can see and change permissions, storage, notifications and more.

```json
{"v":1,"op":"app.settings","package":"com.example.app","display":2}
```

`display` takes the same IDs as `launch`. Each request opens a new task, so an earlier page stays where it is. The reply comes once Android accepts `startActivity()`. The guest does not learn what the user does on the page. Opening it needs no permission beyond the one for background starts.

With `"page":"language"`, `app.settings` opens [Android's language picker](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/AndroidManifest.xml) for the app. It sends `android.settings.APP_LOCALE_SETTINGS` with a `package:` URI. The guest refuses other page names.

App Info shows Language only when `languageSettings` is true. The guest follows [Android 17's checks](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/src/com/android/settings/applications/AppLocaleUtil.java) for launcher entries, the platform signature and supported locales. The stock image has an empty exclusion list. If Android denies access to a runtime locale override, the guest checks the app's packaged configuration instead.

`settings.open` does the same for one of these general pages. Any other `page` is refused.

```json
{"v":1,"op":"settings.open","page":"wifi","display":2}
```

| `page` | Android action |
| --- | --- |
| `wifi` | `android.settings.WIFI_SETTINGS` |
| `apps` | `android.settings.APPLICATION_SETTINGS` |
| `notifications` | `android.settings.NOTIFICATION_SETTINGS` |
| `display` | `android.settings.DISPLAY_SETTINGS` |
| `languages` | `android.settings.LOCALE_SETTINGS` |
| `datetime` | `android.settings.DATE_SETTINGS` |
| `storage` | `android.settings.INTERNAL_STORAGE_SETTINGS` |
| `accessibility` | `android.settings.ACCESSIBILITY_SETTINGS` |
| `about` | `android.settings.DEVICE_INFO_SETTINGS` |

### Clearing data

`app.clear.request` opens the storage page for a package. The user then taps Clear storage or Clear cache.

```json
{"v":1,"op":"app.clear.request","package":"com.example.app","display":2}
```

Android has no confirmation that another app can request for clearing one package. The calls that clear directly need `CLEAR_APP_USER_DATA` or `INTERNAL_DELETE_CACHE_FILES`, and the service holds neither. So `ok` means only that the page opened. If `app.info` reports `storage`, call it afterwards to see the new sizes.

Clear storage asks the user to confirm. Clear cache does not. Android can disable either button, for example for a system app or a device admin, and an app can replace Clear storage with its own screen. The guest refuses its own package with `"code":"refused"`.

### Expansion file access

All three OBB operations use the primary shared volume and require an installed package visible to the service. They follow the same lock rule as `file.import`. The guest rechecks the primary OBB directory, UID and first install time before returning a list, publishing a file or deleting one. A hidden or missing package returns `not_installed`. Listing can reveal private file names. Import and removal can change game data without another Android prompt.

[Shared storage ignores case](https://android.googlesource.com/platform/build/+/android-17.0.0_r2/target/product/emulated_storage.mk), but package names do not. After each install, [Android gives](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/StorageManagerService.java#5015) the package's OBB directory and the files in it to the new app. Installing `com.example.Game` would hand over the files of `com.example.game`. `install` and all three OBB operations refuse a package whose name differs only by case from another installed one. The guest compares the packages that Android shows it, and then the directory names in the OBB root. Those also cover apps that Android hides from the service. Android [hands over a directory only if it exists](https://android.googlesource.com/platform/system/vold/+/android-17.0.0_r2/VolumeManager.cpp#1134) and [deletes it when the app is uninstalled](https://android.googlesource.com/platform/frameworks/native/+/android-17.0.0_r2/cmds/installd/InstalldNativeService.cpp#1470), so a directory in another case is one that the install would take over. If the service has no access to the OBB root, it can compare only the packages it sees.

When user 0's storage becomes available on each boot, [obb-access.sh](../Image/init/obb-access.sh) changes the guest service's `REQUEST_INSTALL_PACKAGES` app-op from `default` to `allow`. This should make the service a trusted install source. On 26 December 2026, the first install on a fresh development instance still prompted "Allow Emulatte Guest Service to install apps?" [Installer](src/org/local/emulatte/guest/Installer.java) still requires confirmation for each APK install. If the first boot stops before unlock, the next boot applies the default. The script preserves an explicit denial. [Reset app preferences](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/src/com/android/settings/applications/manageapplications/ResetAppsHelper.java#157) returns the op to [default even when Android keeps access times](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/appop/AppOpsService.java#2750), so the next boot restores access.

The platform signature grants the manifest permission. [The app-op](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/app/AppOpsManager.java#3580) keeps its [default mode](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/app/AppOpInfo.java#162) separately. Build 17174557 omits the [flagged app-op branch](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/pm/permission/DefaultPermissionGrantPolicy.java#1572) in the default-permissions XML reader. Both images use the shell command that [sets the package mode](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/appop/AppOpsService.java#5980). The guest app gets no permission to change app-ops.

[UserDataPreparer](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/pm/UserDataPreparer.java#124) sets `sys.user.0.ce_available` before [UserController](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/UserController.java#975) starts persistent apps that require unlock. [Init queues the action](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/init/init.cpp#391). Android continues unlocking without waiting for the script. If [ProcessList selects the mount](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/ProcessList.java#1850) first, the grant leaves the service connected to the Mac with its old mount. OBB requests then return setup instructions until the process restarts. If Settings already allows the service under **Apps > Special app access > Install unknown apps**, restart Android. Otherwise allow it there first.

On a fresh development guest, check `adb shell cmd appops get --user 0 org.local.emulatte.guest REQUEST_INSTALL_PACKAGES` for `allow`. Before rebooting, import a small test file with `obb.import` into an installed test game's directory, check the name and size with `obb.list`, read it from the game and delete it with `obb.remove`. Revoke the source in Settings and reboot. Confirm the app-op stays denied and the service refuses access.

Android picks a process's storage view when it starts the process. A later grant does not change it. [ProcessList](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/am/ProcessList.java#1770) gives the `ext_obb_rw` group, 1079, only to processes with a view that can write there. At startup the service looks for that group in `/proc/self/status`. If it is missing and the app-op is still at its default, the service waits up to 10 seconds for the image to allow it. Once it is allowed, the service ends its own process, and [ActivityManager starts the persistent app again](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/am/ActivityManagerService.java#15011) with the right view. All of this happens before it listens for the Mac. A file with the kernel's boot ID limits this to one restart per boot.

If the service still has no access, `obb.list`, `obb.import` and `obb.remove` fail with a code. These are all the codes they use:

| `code` | Meaning |
| --- | --- |
| `locked` | Android is locked. |
| `not_installed` | The package is not installed, or is hidden from the service. |
| `refused` | The service is not allowed as an install source. Allow it, then restart Android. |
| `unavailable` | The service is allowed, but its process started without the access. Restart Android. |
| `app_changed` | The installed app changed during the request or its version differs from the one requested. |

Android 17 makes these checks:

- The [manifest permission](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/res/AndroidManifest.xml#7163) is `signature|appop`. [StorageManagerService](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/StorageManagerService.java#4662) selects `MOUNT_MODE_EXTERNAL_INSTALLER` for `INSTALL_PACKAGES` or an allowed `OP_REQUEST_INSTALL_PACKAGES` for the UID. The service uses the latter. [Settings](https://android.googlesource.com/platform/packages/apps/Settings/+/android-17.0.0_r2/src/com/android/settings/applications/appinfo/ExternalSourcesDetails.java#148) sets that mode. [One-session consent](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/pm/PackageInstallerSession.java#5731) changes only the session. [StorageManagerService](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/StorageManagerService.java#5081) calls `killUid` only when the mode changes away from `allow`. [ActivityManager includes persistent processes](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/ActivityManagerService.java#9891), so revoking access can interrupt the Mac connection.
- [ProcessList](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/am/ProcessList.java#1770) adds `EXT_OBB_RW_GID` and [skips the private storage mount](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/am/ProcessList.java#2486). [Zygote](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/jni/com_android_internal_os_Zygote.cpp#896) binds the installer view at `/storage`. [vold](https://android.googlesource.com/platform/system/vold/+/android-17.0.0_r2/model/EmulatedVolume.cpp#190) gives installers writable OBB directories. [MediaProvider](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/android-17.0.0_r2/src/com/android/providers/media/MediaProvider.java#13188) confines installer access to OBB paths among private directories.
- For a directory created after installation, [StorageManagerService.fixupAppDir](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/StorageManagerService.java#3515) asks [vold](https://android.googlesource.com/platform/system/vold/+/android-17.0.0_r2/Utils.cpp#367) to assign the game's UID and set its default access control list. New files need to inherit that access for the game to read them.
- [player_guest_app](sepolicy/private/player_guest_app.te) uses [app_domain](https://android.googlesource.com/platform/system/sepolicy/+/android-17.0.0_r2/public/te_macros#188). [Platform app rules](https://android.googlesource.com/platform/system/sepolicy/+/android-17.0.0_r2/private/app.te#148) already grant directory and file creation on visible shared storage, including `media_rw_data_file`. [Those permissions](https://android.googlesource.com/platform/system/sepolicy/+/android-17.0.0_r2/public/global_macros#35) include rename and unlink. OBB access needs no new SELinux allow rule.

### List expansion files

`obb.list` takes `package`. It returns `files`, an array of regular `.obb` files directly in `Android/obb/<package>/`. Each entry has a `name` and a 64-bit byte `size`. A missing package directory gives an empty array. The guest skips links, subdirectories and unfinished transfers. It deletes temporary files that no running transfer owns, which a restart can leave behind. Import does the same before it checks the free space.

`free` counts the usable bytes above Android's low storage mark. It never falls below zero. Android defaults to 5% of the volume, capped at 500 MiB.

The Mac checks the set before sending the first file. The new file must fit alongside the old one. For the next file, the Mac counts the space the old file could free. The guest reports this in `allocated` as the smaller of the file's length and its block count times 512 bytes. It reports zero if another hard link exists or it can't confirm the allocation. Older guests omit `allocated`, so the Mac uses the length as an estimate. An open file can keep its blocks after replacement. Android checks the available space again before each copy.

### Import an expansion file

Send the frame followed immediately by exactly `size` raw bytes.

```json
{"v":1,"op":"obb.import","package":"org.example.game","name":"main.12.org.example.game.obb","size":5368709120}
```

Use a single file name with a nonempty stem and the suffix `.obb`. The whole name must fit in 255 UTF-8 bytes. Slash, backslash, NUL and unpaired surrogates are invalid. The size is a non-negative signed 64-bit integer. There is no separate transfer limit. The entire new file must fit in the space that `obb.list` reports as `free`, even when it replaces one. This check does not reserve space.

The guest opens the package directory without following links. It uses that directory handle for file creation, rename and cleanup. The new file belongs to the service. On the primary volume, vold sets the directory's group to `ext_obb_rw` and gives the game access through the inherited ACL. The guest streams to a temporary file in the same directory. It checks the lock before and after each read. After syncing the file it rechecks the package, connection and lock, then renames the file over the destination. A failed stream or rename removes the temporary file and preserves the old expansion. If the reply is lost after rename, use `obb.list` to check the result.

### Remove an expansion file

`obb.remove` takes `package` and `name` with the same rules as import. It deletes one regular file. A missing file, link or directory gives an error. Success carries no extra fields.

### XAPK installer integration

`PackageInspector` reads the game data list when the user opens an XAPK. In `manifest.json`, each `expansions[].file` names the ZIP entry. Its destination is `install_path` if present, otherwise `file`. Without declared expansions, the inspector uses the `.obb` entries in `Android/obb/<package>/`. Shared storage ignores case, so it accepts the folder and the extension in any case and sends the usual spelling. It rejects the archive if:

- a destination is not directly in the folder of the package being installed, or not a valid `.obb` name
- two destinations differ only by case, or one entry is listed twice
- there are more than 1024 game data files

Other files that look like app data are not installed. These are entries under `Android/` and any `.obb` file that is not in the game data list. An APKS or APKM has no such list, so the inspector leaves out all of its game data. The Installer page names them before the install and with its result, and `--inspect` prints them as `leftOut`.

The inspector reads names and sizes only. It does not unpack game data. Loose `.obb` files selected with a plain APK block the install, and the Mac asks for an XAPK instead.

`GuestClient.install` sends the APKs first. If Android refuses them or the user cancels, no game data is sent. After Android confirms the install, `GuestObb.swift` does this:

1. It calls `obb.list`. If Android reports a `versionCode` that differs from the reviewed APK, the Mac discards the copy receipt and stops. If the files cannot all fit in `free`, it stops before the first one.
2. It streams each file with `obb.import`, echoing the 64-bit `versionCode` and last update time (`updated`, in milliseconds since the Unix epoch) when available. The guest checks both before writing and again before replacing the old file. A same-version replacement can change the update time. The Mac holds back the last chunk until the size and checksum match.
3. If a transfer fails or is cancelled, the APKs and the files already copied stay in Android. The Installer page says which file failed and why.

Click **Install Again…** to retry. Before reinstalling the APKs, the Mac checks the installed version and compares Android's last update time with the previous attempt when available. If the app changed or Android cannot confirm the version, the Mac copies every file again. Otherwise it skips only files this Installer entry already copied and Android still lists with the same size. A new install replaces every file, because a file from another archive can have the same name and size.

Android checks the signatures of APKs. Nothing signs game data, so a changed archive can carry a genuine APK with altered data. The Installer page says so above **Install…** or **Install Again…**.

Quitting Emulatte during an install asks first and says what is lost. If the user quits anyway, the Mac closes the connection before it asks Android to shut down, and the guest deletes the unfinished file. If Android is forced to stop instead, the next `obb.list` or `obb.import` for that app deletes it.

### Clipboard

`clipboard.get` and `clipboard.set` are one-shot transfers. `clipboard.watch` is an opt-in event stream for automatic Android-to-Mac sync.

`clipboard.get` requires a single, non-empty `text/plain` item with no URI, intent, intent sender or HTML, not marked sensitive. `clipboard.set` marks the new clip sensitive (`ClipDescription.EXTRA_IS_SENSITIVE`) and confirms the write through its description without reading the text back. As a result, neither `clipboard.get` nor `clipboard.watch` exports text that the Mac set.

Both guest listeners number connections before starting their workers. Once the guest submits a copy to Android, it rejects older requests even if Android fails to confirm the write. It checks for a disconnect immediately before submitting. Send nothing after the request and keep the connection open for the reply. Closing it cannot undo a write Android has already received.

Within one Mac process, manual copies and automatic sync take turns writing to the same engine route. They check that the copy is still current after connecting. A stalled request can delay the next copy until the existing 60-second timeout. Connections from separate processes can still arrive in either order.

During automatic sync the manager keeps the latest pending Mac copy. If it loses the reply after sending a complete request, it skips the retry to avoid overwriting a newer copy.

`clipboard.watch` registers a `ClipboardManager.OnPrimaryClipChangedListener`, which Android 17's `ClipboardService` delivers in the background because the app holds `READ_CLIPBOARD_IN_BACKGROUND`. The listener exists only while a watch connection is open. Send nothing after the request; close the connection to stop.

| `event` | Other fields |
| --- | --- |
| `ready` | none |
| `changed` | `seq`, `text` |
| `disconnected` | none. The watch is over. |

`seq` starts at 1 for each watch connection and increases by 1 for each `changed` event sent.

A clip produces a `changed` event only if all of these hold:

- User 0 is in the foreground and unlocked, both before and after reading the clip. Locking discards pending work. Unlocking snapshots the current clip's timestamp so nothing copied before the watch started or while locked is sent.
- `ClipDescription` has exactly one MIME type (`text/plain`) and does not set `EXTRA_IS_SENSITIVE`. The watch checks `getPrimaryClipDescription()` first, so Mac writes, sensitive clips and non-text clips are skipped without calling `getPrimaryClip()`.
- The clip has one item with non-empty text and no URI, intent, intent sender or HTML.
- The text is at most 1,048,576 UTF-8 bytes (1 MiB). Longer clips are skipped silently without advancing `seq` and without ending the watch; explicit `clipboard.get` can still pull them up to the Mac's 16 MiB reply frame cap.
- Its `ClipDescription.getTimestamp()` differs from the last seen timestamp (when non-zero), which suppresses the duplicate callback Android's text classifier fires after classifying a clip.

Only one `clipboard.watch` can run at a time. A second request gets an error reply with `"code":"busy"` and leaves the active watch untouched. Each frame has a 5-second write deadline, including partial writes. A timeout or loss of access during a write closes the stream. Discard any incomplete frame and reconnect.

### File import

`file.import` streams one file into Downloads. Send exactly `size` bytes after the frame. `size` may be zero.

Only the manager can import files. The declared size must fit in the primary
volume's usable space after subtracting Android's low-storage threshold
and the unwritten bytes of other Downloads imports. Android [defaults to
5% of the volume, capped at 500 MiB](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/os/storage/StorageManager.java#1570).
There is no additional fixed size cap. The guest checks the reserve while
copying and after syncing. Other apps can still consume space during a write.
The guest checks that the primary volume is still the one used for the
insert before writing, setting the file time, publishing and confirming the
name to the Mac. If the volume changes before cleanup, the guest leaves the
pending file for MediaStore to expire. The same row number on the new
volume could belong to another download.

```json
{"v":1,"op":"file.import","name":"photo.jpg","size":1234,"modified":1609556645000}
```

`modified` is an optional integer in milliseconds since the Unix epoch,
like the time in a shared folder entry. The guest accepts zero through
its wall clock at request time, inclusive. Missing, non-integer, negative
and future values leave the normal download time in place.

The Mac sends `modified` only for files that macOS reports as an image or a
movie, and leaves it out if the file has no usable time. Android's [file picker](https://android.googlesource.com/platform/packages/apps/DocumentsUI/+/android-17.0.0_r2/src/com/android/documentsui/RecentsLoader.java#40)
hides files modified more than 45 days ago from Recents. A two-year-old
PDF keeps its import time and appears in Recents. A two-year-old photo
keeps its file time and drops out of Recents. It remains in Downloads
and in galleries that show that folder.

The guest sets the pending file's modification time after writing it.
If storage cannot set the time, the import still completes. Android
[rescans on publication](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/android-17.0.0_r2/src/com/android/providers/media/MediaProvider.java#10292)
and reads the file time in whole seconds. The [photo picker](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/android-17.0.0_r2/src/com/android/providers/media/photopicker/data/ExternalDbFacade.java#108)
uses the capture time when Android can determine it. Without an EXIF time
zone or usable GPS time, [Android infers the offset](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/android-17.0.0_r2/src/com/android/providers/media/scan/ModernMediaScanner.java#1936)
only if the file time is within 24 hours of the capture time read as UTC.
At 24 hours or more, the picker uses the file time.

Downloads and the image or video collection share one row. The guest leaves type
detection to Android. See the [import date check](../../Tests/Lab/README.md#check-import-dates).

`name` must be one file name, not `.` or `..`, without `/` or NUL. The guest prefixes `_` to `.nomedia` and to names that look like MediaStore's `.pending-` or `.trashed-` files.

Android attaches shared storage a moment after the service starts. Until then MediaProvider [refuses the volume](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/android-17.0.0_r2/src/com/android/providers/media/MediaProvider.java#13619). `file.import` and `content.offer` try again every 100 ms for up to 5 seconds, then fail.

The file stays pending under a random name until it is complete. Import and export recheck access on each chunk, including after a blocking read. The reply's `name` is what MediaStore assigned, which may differ from the request. A failed transfer removes the pending entry. `requireConnected` checks the connection just before publishing, but the Mac can still disconnect or cancel right after that check. A disconnect or confirmation error around publishing can still leave the finished file, so check Downloads before retrying.

### Android log

The Mac sends `{"v":1,"op":"diagnostics.log"}` only when someone chooses **Help > Collect Diagnostics…** and selects **Include Android logs with app names, account names and anything apps print**. This option starts off. The guest checks [lock state](#lock-state) before opening the reader, while waiting and before each write. A lock, failed check, disconnect or timeout ends the request. Both sides allow 60 seconds, including time for consent.

Android [remembers a log decision for one minute](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/logcat/LogcatManagerService.java#84). The [prompt can stay open for five minutes](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/logcat/LogAccessDialogActivity.java#57) on a user build. To prevent reuse of a late approval, the guest returns `log_cooldown` while a request runs and for 60 seconds after it ends if the reader confirmed its final size, or 360 seconds if it did not. A retry during that time opens no reader and the bundle omits Android logs. Sleep does not count. The guest stores the boot count and the earliest allowed uptime, marking a request in progress before opening the reader. If the process dies during collection, the six minutes start at restart.

The reader handles light and dark mode changes without restarting. If the read fails or Android destroys the activity before the final callback, the reader sends `-1` as the size to the guest service. The guest discards any chunks and applies the six-minute wait. A completed read of zero bytes still counts as a response.

The first reply is a normal success or error frame. After success, read big-endian `uint32` lengths followed by that many bytes, up to 32 KiB per chunk. A zero length ends the bytes. Require a final success frame before using any of them. An older image returns an unknown operation error. The Mac records the omission and can still save the zip.

The reader asks [logd](https://android.googlesource.com/platform/system/logging/+/refs/tags/android-17.0.0_r2/liblog/logd_reader.cpp#303) once for the last five minutes of main, system and crash. It uses the same local socket and `dumpAndClose` as logcat so consent can take longer than [liblog's five seconds](https://android.googlesource.com/platform/system/logging/+/refs/tags/android-17.0.0_r2/liblog/logd_reader.cpp#42). It keeps the newest 512 KiB of complete [records](https://android.googlesource.com/platform/system/logging/+/refs/tags/android-17.0.0_r2/liblog/include/log/log_read.h#34) in memory. Each UTF-8 line gives UTC time, buffer, process and thread IDs, priority, tag and message. Embedded line breaks become spaces. The reader skips its own UID, so a refusal that leaves only its own logs gives no result.

Only the separate, platform-signed `EmulatteLogReader` app requests [READ_LOGS](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/res/AndroidManifest.xml#6012). Its [privileged permission list](LogReader/privapp-permissions-org.local.emulatte.logreader.xml) ships beside the app on `system_ext`. Android adds the [log group](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/data/etc/platform.xml#63). The security buffer [requires a system UID or GID](https://android.googlesource.com/platform/system/logging/+/refs/tags/android-17.0.0_r2/logd/LogReader.cpp#48).

[Logd](https://android.googlesource.com/platform/system/logging/+/refs/tags/android-17.0.0_r2/logd/LogReader.cpp#254) exempts [UIDs below the app range](https://android.googlesource.com/platform/system/logging/+/refs/tags/android-17.0.0_r2/logd/LogPermissions.cpp#186), readers of only their own logs and events-only reads. System apps with ordinary app UIDs still need consent. [Android 17](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/logcat/LogcatManagerService.java#426) approves instrumented tests, asks the top app and declines other apps. The persistent service runs in the background. It opens the reader on display 0 with a callback for this connection only. The reader checks the launching package and signature. The service checks the reader's signature and callback UID.

The Mac filters the log before preview and writes those same bytes to `android.log`. It skips old continuous logcat files. Along with the usual path, address and secret checks, it drops lines with common account, credential, phone, location and intent fields. It filters package names unless the person also selects them. Unlabelled names, private messages, unusual encodings and secrets split across entries can survive. Review the log before sharing.

### File export

`file.export` sends one document that the user picks in Android:

1. Mac sends `{"v":1,"op":"file.export"}`.
2. The guest opens the system file picker on display 0 for local documents. It rejects URIs from other Android profiles before looking up the name.
3. The guest replies `{"v":1,"ok":true,"name":"..."}` or `{"v":1,"ok":true,"cancelled":true}`.
4. Mac sends a `{"v":1,"op":"file.accept","limit":...}` frame, or closes to cancel.
5. The guest sends chunks as a `uint32` length and up to 1 MiB of data, then a zero length.
6. A final frame reports `ok: true`, or `ok: false` with `error`.

The picker and the Mac's save panel have no deadline. Android can discard the waiting activity and recreate it to deliver the result. If Android removes its task instead, the guest reports cancellation. A failed task lookup leaves the picker open for the next check.

After selection, a private service takes temporary read access to the chosen document. The picker closes before the guest offers a filename. Removing the picker task no longer ends access while the Mac save panel is open. The guest opens the document only after `file.accept`.

Two exports of the same document share one read grant. If Android is still confirming access to that URI, both selections wait for the same callback. The second selection doesn't restart the timer. Either save panel can close first. The service keeps access until the last export of that document closes.

Each service start carries the distinct URIs of the live exports. [Android 17 releases grants for all starts through the given ID](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/ActiveServices.java#2018). The service waits for the next set before releasing the previous one. Closing the last export stops the service. The guest also stops it on process startup because a [persistent app can restart without getting its previous intents back](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/ActiveServices.java#6027). No grant is persisted.

Android can [install the read grants but fail to deliver the service start](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/ActiveServices.java#7106). If the service hasn't acknowledged the current selection after five seconds, the guest retries once. Either callback can confirm that set of files. When the set changes, the guest cancels the old timer and ignores its acknowledgements, even if Android refuses the new start and the guest has to retry it.

If the retry fails or another five seconds pass without a reply, the guest rejects pending selections. It requests access again only if the confirmed exports need a smaller set of files. Rejecting a duplicate doesn't extend the wait. If the service can't confirm access even to the remaining files, the guest stops it and those exports can lose read access.

Closing the connection asks Android to remove only that export's task. If Android refuses, the guest tries again after queued callbacks and when the closed picker next resumes. A lost connection can end the stream without a final frame. Keep the output only after a zero length and `ok: true`.

The reply in step 3 also has `size` if the app that supplies the file gave one. That app can leave it out or get it wrong. After the Mac accepts, the guest checks the length of the opened document. If the stream ends early, the final frame reports a read error. The guest skips this check for streams of unknown length.

`limit` is the most bytes the Mac will take. The Mac uses the larger of half the free space on the destination disk and the free space minus 2 GiB. If the Mac can't read the free space, it leaves `limit` out and takes at most `size`. If there is no `size` either, it closes the connection. The guest stops at a chunk boundary and reports an error rather than go past it. The Mac counts the bytes too. Without `limit`, the guest sends the whole file.

The app that supplies the file can stall any call into it. The guest makes those calls on a separate thread and checks the connection twice a second, so a cancelled export releases its connection and read grant even if the app never answers. The separate thread ends when the app answers or dies.

### Content offer

`content.offer` delivers files just imported with `file.import`, or a piece of plain text, to the package the Mac launched on a given display.

```json
{"v":1,"op":"content.offer","display":2,"package":"com.example.notes","files":["notes.pdf"]}
{"v":1,"op":"content.offer","display":2,"package":"com.example.notes","text":"https://example.com"}
```

`display` must be an available physical display ID from `displays`. `package` must be a valid Android package name of at most 255 characters that is installed. Pass either a non-empty `files` array of single file names returned by `file.import`, or a non-empty `text` string, never both.

The operation requires the same unlocked user-0 state as `file.import`, checked on arrival and again just before `startActivity()`. If Android is [locked](#lock-state), the error reply includes `"code":"locked"`.

The guest cannot check which app is active on the display. If the user switches apps during a drop, Android can bring the requested package back to the front and deliver the content to it. The guest never redirects the drop to the newly visible app.

For `files`, the guest looks up each name in `MediaStore.Downloads` under `Downloads/`, restricted to published (`IS_PENDING = 0`), non-trashed (`IS_TRASHED = 0`) rows owned by `org.local.emulatte.guest`. It reads each row's MIME type, falls back to the file extension when unknown, and normalizes malformed or wildcard values to `application/octet-stream`.

The guest resolves exported `CATEGORY_DEFAULT` activities in `package` using `<queries>` entries for `ACTION_SEND`, `ACTION_SEND_MULTIPLE` and `ACTION_VIEW` (`content` scheme), then starts the matching intent on `display` with `ActivityOptions.setLaunchDisplayId()` and `FLAG_ACTIVITY_NEW_TASK`:

- `text`: `ACTION_SEND` with type `text/plain` and `EXTRA_TEXT`.
- One file: `ACTION_SEND` with `EXTRA_STREAM`, `ClipData` and `FLAG_GRANT_READ_URI_PERMISSION` first. If `package` has no exported activity for `ACTION_SEND`, the guest falls back to `ACTION_VIEW` with the content URI as data, the file's MIME type and `FLAG_GRANT_READ_URI_PERMISSION`.
- Multiple files: `ACTION_SEND_MULTIPLE` with `EXTRA_STREAM`, `ClipData` containing every URI and `FLAG_GRANT_READ_URI_PERMISSION`. The intent type is the exact MIME type when all files match, `type/*` when they share a primary type, or `*/*` when mixed. When the common type has a wildcard, the guest checks that the chosen activity matches every distinct file MIME type in the drop.

The guest names the first compatible activity in Android's result order that it has permission to start. This avoids a resolver on a tie. Android grants read access to the activity's UID for the listed URIs. Packages sharing that UID share the grant. The intent requests no write, prefix or persistable grant. Text carries no URI.

If `package` has no accessible exported activity that accepts the content, the guest replies with `"code":"unsupported"` so the Mac can tell the user the files remain in Downloads. Failures other than `unsupported` and `locked` omit `code`.

### Notifications

`notifications.status` reports whether access is granted. `notifications.request` does the same, and also opens the settings screen if it is not. It returns without waiting for the user's choice.

`notifications.watch` fails with code `revoked` if Android denies access. Otherwise it sends frames containing `v`, `ok: true` and `event`.

| `event` | Other fields |
| --- | --- |
| `ready` | none |
| `posted` | `id`, `package`, `label`, `title`, `text` |
| `removed` | `id` |
| `disconnected` | Optional `code`. The watch is over. |

If the guest detects a loss of access, it sends `disconnected` with code `revoked`. The Mac withdraws mirrored alerts and turns off mirroring for that instance. Restoring the grant alone does not restart it. A disconnect without a code allows the Mac to check access and reconnect. This can happen before Android binds the listener.

An update reuses the notification's random `id`. Send nothing after the request. Close the connection to stop.

A notification is mirrored only if all of these hold:

- It belongs to user 0, has `VISIBILITY_PUBLIC` and is not local-only. Android's default visibility is private, so many notifications will not appear.
- Its channel and any override allow public lock-screen content. It is not suspended, flagged as sensitive or set to no importance.
- It has a title or text. Only `EXTRA_TITLE` and `EXTRA_TEXT` are read.
- It was posted after the watch started and after the latest unlock. There is no backlog.

Locking or switching users removes what was mirrored and pauses new posts. When Android hides a notification, the guest withdraws its mirrored alert and drops any pending update to it.

Use the posted `id` as an opaque token on a separate connection. It is a random UUID for this watch. The Android key, tag and pending intent stay in the guest. Removing the notification or ending the watch invalidates the token.

`notifications.open` sends the current content intent on the app window's `display`. The guest checks that `package` matches the post. If the post has no content intent, the guest runs `launch` for the supplied launcher activity. After a successful click, the listener [cancels clearable auto-cancel posts](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/android/service/notification/NotificationListenerService.java#762). Android reports removal through the watch.

[SystemUI sends the notification intent](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/phone/StatusBarNotificationActivityStarter.java#628) with [a caller display and a background start opt-in](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/packages/SystemUI/src/com/android/systemui/statusbar/phone/ActivityStarterUtils.kt#40). The guest sets both the caller and launch display to the app's display. It [sends without a context](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/core/java/android/app/PendingIntent.java#1109) so the service's display cannot replace the caller display.

The guest opts in for this send with `MODE_BACKGROUND_ACTIVITY_START_ALLOW_ALWAYS`. [Android 17 checks the sender's existing background start permission](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/wm/BackgroundActivityStartController.java#1576) in this mode.

`notifications.dismiss` asks Android to cancel a clearable notification. Ongoing notifications stay. Cancelling a group summary also [cancels the rest of its group](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/notification/NotificationManagerService.java#11152). The guest refuses if the group holds a notification that this watch has not sent, because the person would lose one they never saw. The same rule covers auto-cancel after a click. Both operations require an unlocked guest. A lock invalidates the token, so the Mac never retries a click after unlock.

| `code` | Meaning |
| --- | --- |
| `locked` | Android is locked. |
| `stale` | No live watch has that ID, or the public post is gone. |
| `refused` | The ID is malformed, the package differs, the post is ongoing, its group holds a notification the Mac was not sent, or Android refuses the action. |

The guest removes control characters, direction overrides and other invisible formatting, apart from the two joiners. It then cuts the label to 128 UTF-16 units, the title to 256 and the text to 1,024. Only the text can have line breaks.

One app can have 50 alerts mirrored at a time, which is also Android's own limit, and all apps together 500. The guest leaves out new alerts past that. An app can send 20 posts or updates at once and then one a second. The rest wait, and only the newest version of each goes out. Removals never wait.

### Mac folder

`folder.attach` reverses the request direction. The Mac connects and describes the root:

```json
{"v":1,"op":"folder.attach","root":{"id":"...","name":"Projects","directory":true,"size":0,"modified":0,"writable":true}}
```

After `{"v":1,"ok":true}`, the guest sends request frames with `v` and `op`. The Mac answers each with `v` and `ok: true`, or `ok: false` with `error`, which fails that operation only. One operation is outstanding at a time, because replies carry no ID to tell two apart. Frames in both directions are at most 1 MiB.

| Guest `op` | Request fields | Mac success reply |
| --- | --- | --- |
| `stat` | `id` | `entry` |
| `list` | `id` | one `entry` frame per child, then `done: true` |
| `child` | `parent`, `id` | boolean `child` |
| `create` | `parent`, `name`, `directory` | `entry` |
| `open` | `id`, `mode` of `r`, `rw` or `wa` | `handle` |
| `prepare` | `id`, `mode` of `w`, `wt` or `rwt` | pending `handle` |
| `truncate` | pending `handle` | no extra fields |
| `size` | `handle` | `size` |
| `read` | `handle`, `offset`, `size` | `size`, followed by that many raw bytes |
| `write` | `handle`, `offset`, `size`, followed by raw bytes | `size` written |
| `sync` | `handle`, optional `confirm` | optional `receipt` |
| `close` | `handle`, optional `confirm` | optional `receipt` |
| `abandon` | `handle` | no extra fields |

An entry is `{id, name, directory, size, modified, writable}`, with `modified` in milliseconds since the epoch. Each read or write chunk is at most 1 MiB.

The guest creates Android's proxy descriptor before it asks the Mac to open the file. Android's kernel [queues the release of a closed file](https://android.googlesource.com/kernel/common/+/refs/heads/android16-6.12/fs/fuse/file.c#104) ahead of the lookup of the new proxy, and the guest handles both in that order. An app that saves a file, closes it and opens it again at once therefore usually finds its save on the Mac. The kernel [passes on a limited number of releases at a time](https://android.googlesource.com/kernel/common/+/refs/heads/android16-6.12/fs/fuse/dev.c#343), and [Android sets that to 32](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/libappfuse/FuseBuffer.cc#259). With more of them waiting the new lookup can come first. Then the open waits for the app's own save, as described below.

For a truncating open, `prepare` leaves the file intact. The pending handle reports zero size and accepts no data operations. After checking access again, the guest sends `truncate` once. The Mac rechecks the file identity before clearing it. Closing an unconfirmed handle preserves the original contents.

For a nonempty file, `truncate` starts a draft in a temporary directory on the same volume. The Mac replaces the original at `sync` or `close`. Until then, an app that reads the file sees the new contents as far as they go, and Android's listing gives their size and date. If they are dropped, that app gets an error and finds the original when it opens the file again. A file that was empty has nothing to keep, so its new contents go straight into it. So do edits with `rw` or `wa`.

Replacing a nonempty file requires an atomic swap. If the volume reports that it lacks this operation, `truncate` fails before the guest receives a writable descriptor. Otherwise the Mac attempts `RENAME_SWAP` at `sync` or `close`. If the swap fails, the Mac discards the draft and leaves the shared name in place. It never retries with a plain rename. If the drive can't swap files, Emulatte warns the person on the Mac to save under another name. Sharing continues.

For a drive that lacks this operation, the Mac replies to `truncate`, `sync` or `close` with `"code":"swapUnavailable"` and no receipt. The reply includes no Mac path. At `truncate` the provider closes the unused proxy and throws `FileNotFoundException` with “This Mac file can’t be replaced. Save under a new name.” A refusal at `sync` returns `EIO`. Older guests treat this code as an ordinary file error.

After a refused `truncate`, the provider sends `close` because it never registered a save. After a failed `sync`, it sends `abandon`. If the Mac refuses the swap during `close` itself, the provider's release callback can't return that error to the Android app. The Mac warning may be the only sign that the save failed.

The guest asks for confirmation with `"confirm":true` on `sync` and `close`. Only a successful replacement gets a fresh `receipt` string. Before sending another request, the guest returns that string in a single frame such as `{"v":1,"receipt":"8D95F576-A56F-4947-88C7-8A6356FF65DA"}`. This frame has no `op` and gets no reply. Closing after a successful `sync` does not replace the file again.

The Mac allows 60 seconds of awake time to send the receipt and read the confirmation. It cancels the timer when the exchange ends. An idle share can stay connected indefinitely. Requests without `confirm` have no receipt timer.

After confirmation, the Mac normally removes the old file. If an editor changed it through an open handle, Emulatte tries to keep those edits. If removal fails, the previous version can also remain in temporary storage. In either case the Mac warns the person, shows any verified location and continues sharing.

If a Mac save overlaps the swap, the Mac restores the original only if it can identify both files and the new file is unchanged. Otherwise it leaves the files in place. The Mac warning shows the temporary folder when Emulatte can verify its location. The guest gets a file error without a receipt or a Mac path.

If the old file loses its temporary name after a swap, the Mac can still copy from the open descriptor. It does this only when it detects an edit or the reply fails. If another file occupies the temporary name, the Mac tries a fresh temporary directory and leaves the other file alone.

If the reply fails or the confirmation is missing or invalid, the share ends and the new file stays in place. The Mac tries to keep the old file in temporary storage. It shows the location if it can verify it and reports when it couldn't keep the old file. Neither path goes over the wire. An older Mac ignores `confirm`, so the guest sends no confirmation. With an older guest, the Mac can detect a failed write but cannot tell whether the guest read a reply that the socket accepted.

`abandon` closes a handle without saving. If this handle emptied the file, the Mac drops the new contents and keeps the original. It refuses only a handle that it does not know. A failed write or `sync` is final for its handle, on both sides. That includes one that the guest refuses, because Android is locked or the app cancelled its open, and that the Mac never hears of. Later writes and `sync` on that handle fail. When the app closes it, the guest sends `abandon` if the handle has emptied a file and not saved it since. For any other handle it sends `close`, which has nothing to save there.

The rule does not cover these cases:

- An app that Android stops or kills in the middle of a save. Android closes its files, which looks the same as an app that has finished.
- An app that stops early after a failed read, or for a reason of its own, without a failed write or `sync`.
- Edits with `rw` or `wa` and files that were empty. They keep the part that was written.

While one handle is replacing a file, no other can write to it. A second writer would lose its edits if the first one gave up. The Mac answers its `open`, `prepare`, `truncate`, `write` or `sync` with `"code":"busy"`. The app that opens the file gets a `FileNotFoundException`, the only error that Android expects from an open, with the text "This Mac file is still being saved. Try again when that has finished." An app that already had the file open for writing gets `EBUSY` from its next write.

The same app can reopen a file before Android delivers its previous close. The new open waits up to 2 seconds for that save to end. If the Mac saved the file, the guest retries the open. If the save failed or Android abandoned it, the guest refuses a waiting `w`, `wt` or `rwt` open. Even closing that new descriptor without writing could otherwise erase a Mac edit. The app can still reopen the file for an in-place edit or start a new save after checking the file.

Up to 4 opens wait at once, because each holds one of the 15 threads that serve all calls from apps, and up to 2 of them for one app. Any more get the error at once, and so does another app. Cancelling the open ends the wait. An app that still has the file open for the save, or has passed it to another process, gets the error after the wait. From then on its opens of that file fail at once, until that save ends. If none of its other saves has ended during the wait either, the same goes for those. Otherwise three in a row could take longer than the 5 seconds. If one has ended, the Mac is only slow, and the app's other opens still wait.

A Mac app from before `abandon` cannot read the request and ends the share, which drops every unfinished save in it. This happens only after a failed save. The guest cannot tell whether the file was empty before, so it can happen for a new file too. The originals are safe. The Mac app's library then says that the folder is no longer shared, and the person has to share it again.

`busy` and `abandon` arrived together. A Mac app without `busy` can let a second writer join a save, so both writers can lose their changes. A guest without `abandon` cannot tell the Mac about a write that failed on Android alone. In that case a partial save can replace the original.

In Android's file picker the root is called "Mac". Apps can browse, read, write and create files and folders, subject to the Mac's permissions. Rename, delete, move and copy operations are not provided. Only one Mac folder can be shared at a time, and it stays shared until the connection closes. Locking hides it and blocks access, apart from closing open handles.

An app sees a file error once it reaches one of these limits:

- The guest budgets an eighth of the service's heap for file buffers. On a 192 MiB heap that allows 96 open files per app and 192 in total. On a [256 MiB heap](../Image/README.md#java-heap-by-guest-memory) it allows 128 per app and 256 in total. Older guests allow 64 per app and 128 in total.
- At startup, Emulatte tries to raise its open-file limit to 10,240. The Mac reserves up to half its allowance for shared files and temporary copies. If the process keeps Finder's limit of 256, the Mac can refuse a new open at 128 even when Android has room. Existing files stay open.
- 125,000 files and folders created by one app during one share.
- 250,000 files and folders that the Mac has given an ID during one share. Listing a folder with more fails instead of leaving some out.
- A write that ends past what the disk could hold with every gap in the file filled in.

Android [keeps a 128 KiB buffer for each open file](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/com/android/internal/os/FuseAppLoop.java#355) until the app closes it, even if the Mac has disconnected. The guest counts each file before Android creates its descriptor. Starting a new share does not reset the count.

Android serves these files from a loop on a thread in the service. The loop [ends when its last file closes](https://android.googlesource.com/platform/system/core/+/refs/tags/android-17.0.0_r2/libappfuse/FuseBridgeLoop.cc#165), and also if it cannot read a request or write an answer. In that case Android [drops the buffers](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/com/android/internal/os/FuseAppLoop.java#90) and never calls `onRelease` for the files that are still open. The guest supplies the thread, so it sees the loop end. It lets the writes and closes that already arrived finish, stops counting the files that are left and closes them on the Mac. Apps that still hold one get an error from it.

For an unfinished replacement, the guest sends `abandon` so the original stays intact. Until then the Mac answers `busy` to other writers. The app that lost the save waits as it would for its own late close. If Android loses a close before it reaches the service, the new contents are lost with it.

Supplying the thread needs a hidden call, `android.os.storage.StorageManager.openProxyFileDescriptor(int, ProxyFileDescriptorCallback, Handler, ThreadFactory)`. Android [allows hidden calls to any app signed with the platform key](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/content/pm/ApplicationInfo.java#2629). [Android.bp](Android.bp) signs the service with it (`certificate: "platform"`), and `platform_apis: true` lets the build compile against such calls. If the call is missing or Android denies access, the service logs one warning and uses the public overload. Files still open and close, but a broken loop leaves its files counted until the service restarts. The [lab steps](../../Tests/Lab/guest-limits.md) check the call on a real guest.

If the Mac cannot quarantine or register a new file or folder, it removes it again.

### Text input

Emulatte Keyboard is the image's only input method. It has no keyboard to show. A Mac window attaches to it for one display. What the user types on the Mac then reaches the app through Android's `InputConnection`, as text from any Android keyboard does. The Mac's layout, dead keys, input methods, emoji picker and dictation decide the text. Android's key character map plays no part.

`text.attach` takes `port`, the display's physical port as `displays` reports it, from 0 to 15. The first frame back is `ready`. After that the guest sends events and the Mac sends operations on the same connection until either side closes it. Several windows can attach, to one port or to different ones. A session only hears about, and only types into, the editor on its own port.

```json
{"v":1,"op":"text.attach","port":3}
```

Events carry `v`, `ok: true` and `event`.

| `event` | Other fields |
| --- | --- |
| `ready` | none |
| `editor` | `display`, `package`, `inputType`, `imeOptions`, `password`, `restart`, optional `action` |
| `idle` | optional `password`. No editor on this display takes text from the Mac. |
| `caret` | `rect` as `[left, top, right, bottom]` and `size` as `[width, height]`, or neither |
| `applied` | `seq` |
| `busy` | none. The app has yet to run an operation from a second ago or longer. |
| `moved` | `seq`, `composing` |

Operations carry `v`, `op` and `seq`, a number that grows with every operation on the connection. [Order](#order-of-keys-and-text) explains `keys` and `skipped`, which any of them may carry.

| `op` | Other fields | Effect |
| --- | --- | --- |
| `commit` | `text`, optional `replace`, optional `keys`, optional `skipped` | `commitText`. Replaces the composing text if there is some. The caret ends up after the text. |
| `compose` | `text`, optional `selection` as `[start, end]`, optional `replace`, optional `keys`, optional `skipped` | `setComposingText`. An empty `text` removes the composing text. |
| `finish` | optional `settle`, optional `suffix`, optional `keys`, optional `skipped` | `finishComposingText`. With `settle`, only once input has settled. |
| `delete` | `before`, optional `keys`, optional `skipped` | `deleteSurroundingText(before, 0)` |
| `action` | `id`, optional `keys`, optional `skipped` | `performEditorAction` |
| `key` | `code`, optional `meta`, optional `keys`, optional `skipped` | `sendKeyEvent`, down then up, as a virtual keyboard |

Offsets and lengths are UTF-16 units. `text` holds at most 16,384 of them and may be empty. The guest answers each operation with `applied` once the app has run it. It also answers for one it dropped because the editor had gone or Android was locked. There are no error replies after `ready`. A frame the guest cannot read ends the session.

**Editors.** `editor` says that an editor on the session's display took input. `display` is Android's ID for the display. `inputType` and `imeOptions` are the raw `EditorInfo` values. `password` is true for the four password input types, including the visible one. `action` appears only when the editor labels its own Return key, and holds that action's ID. `restart` means the same editor started over because the app changed its text. The composing text is then ordinary text. A session that attaches while an editor has input gets `editor` straight away, and otherwise `idle`.

The guest reports no editor, and the Mac keeps using raw keys, in these cases:

- The focused view is not a text editor. It gave no input connection of its own, or its input type is `TYPE_NULL`. Games and terminals ask for raw keys this way. Android offers a fallback connection for a view without one, and the guest does not type into it.
- Android is locked, under the rule in [Lock state](#lock-state).
- The field is a password in `com.android.systemui` or `com.android.settings`. That covers the screen lock password or PIN where it is chosen, confirmed and entered. The lock screen also appears before this service starts, when only the raw keyboard works. A raw key types what Android's key map says and the session types what the Mac's layout says. Typing one secret both ways could lock a user out, so the lock credential always uses raw keys. `idle` then carries `password` set to true, so that the Mac can guard the keys.
- Another input method is selected.

`idle` also carries `password` on port 0 while the lock screen shows and Android has a password, PIN or pattern. A PIN pad is no editor, so the guest asks Android for the lock state when the screen turns on or off and when the user unlocks. This is the one thing the Mac hears about input while Android is locked. After a restart of Android, this service does not run before the first unlock. The Mac hears nothing then.

The guest knows an editor's display only because Android puts the input method on that display, which it does where the display's IME policy is local. Editors also report their caret only to an input method on their own display. [The image](../Image/keyboard/README.md) sets that for every port. Where it is missing, Android keeps the input method on display 0, the guest reports every editor on port 0, and app windows on the Mac keep using raw keys.

**Caret.** `rect` is the caret in pixels of the unrotated display, with y running down. `size` is that display's size, so the Mac can place the caret even while a resize is on its way. The guest asks the editor for `CursorAnchorInfo` updates. An editor that has no caret to report sends `caret` without `rect`, and one that does not support the request sends nothing.

**Replacing text.** `replace` asks for that many units before the caret to be deleted first. macOS needs this to swap a held letter for its accented form and to correct dictated words. The guest only deletes text that this display's sessions typed, and only while the editor's own selection reports agree that it still sits before the caret. `TextInputTracker` works that out from `onUpdateSelection` alone. An editor that says where its caret is when input starts counts as one that reports. If such an editor has not confirmed the typing 500 ms after it, or 100 ms after the app has run it, it turned the typing down. A field that takes digits only does that with a letter, and a full field with anything. The guest then deletes nothing, because what stands before the caret was there before. If something else moved the caret, the guest deletes nothing, types the new text and sends `moved`. It also sends `moved` when the caret moves for any other reason while the Mac's typing is before it. `seq` is the last operation applied at that point. Typing from later operations went in at the new caret. `composing` says whether the editor still has composing text.

**Composing.** In `compose`, `selection` is the part of the text that the Mac's input method has selected. A range becomes a highlight on that clause. A caret inside the text is placed with `setSelection` when the guest knows where the text starts. The default is a caret after the text. When a window closes, the guest finishes its composing text before the next window types. The Mac can send `finish` and then `commit` to restore the end of a word. The guest keeps those queued edits together on the same port. A key, a request to wait for the editor, a deletion or an editor action keeps its place.

When the Mac reopens part of a word, it keeps the remaining letters until composition ends. A `finish` with `suffix: true` tells the guest that the next plain commit restores those letters. With `false`, the next commit is new typing and waits its turn. This matters when two windows share an editor. The guest keeps a closing word together without moving it past a key or a request to settle. If the other window has already started composing, the guest restores its candidate in the same edit. Older guests ignore the flag. For older Macs that omit it, the guest treats the first plain commit after a finish as part of the word.

**Keys.** `key` takes an Android key code and `KeyEvent` meta state bits for Shift, Alt, Control and Meta. The Mac uses it only for commands that arrive without a key press, such as dictation's "new line". Keys the user presses still travel through the engine's keyboard.

#### Order of keys and text

Text reaches the app through its `InputConnection` and a pressed key through the engine's keyboard. Left alone, either can overtake the other. Backspace then a letter could delete the letter.

Android shows every key from a keyboard to the input method before the app's views get it, and holds the key until the input method answers (`ViewRootImpl.ImeInputStage`, `InputMethodManager.dispatchInputEvent`). So the input method sees both kinds pass, and it keeps them in order. The Mac's `KeyGate` and the guest's `TextInputOrder` do it together.

- **Text, then a key.** The Mac holds the key until `applied` covers the text before it. The guest sends `applied` only after a call to the editor that waits for its answer. The app runs calls in the order they were made, so by then it has run the text.
- **Text, then a click.** A click in the window waits like a key, so that the text lands in the field it was typed into. Without text on its way it goes at once. Scrolling and the fingers of game controls never wait.
- **A key, then text.** The operation names the keys that the Mac sent since its last operation. `keys` holds the engine's key codes, oldest first and negative for a release, at most 32. `skipped` counts older ones left out. The guest holds the operation until it has seen those keys pass and answered them. It then waits for three more answers from the editor before it types. After the first the app has handed the key to its views. After the third it has also acted on a change of editor that the key caused, as Tab does. If the answer shows that the app closed the connection, the guest waits for the next editor.
- **Has input settled?** A `finish` with `settle` set to true waits as after a key, even if it names none. So the change of editor that a key, a click or an editor action caused reaches the Mac before that `applied` does. A guest that does not know `settle` answers sooner.
- **Modifiers.** Control, Shift, Alt, Caps Lock and Meta change nothing about what an operation types. They wait for nothing and are not named.

The guest remembers which field had focus when it read a complete operation. If another field takes over before delivery, the guest drops the edit and still sends `applied`. Restarting the same editor on the same display keeps queued edits. Input that follows a raw key, an explicit `settle` or an accepted editor action or virtual key can follow focus. A command still waiting for its turn cannot move the edits behind it.

Once a composition starts, its updates, final commit and any suffix stay with that field. If focus moves before the word is complete, the guest drops the remaining edits and replies in sequence. Android may already have kept part of the word in the original field. New typing goes to the new field. For an unrelated edit that first arrives after a focus change, the guest cannot tell which field the Mac intended.

Sending the keys through `key` instead would not work. `BaseInputConnection.sendKeyEvent` posts the key to the app as a separate message (`ViewRootImpl.dispatchKeyFromIme`), so a commit that was already queued would run before it.

Limits:

- The guest waits 100 ms for a named key it has not seen. Android does not show the input method every key. The system takes some, and an app can take a key in `onKeyPreIme`. The guest then asks the editor once more, which a busy app answers only after it has handed over a waiting key, and goes on. Android gives an app one key at a time and holds the next until the app has finished with the last (`InputDispatcher::shouldWaitToSendKeyLocked`). So the 100 ms start over when another key passes, and when the app took 10 ms or longer over that last answer. They start over at most once for each key that is due.
- A key can also pass after the guest gave up on it. The guest expects such a key before those that the next operation names, so that it does not stand in for the same key pressed again. If only the named ones have passed, the guest waits out the 100 ms once more and goes on. After two such operations it stops expecting the late key. Android gives a key no number, so after several stalls in a row the guest can still take one press for another.
- The guest waits 250 ms for the next editor after a closed connection.
- The Mac stops holding a key after 1 second without `applied`. The order can break then. It takes an app that is stuck for that long. The limit has to be longer than the guest's own waits above.
- The Mac gives up a session that leaves an operation unanswered for 5 seconds. Keys are then raw again, and a letter is what Android's layout says. An app that hangs must not cause that, so the guest sends `busy` every second while it waits for one, and each `busy` starts the 5 seconds over. The text reaches the app when it recovers.
- The wait for an answer is Android's, two seconds. It happens on a thread of its own, so a stuck app delays `applied` and not the rest of the guest service.
- An editor that runs its `InputConnection` on a thread of its own decides the order behind that thread itself. Chromium does that. It answers `getCursorCapsMode` only after its UI thread and the page have caught up (`ThreadedInputConnection.requestAndWaitForTextInputState`), which is why the guest waits with that call. Whether a web page then sees keys and text in order needs a device.
- A key that goes out in the moment an editor takes or loses input may not be named.

**What the Mac receives.** The guest sends the editor's package, input type, IME options and action ID, the display ID, the caret rectangle, `seq` numbers and the two flags above. It never reads or sends an editor's text. It does not call `getTextBeforeCursor`, `getSurroundingText`, `getExtractedText` or `getSelectedText`. It calls `getCursorCapsMode` with no mode asked for, which answers 0 whatever the text is, only to wait until the app has caught up. It ignores the text in `EditorInfo` and `CursorAnchorInfo`. It does not send selection offsets or the hint text either. This holds for every field, so nothing about the content of a password field leaves Android. The caret rectangle of a password field does show how far along the field the caret is, which the dots on screen show too.

**Passwords on the Mac.** While `password` is true the Mac types with its keyboard layout alone (`Runtime/Input/LayoutKeys.swift`). The window is then no text view as far as macOS can tell, so there is nothing for an input method, dictation or the emoji picker to work with. None of them sees the password, and dictation has no field to send audio for.

- Every keyboard layout types, also Cyrillic, Greek or Hebrew ones, and dead keys work. A password does not have to be Latin.
- With an input method such as Pinyin selected, the layout under it types.
- The emoji picker and press and hold for accents do not work in a password field. A held key repeats.
- A key, a click or an editor action can move input into a password field, and the Mac hears of the field a moment later. So a letter typed right after one waits on the Mac. The Mac asks with `settle`, and lets the letter go when the guest has answered. Backspace and Forward Delete do not count, and keys that type nothing do not wait.
- If the window loses focus while a letter is waiting, the Mac discards it. Click inside the picture before typing again.
- If the window keeps focus and the answer takes longer than 500 ms, the layout types the letter as into a password field, with secure event input on. Input methods come back with the answer. A click gets 100 ms to reach the app before the Mac asks about it.
- While a letter waits, secure event input is not on yet. A Mac process that watches the keyboard can see it.
- The Mac keeps none of what was typed, so nothing can ask for it back.
- The screen lock password goes through raw keys, but the Mac guards it in the same way while `idle` carries `password`.
- The Mac turns on secure event input for as long as the password field has input, the window is key, the view has the keyboard and the app is in front. Other Mac processes cannot watch the keys then. It gives it back when any of that ends, and when the session to the guest ends. A secure event input that stays on breaks the shortcuts of other apps, so `SecureInput` takes it at most once and the tests walk every way out.

**Trust.** An app controls its editor's type, options and caret, and can change them as often as it likes. The Mac keeps the caret inside the window and treats the numbers as untrusted. The guest drops repeated caret reports and cuts off a session whose Mac has stopped reading 256 events behind. A session's operations can type and press keys in the focused editor, which the engine's keyboard already allows.

#### Checks that need a running guest

On 26 December 2026, text typed on the Mac reached Android's search field and a notes app on a [development image](../../Docs/FirstRun.md#results-from-26-december-2026). In a [later test run](../../Docs/FirstRun.md#third-window-session-on-26-december-2026), Android logged all 23 Mac key presses with no text field focused in Calculator. Calculator ignored digit keys. Markor received text and navigation keys.

For the checks below, use a development build, a Mac layout other than US English, and [Markor, Cromite and SuperTuxKart](../../Docs/FirstRun.md#check-two-windows).

1. **Selection.** `adb shell settings get secure default_input_method` and `adb shell ime list -s` name only `org.local.emulatte.guest/.TextInputService`.
2. **Display.** With a text field focused in an app window, `adb shell dumpsys input_method | grep -E 'mCurDisplayId|mSelectedDisplayId'` shows that app's display ID, not 0. Typing in a second app window moves it.
3. **Ordinary editor.** In a Markor note, letters, digits and symbols match the Mac's layout. Option-E then E gives é. Holding E opens the accent panel at the caret and a digit swaps the letter. The emoji picker opens at the caret and inserts. Arrows, Shift with arrows, Delete, Tab, Command-A, C, V and Z still work. Return makes a new line. Holding a letter that has no accents repeats it.
4. **Return with an action.** In Cromite's address bar Return loads the page. Shift-Return in a chat field does what the app does for a hardware keyboard.
5. **Password field.** An app's or web page's password field takes the Mac's layout, and `adb logcat` shows none of the text. A dead key types its accent. With a Russian or Greek layout the password takes those letters. With Pinyin or Japanese selected, no candidate window opens and the letters of the layout under it are typed. The dictation shortcut and the emoji picker do nothing for the field. While the field has input, `ioreg -l -w 0 | grep SecureInput` shows the app's process ID, and no longer once you click another field, switch to another app, pause Android or close the window. Set an Android screen lock password with a letter that the layouts place differently, such as Z on a German keyboard. Lock and unlock with the same keys, then reboot and unlock again.
6. **WebView.** In Cromite, type into an input and a text area with each item of check 8. The candidate window follows the caret after the page scrolls.
7. **Raw keys.** In SuperTuxKart, held steering keys act for as long as they are held, with a Chinese or Japanese input source selected on the Mac. No accent panel and no candidate window appear. Game controls still fire.
8. **Input methods.** With Pinyin, Japanese and Korean, the open text shows underlined in the Android field and the candidate window sits at the Android caret, also in a resized window and a second app window. Japanese highlights the clause it converts. Space, Return, Escape and the arrows go to the input method while text is open. In a chat app, type a Korean syllable and press Return at once: the syllable arrives before Return does.
9. **Dictation.** Start dictation with a field focused. The words appear, a correction replaces the earlier word, and "new line" breaks the line.
10. **Switching windows.** With text open in one app window, click another app window. The first keeps the text as typed and the second gets none of it. Then switch to a Mac app with Command-Tab and back. Keys do nothing until you click inside the Android window, also while the field still shows its caret. After the click the input method types again.
11. **Lock.** Lock and unlock Android with a field focused. Typing works again without clicking another field.
12. **Recovery.** Run `adb shell am force-stop org.local.emulatte.guest`. Typing continues as raw keys and returns to the input method once the service is back. Pause and resume the VM and type again.
13. **Policy.** `adb logcat | grep 'avc: denied'` shows nothing for `player_guest_app` during these checks.

### Accessibility

VoiceOver and Switch Control use these operations to read Android windows and act on controls. Some banking apps and games refuse to run while an accessibility service is on.

**`a11y.status`** reads no window data and never turns on the service. It returns an Android data disk's `instance` UUID, a permission `revision` UUID, a `revoked` flag and an optional boolean `enabled`. Older guests omit `enabled`. A successful reply means the guest could read the status. `enabled` says whether Android lists this component in `ENABLED_ACCESSIBILITY_SERVICES`. Other services can keep the global accessibility flag on.

An idle bridge normally has `enabled: false` and `revoked: false`. Only the Mac knows whether it has asked yet. If the entry disappears during a live grant, a status read saves the revocation and changes the revision before replying. `revoked: true` blocks automatic reconnection even if a later write puts the entry back. A provider or storage failure gives `unavailable`. The manager asks once for this instance while VoiceOver or Switch Control is running. It remembers a refusal or the revision the user allowed. Only an explicit choice in Emulatte Settings can replace a refusal or an outdated revision.

**`a11y.connect`** requires that revision and a fresh `grant` UUID for this connection. It sends `ready` and can end with `disconnected` or `revoked`. The old session operation is gone. An older guest does not know these operations, so the Mac leaves sharing off. A stale revision fails with code `revoked`. A second session gets `busy`. A request during cleanup waits for it to finish. A storage failure or failure to connect within 10 seconds gives `unavailable`.

The guest records an active session in private device storage, adds `A11yBridge` to `Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES` and sets `ACCESSIBILITY_ENABLED` to 1 if needed. It sends `ready` once Android connects. Both `a11y.watch` and `a11y.action` require the live grant. A missing session or a grant from another connection gives `disabled`.

As soon as the connection, a watch or an action sees the component missing, the guest changes the revision and saves the revocation. A later Settings write that restores the entry cannot revive the grant. The guest also checks on socket loss. After a crash it checks the saved active flag against the list before cleanup. A temporary unbind with the component still listed sends `disconnected` and keeps the revision. The Mac can reconnect. Turning the service on in Android without a session does not keep it on.

On a normal close the guest removes its own entry, then clears the active flag. It sets `ACCESSIBILITY_ENABLED` back to 0 only if it was 0 and no other service is listed. After 5 seconds it asks any remaining connection to disable itself. If the list write fails, the guest keeps the last saved record, asks the service to disable itself and refuses further sessions until its next start.

Android cannot change the list and the guest's own record in one step. An active flag without an entry can mean that someone turned the service off, or that the guest stopped partway through opening or closing a session. The guest cannot tell these apart, so it treats both as a revocation. The same rule applies if an attempt to enable the service fails and the entry is missing during cleanup. After such an interruption the Mac leaves sharing off until the user allows it again in Emulatte Settings, even if nobody changed anything in Android.

Android accepts [only the setting name](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java#3232) as an update condition. The guest checks the list's [change counter](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsProvider/src/com/android/providers/settings/GenerationRegistry.java#120) before reading and after writing. It keeps the revision only if its update changed the list, the result matches and the counter advanced once. A concurrent edit or missing counter requires approval again, even if both writers removed the same entry. A simultaneous edit to another service can still be overwritten.

**`a11y.watch`** streams one display. `display` takes the same IDs as `launch`. Without a session it fails with `code` `disabled`. If Android does not have that display now, `code` is `unavailable`, and the Mac tries again.

| `event` | Other fields |
| --- | --- |
| `ready` | none |
| `snapshot` | `seq`, `roots`, `focus`, `truncated`, `nodes` |
| `announce` | `text`, and `priority` of `low` or `high` |
| `locked` | none. No content follows until Android unlocks. The next event is then a snapshot. |
| `disconnected` | none. The watch is over. |

A snapshot is the whole tree of the display, in pre-order. `roots` has the window nodes, front to back. `focus` is the innermost view with input focus in the focused window, or null. The guest sends one on connection and after a change, and skips it if nothing the Mac would see is different.

Only `id`, `role`, `bounds` and `children` are always there. Flags are left out when false, except `enabled`, which is left out when true.

| Field | Meaning |
| --- | --- |
| `id` | Integer from 1. A view normally keeps its number until pruning. A changed connection or link binding gets a new number. A link also gets a new number when it returns after an absence or a watch restart. Numbers are never reused in a session, even if Android rebinds the service. |
| `previousField` | Optional positive integer. The new focused field gives the node ID it had in the immediately preceding published snapshot on this watch. Only a change to a link binding can produce this hint. |
| `role` | `window`, `group`, `button`, `checkbox`, `switch`, `radio`, `text`, `heading`, `textField`, `textArea`, `image`, `link`, `slider`, `progress`, `popup`, `tab`, `tabs`, `list`, `grid`, `cell`, `scroll`, `dialog`, `menu`, `menuItem`, `toolbar`, `web` or `unknown` |
| `bounds` | `[left, top, right, bottom]` in the display's current orientation. `width` and `height` in `displays` do not rotate. |
| `children` | IDs in traversal order |
| `label` | The content description, else the text of anything but a text role, else the window or pane title. An unnamed field can also take the description or text of its visible label. |
| `value` | The text of a `text`, `heading`, `textField` or `textArea` |
| `hint`, `state`, `help` | Hint, state description and help. Help gives the error first, then the tooltip if different. |
| `error` | The field error from `getError()`, without the tooltip. Omitted if blank. Older readers still get the error in `help`. |
| `labeledBy` | Snapshot ID of the single label returned by `getLabeledBy()`. A direct label still takes precedence. Text fields and text areas cannot supply labels. No ID if the label is missing, hidden, pruned, the node itself, in another window or in another embedded hierarchy. |
| `links` | Inline links as `{start, end, action}`. Offsets in `value` count UTF-16 units from zero and exclude `end`. The integer `action` is the matching custom action ID. Ignore any range outside the received value. |
| `roleDescription` | Nonblank localised `AccessibilityNodeInfo.roleDescription` extra on a node advertising `androidx.compose.ui.semantics.id`. Use `role` for the control type. |
| `heading` | Android marks this node as a heading, even if its role is a button or another control. |
| `paneTitle`, `containerTitle` | Android's names for the pane and container, independent of the label. A window title remains a window label. |
| `truncated` | True if the guest shortened a string on this node or omitted a label or action for lack of space. Absent on older guests. |
| `enabled`, `focused`, `selected`, `password`, `expanded` | Booleans. `expanded` is absent if the node does not expand. |
| `checked` | 0, 1 or 2 for mixed. Absent if not checkable. |
| `range` | `min`, `max` and `current`. Absent if Android reports an open or indeterminate range. |
| `rows`, `columns` | On lists, grids and tab bars, if known |
| `row`, `column`, `rowSpan`, `columnSpan` | On items, if known |
| `header` | `row` or `column` on a collection item with that explicit Chromium header role. Ordinary headings and first positions carry no such meaning. |
| `rowHeader`, `columnHeader` | IDs of visible headers in this collection and embedded hierarchy. A direct label takes precedence. Otherwise a single header must cover the item's full range on that axis. |
| `selection` | `[start, end]` in UTF-16 units, on text fields. Sorted, and never past the end of `value`. |
| `live` | `polite` or `assertive` |
| `actions` | Names for `a11y.action`, and custom actions as `{id, label}` |

The guest drops invisible views. It folds away layouts with no text, description, action, focus or other meaning, and moves their children up. The role tables follow Chromium's [Android mapping](https://chromium.googlesource.com/chromium/src/+/ed69ee4fb4099344f5a97223e402094946600fd2/services/accessibility/android/accessibility_node_info_data_wrapper.cc) for ChromeOS. [Compose](https://android.googlesource.com/platform/frameworks/support/+/81a15b38f0c76e5c8f3c242ba72e4bcda1daaa32/compose/ui/ui/src/androidMain/kotlin/androidx/compose/ui/platform/AndroidComposeViewAccessibilityDelegateCompat.android.kt#757) uses localised role descriptions for switches and tabs. The guest checks for the Compose semantics key and a role description. A switch is checkable. A tab reports selection, a click or its position in a collection. Older views can still use the English descriptions.

The optional header fields use existing snapshot IDs. They add no display text or children. The guest skips passwords, editors and `accessibilityDataSensitive` items at both ends of each reference. Android's `getRowTitle()` and `getColumnTitle()` supply strings without node identities. The guest never copies those strings or matches nodes by spelling.

We match column ranges regardless of vertical position, so a table's only column header can apply to cells above it, while HTML searches upwards and to the left. A row header has no header of its own, so “March” does not link to “Month”.

The four additional fields `error`, `labeledBy`, `links` and `roleDescription` are optional. The guest leaves all four off password nodes and never uses a password node as a label source. The two strings each count against the 16 KiB string and 1 MiB snapshot budgets after existing labels, help and actions. If a shortened string would still exceed the remaining budget, the guest omits it and marks the node and snapshot truncated. The label ID refers to one of the nodes in the snapshot. Each link range refers to one action already charged 40 bytes plus its label. The numeric metadata also counts toward the 16 MiB frame limit.

A link that covers all the text keeps the `link` role unless the node is an editor. Links inside a paragraph appear as custom actions named after the linked words. When a range extends beyond the transmitted `value` or either end splits a UTF-16 surrogate pair, the guest omits the range and keeps the action. If no complete ranges remain it omits `links`. The guest checks the text and span range again, then asks [Android to click the refreshed span](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/AccessibilityInteractionController.java#1431). If Android cannot find the link, the request fails.

Editing anywhere in linked text can change the binding, even outside the link.
Moving a span or adding, removing or changing an inline or whole-field link can
also give the field a new ID. If the new node has `"id":18,"previousField":12`,
the Mac may continue typing on 18 only if it was already typing on 12 in that
watch and the same input editor is still active. This never starts typing or
redirects a queued action. Every action on 12 is stale. Older clients can
ignore the hint. Older guests omit it.

Both snapshots must show the same visible, enabled, editable `textField` or
`textArea` with unambiguous input focus. The role, display, Android view and
window IDs, service connection and live keyboard connection must all match.
The guest skips sensitive and masked fields and truncated snapshots. It drops
continuity on a missing field, focus loss, editor restart, lock, rejected
read or write, service rebind or watch restart. An unchanged reread cannot
establish a new editor or trigger a snapshot just to remove the hint. The
guest counts the hint toward the frame limit and omits it before cutting nodes.
The Mac must still stop typing if the input connection changes during delivery.
The guest cannot withdraw bytes the Mac has already received.

An announcement comes from comparing snapshots. The guest sends one when the text of a live region changes, or when a new region appears in a window that was already there. It does not pass on `View.announceForAccessibility()` calls. Those can come from anywhere, including a keyboard that speaks the keys of a password.

**`a11y.action`** acts on a node from the last snapshot of a display. `action` is a name from `actions`, or `{"id": n}` for a custom one.

| `code` | Meaning |
| --- | --- |
| `stale` | The last snapshot has no such node, the view is gone or has moved to another display, or the watch has ended. |
| `refused` | Android returned false, or the view no longer offers the action. A window has no actions, so it always gives this. |
| `disabled` | No session is open. |
| `locked` | Android is locked, or sharing is not allowed. |

`increment` and `decrement` use the view's own step if it has one, or a twentieth of the range. `focus` succeeds if the view already has focus, and moves Android's keyboard to its window either way. `a11yFocus` scrolls the view into sight. Android's own [accessibility focus](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/View.java#15919) works only with touch exploration on. The service does not ask for that, because it would change what a click from the Mac does.

#### What the service can see

The service sets `isAccessibilityTool`, because it exists for people who use VoiceOver or Switch Control. The flag has three effects in Android 17.

- Android [shows it views](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/AccessibilityInteractionController.java#180) that an app marks with `accessibilityDataSensitive`, and those that ignore touches while something covers them. Without the flag VoiceOver would skip those controls. They go to the Mac like any other view.
- Android does not [ask the user to review](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilitySecurityPolicy.java#754) the service in a notification.
- Advanced Protection does not block the service.

The tree of the system display includes the notification shade and other system windows while Android is unlocked. Nothing is sent while it is locked. A window that blocks screenshots is still in the tree, as it is for TalkBack.

Apps can see that a service is on, and its name. Touch exploration, key filtering and gestures stay off, so Android gets the Mac's clicks as they are.

#### Passwords and logs

For a recognised password, the guest sends one bullet for each UTF-16 unit and leaves out the text. It treats a field as a password if Android marks it as one, or if its input type is a password type. The second rule covers a revealed password, because [TextView](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/widget/TextView.java#14272) clears its own flag then. It also covers `textVisiblePassword`, which some apps use to turn off suggestions in ordinary fields. Those fields show bullets too.

Emulatte Keyboard can also identify a password from the [current editor](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/inputmethod/EditorInfo.java#1170). Text, web and number password types count. A keyboard report of `textVisiblePassword` counts only for a focused field with a Chromium role. While no field has focus the guest temporarily masks every Chromium field in the candidate windows. The bridge discards a read if the password type changes on that display. A password restart of the same type requests a new read without rejecting the one in progress. This lets the guest match the restarted editor to its field even on a quiet screen. The usual 100 ms minimum interval between reads still applies.

A keyboard match masks the focused field immediately. If the first unique match for a password editor is a Compose field or reports no input type, the guest saves its ID on the first accepted read. These fields can lose their only password signal before a second read. This also applies when part of the tree was cut, so a stale keyboard report or missing view can cause an ordinary field to stay masked. Moving focus alone cannot give another field the same immediate mark.

For other keyboard matches the guest saves the ID only if the same field has input focus in the same focused window on the keyboard's display on every read for 500 ms, including an uncached reread. Animation events do not restart this wait. A missing sibling does not cancel a match on a field the guest can still see. If the missing view would have shown a second focused field, an ordinary field can stay masked. If the matched field disappears or two fields report focus, the wait starts over on the next unique match.

When accessibility restarts, Android [drops window connections](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/ViewRootImpl.java#13703) and [assigns new IDs](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilityWindowManager.java#1543). Actions and labels use the current window IDs. Each password mark records the service connection, Android window registration, task, [root view ID](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/View.java#12536), embedding parent if present and [source node ID](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/accessibility/AccessibilityNodeInfo.java#1098). The store keeps only numbers.

Within one connection the guest records each window registration that supplied a password. If two windows have a password at the same task and view numbers, both stay masked when they return. A third window can use those numbers for an ordinary control. After a reconnect the registrations change, so the guest masks matches on the remaining numbers for the life of the guest process. This includes a password reported by an earlier read that finishes after the new session starts.

Android [handles a dead window connection internally](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilityWindowManager.java#1314). A [removal event](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilityWindowManager.java#1038) can also mean a live window was covered. The guest does not request [`SET_ACTIVITY_WATCHER`](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/am/ActivityManagerService.java#9150). It would allow observing [process starts and deaths](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/app/ActivityManager.java#1465) so the guest could retire marks once all known processes for an app had ended. It also exposes other apps’ foreground activity and service changes and allows installing an [activity controller](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/ActivityTaskManagerService.java#2795). A death alone cannot identify the owner of a view when several processes share a task.

A read between a focus change and the keyboard report can send clear text. A keyboard-only password can also escape if focus leaves before the first accepted match, or the watch cannot identify one focused field on the keyboard's display. Two consecutive passwords need separate editor reports for both to get immediate marks. Without a new report the second field, or a field recreated with a new ID, needs the full 500 ms confirmation. A restart followed quickly by a move can still mark the wrong field if the next read sees the new focus and the old keyboard.

In simulated timing tests, moving away from a second revealed password within 100 ms (200 ms with a slow keyboard) could leave it unmarked. Replacing a focused field took about 100 ms to match with a fresh keyboard report or 500 ms without one. A new field lost focus before the first read in some trials around 130 ms. These are observations, not deadlines. An unfocused replacement or an editor with an unknown display can remain unrecognised indefinitely.

If a window needs more than 8,192 password marks, the guest hides every field there and keeps the first 8,192 marks. If the total would exceed 65,536 records, the guest replaces the largest set of IDs with one rule to hide all fields in that window. **An old password can reach the Mac if it becomes a plain label without a password signal and its ID was never saved or was dropped at the total limit.**

**A password first seen revealed can still reach the Mac**, especially if the field lacks focus, the app replaces the view, another keyboard is active or the keyboard has yet to report the editor. [Compose](https://android.googlesource.com/platform/frameworks/support/+/81a15b38f0c76e5c8f3c242ba72e4bcda1daaa32/compose/ui/ui/src/androidMain/kotlin/androidx/compose/ui/text/input/TextInputServiceAndroid.android.kt#614) can retain a password keyboard type even after it stops obscuring text. [Chromium](https://chromium.googlesource.com/chromium/src/+/ed69ee4fb4099344f5a97223e402094946600fd2/content/public/android/java/src/org/chromium/content/browser/input/ImeUtils.java#158) can instead report a revealed text password as `textVisiblePassword`.

The guest leaves out the windows of an on-screen keyboard and their popups, because key previews and suggestions show what is typed. Emulatte Keyboard has no window. If someone picks another keyboard in Android, VoiceOver cannot reach its keys, and the Mac's keyboard still types.

For a recognised password field, the Mac gets the secure field role, masked value, selection and standard actions such as focus and set text. The guest omits the field's children, description, related label, heading flag, pane and container titles, hint, state description, error, tooltip and custom actions, including links. Any of these can repeat part of the password, including hints that Android puts in an empty field's text. A password or its child cannot label another field. Live regions skip the field and its children.

Other controls keep their labels and actions. The guest cannot recognise a password that an app copies into a separate, ordinary label.

The code logs no text, description or value from any app. It logs the class name of a failure in the settings code and nothing else.

#### Limits

| Limit | Value | Reason and effect |
| --- | --- | --- |
| Nodes in a snapshot | 2,500 | The largest median read took 1,348 ms at 6,000 views. Scaling to 650 ms and rounding down to 500 gives 2,500. The Mac still accepts 6,000. |
| Depth in a snapshot | 101 | The 100 levels of views that the guest reads, plus the window at depth 1. Folded layouts do not count. |
| One string | 16 KiB of UTF-8 | As much as the Mac keeps. Cut at a whole character. |
| One live announcement | 4 KiB of UTF-8 | Speech cannot be skimmed. The element itself still holds up to 16 KiB. |
| All text in a snapshot | 1 MiB of UTF-8 | Keeps the escaped frame under the Mac's 16 MiB. The last node gets what is left, cut at a whole character, and later nodes are left out. Each custom action counts 40 bytes besides its label. |
| A whole snapshot frame | 16 MiB | The Mac's limit for one frame. The text budget normally keeps a frame well below it. Otherwise the guest leaves out nodes from the end, along with every reference to them. |
| Views read for a snapshot | 2,500 | Counts each root and child request, including duplicates, missing views and wrappers. Reads children in order, one at a time. |
| All accessibility watches | Half the service heap | Covers reads, cached views, action targets, live regions and replies waiting for the Mac. See below. |
| Depth read | 100 | The later steps recurse to this depth. |
| Unanswered call | 5 seconds, once per window | Android's own limit for one call to an app. The guest then stops asking for that window's views, sends what it has and tries again. |
| Snapshot interval | At least 100 ms from the end of one read to the start of the next | Normally the watch rests as long as the last read took, up to 1 second. This keeps animation from occupying more than half the time for reads up to a second. The watch that offered a successful click or custom action can read once after 100 ms, as can the watch for the first confirmed Mac edit on an ordinary input connection. The settled read and later edits keep the normal rest. Only a delivered read counts, excluding sleep and send time. A hung app or a rejected read earns 100 ms. |
| Repeated keyboard changes | 1 second | If reads keep failing for this long after the first rejection, the next retry temporarily masks every field. Other controls remain usable. A slow app or socket can still delay delivery. |
| Settling time | 500 ms | Android sends no event when an animation moves a view. Once events stop for this long, the guest reads the screen again without Android's cache. After a successful click or custom action it also reads without the cache at the next slot and again after 500 ms, even during animation. This catches delayed label changes without an event. |
| Blocked watch write | 5 seconds | The socket timeout applies to each system write. A frame can take longer if the socket keeps accepting some bytes. A failed write ends the watch. A replacement shuts down the old socket immediately. |
| Idle check | 1 second | The longest time an idle watch waits to check for a closed connection, a lock or a removed display. Sharing is also checked just before each snapshot is sent. |
| Service connection | 10 seconds | Then `unavailable`. |
| Service disconnection | 5 seconds | The longest wait before another session may start. |
| Password marks after reconnect | Until the guest process exits | After Android pauses, an app that restarts on a different screen can rarely reuse a password’s numbers. VoiceOver then reads a secure field with bullets. This hides the control’s text. Close the app from Android’s recent apps and reopen it in a fresh task, or restart Android. Stop Sharing preserves marks to protect passwords that are still revealed. |
| Password marks per window | 8,192 | Within a session each window registration of the same password field now counts separately. Previously they shared one mark. Repeated reads still count once. Embedded views share the allowance. On overflow, VoiceOver reads bullets even for ordinary fields in that window. The guest keeps the first 8,192 marks and masks all matches for a saved field that registers again. |
| Numbered views | 100,000 | About 10 MB. Past this, only views in the last snapshot of some display keep their numbers. This does not prune password marks. |
| Password records across windows | 65,536 | Each exact mark or whole-window rule costs one record. If every record already belongs to a different window, the next untracked password makes the guest mask fields in all untracked windows. Buttons and other controls remain readable. |

The guest requests each child in order. In a nested group of 4 to 50
children, it can ask Android to cache siblings after two consecutive leaves.
Both preceding groups must have ended with enough leaves to cover those two
and every remaining child. The guest asks at most once per group, with at
least two children left and room for them in the view budget. Android can
ignore the hint. If a predicted leaf has children, the guest skips further
sibling hints for this window until the next scan. This lets Android fetch
the children of later rows when it reads each row.

Each display has its own snapshot. Android windows on the same display share
the 2,500 view requests and the 2,500 output nodes. A large window at the front
can use either allowance before the guest reaches a window behind it. The Mac
then receives a truncated snapshot. Separate app displays get separate allowances.

All watches share one memory budget, even across a reconnect. The most they can reserve is
`Runtime.maxMemory() / 2`, or 100,663,296 bytes on a 192 MiB heap and 134,217,728
on 256 MiB. These are limits on reservations. Android sets the sizes of Java objects,
prefetches nodes and allocates Binder replies before the service can measure them.
Measure the actual peak with the [lab checks](../../Tests/Lab/guest-limits.md).
The session's numbered views and password records have their own limits above.

A first read reserves 4 MiB for working space plus 8 KiB per possible view,
24,674,304 bytes in all. Four fit in an empty 96 MiB budget, five in 128 MiB.
Later reads reserve at least that much and more if the previous walk and frame
needed it, up to the space left after retained data. Two 34 MiB reads fit in
96 MiB. A smaller screen lowers the next estimate.

Waiting windows keep their last snapshot. A new window gets `ready` and waits
for its first snapshot. While a slow walk or write blocks a large read, smaller
reads can use the space that remains. Once the large read needs only those
newer reads to finish, it stops admitting replacements. If one of them stalls
too, the large read can let another group through. Each time it does, it waits
one more check for the next group to finish. This gives the large read a turn
if the groups eventually finish within a bounded number of checks. A permanent
stall or ever longer delays can still keep it waiting.

Waiters check for a lock, a closed connection and a lost grant at least once
a second. Replacing a watch removes its waiting read immediately. If Android
is already reading, the cancelled call keeps its reservation until it returns.
Older waiters still count it when deciding whether to admit a replacement.
Neither reading nor writing holds the budget lock.

The guest charges 4,096 bytes per view plus four times its parcel size, including
extras and spans. Of that, 1,024 bytes plus twice the parcel size stay charged for
Android's cache until a clear or disconnect. Repeated visits count again.
Android [shares one cache per connection](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/accessibilityservice/AccessibilityService.java#2478).
A click or custom action that succeeds while its window waits makes the queued
read clear the cache on admission. That read can go first if it fits. The
window whose turn it took gets the next turn it can use. If the click leaves
too little room for that window, other reads give it one idle interval (one
second) to finish. Notifications do not restart the wait, and yielding to
an earlier edit does not lengthen it. If the click stalls,
smaller reads can use the remaining space. A replacement watch refreshes
without inheriting priority. The later settled read still runs.

The first confirmed Mac text commit on an ordinary input connection can also
move a read forward. The keyboard must dispatch the edit successfully and
the editor must then accept a request to keep reporting the caret position.
The guest checks that the same editor, display, watch and grant still apply
before claiming the turn. A new field role, embedded window or accessibility
connection ends the old editor’s claim. Moving its window to another display
also ends the claim, even if the keyboard still reports the old connection.
A read that sees the change cancels the old claim even if the guest needs
to retry the read or cannot keep the new targets in memory. After a keyboard
restart, the watch checks the input connection it saw at the start of the
read. A late reply from an older connection cannot take a turn from a click.
The watch checks focus on the views Android returned, even those that did
not fit in the snapshot. A second focused control cancels the claim. For a
password subtree the watch checks only whether it contains focus.

If Android cannot return the focused window’s root or a child on the way
to the field, the watch drops pending edit confirmations. A WebView or
custom control can report focus for itself and its child. The watch keeps
the IDs of the field’s parents so it can tell a missing child from focus
moving to a different control. Once a complete snapshot shows the same
field again, a new commit can still request the first early read. A partial
snapshot never supplies a typing hint.

If the editor goes away while the read waits,
the guest wakes the queue and drops the edit. A click from the current
watch or an ordinary read already due keeps its place. If only the edit
cut short a slow screen's rest, other work waits until that rest ends.
The watch receives only the identity of the input connection.

Some apps accept text without sending an accessibility event. Edits confirmed
before Android starts clearing the cache share one fresh read. If the keyboard
confirms another edit during the clear or later, the watch requests a fresh
read after its usual rest. It drops the request if the editor, focus, watch
or grant changes. Password fields never request these reads.

One action can pass several waiting windows. Only the one that would have
started gets priority automatically. Another window that could have started
can yield once without gaining priority if its reservation and the action
still fit together and no other newer read is using the space. The guest
checks the space again when the window yields, since other windows may
have saved new controls in the meantime. An unchanged read stops competing
as soon as it releases its temporary memory. A second wait protects its turn.
A read that needs the entire budget keeps its place from the first wait.

A click during an admitted clear, walk or write requests a new read.
If a lock, editor change or lack of space prevents delivery, the next attempt
still clears the cache. A screen whose targets cannot grow waits for a change,
the settled read or enough space.
A read that requires fresh data clears the cache even during another walk.
A clear to reclaim memory waits for other live walks to finish. Each clear
starts a new cache generation. Overlapping walks still pay for their own trees
and carry over only the views measured after the clear. A failed clear frees nothing.

A growing screen can borrow free bytes. A lone walker can reclaim old cached
copies even while another window is writing. After the walk it can also clear
its own cached copies for the reply. If another read or write still leaves too
little room for the next view or encoded block, the watch drops the partial
tree and rejoins the queue after the usual rest. It tries once with all the
space left after retained data. This can delay other windows. If the screen
still exceeds that budget, the watch sends the part that fits and sets
`truncated`.

Before sending, the guest drops the tree. It keeps the encoded bytes through the
write, plus 1,024 bytes per snapshot, 320 per action target, 192 per live region,
two per UTF-16 unit in live text, 64 per linked paragraph and eight per offered link.
A SHA-256 digest binds links to the full paragraph, offered ranges, original
Android span IDs and any URLs. Chromium can identify a link by role alone.
For a Chromium link the guest also checks the role, content description, pane
title and number of inline links, even when the label hides the underlying text.
The guest keeps none of the text in the target.
Android 17 [looks up the original span ID](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/text/style/AccessibilityClickableSpan.java#99).
A changed link binding or connection gets a new node number before the guest
resolves focus, children, labels and headers. This retires a queued action even
when all visible text stays the same. If an app reuses every identifier and all
the same data for a different callback, Android cannot tell the two apart.
The previous actions stay active until the new snapshot finishes writing.
If the editor changes at the last check before the write, the guest discards
the new snapshot and clears the typing hint. The previous actions still need
to pass their own checks. Losing access clears them immediately.
The guest then publishes the new targets before checking access again. It drops
them and resets live regions if that check fails. Identical frames still refresh
the targets when an edited value now fits. Each action checks access and the
editor state before and after refreshing the view. It compares the watch, link
ranges, digest and other target fields before acting.
Old and new state both count through delivery. Only growth needs space after delivery.
If that would leave too little room for one read, the watch keeps the old state.
It retries when that growth fits or a new event signals a possibly smaller screen.
After delivery, only the targets, live announcement state and a digest remain.
The guest releases them on lock or close.

The snapshot field `truncated` is true if a limit on nodes, depth, a string, all text, the frame, views read or depth read cut something, or if an app did not answer. A node can also carry its own `truncated` flag. A cut elsewhere in the tree does not set this flag. Do not write a cut `value` back with `setText`. That would lose the rest. The guest refuses `setText` if the last snapshot had only part of the node's text or none of it for lack of space, or if the refreshed text exceeds 16 KiB in UTF-8. It refuses `setText` on a password field if the text has a bullet in it, because that text started from the masked value.

These limits decide how much of a long screen reaches the Mac, not what kind of information does.

An older guest stops at 1,500 nodes, depth 32 and 4 KiB for each string. A newer Mac app shows what it gets. VoiceOver says “incomplete” for each element that the guest shortened. This Mac app keeps everything that a newer guest sends, within its [snapshot budgets](../../Runtime/Accessibility/README.md#snapshot-limits). An older Mac app with those budgets also keeps every node and all text. But it leaves out the links of a text longer than 8,192 UTF-16 units and the rows of a table with more than 1,500. A Mac app from before the budgets has no limits of its own below the 16 MiB frame, so it takes the larger snapshots too, but needs more time and memory for them. The frames have not changed.

#### Android 17 sources

- [SettingsProvider.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java#1994) checks `WRITE_SECURE_SETTINGS` for a secure setting. The [platform manifest](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/res/AndroidManifest.xml#5988) gives that permission the `signature` and `privileged` levels, so it is in the allowlist.
- [AccessibilitySecurityPolicy.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilitySecurityPolicy.java#638) skips a service that does not require `BIND_ACCESSIBILITY_SERVICE`.
- [AccessibilityManagerService.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilityManagerService.java#4499) also writes `ACCESSIBILITY_ENABLED` itself after a service connects or goes away.
- [AccessibilityUserState.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilityUserState.java#441) forgets that a service crashed once it is off, so a later session can connect it again.
- [AccessibilityNodeInfo.refresh](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/accessibility/AccessibilityNodeInfo.java#1398) asks Android for the current node by connection, real window and source ID. The guest recreates that handle for each action and checks the display and IDs again after refresh.
- [AccessibilityCache.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/accessibility/AccessibilityCache.java#212) drops cached nodes only on events that the service receives. That is why it asks for every event type.

The SELinux policy needs no new rule. [service.te](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/public/service.te#68) makes `accessibility_service` an `app_api_service`, which `player_guest_app` can already find. [app.te](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/private/app.te#432) lets apps answer each other over Binder.

#### Device checklist

Use the [guest lab](../../Tests/Lab/guest-limits.md) for timing and memory.
Check the following on Android as well.

1. `a11y.connect` sends `ready`, and both settings are back to their old values after it closes. Try it with no other service on, and with one on.
2. Killing the service process during a session leaves the setting clean after the restart, and the next session connects.
3. A second session gets `busy`, and closing and reopening at once gets `ready`.
4. Turn the service off in Android Settings. Check that the revision changes even if the Mac disconnects first. The old revision must fail after restart. Check that a manual start without a Mac session does not last.
5. Each Mac window gets the tree of its own display, with the right `bounds` after a rotation and a density change.
6. IDs stay the same while a list scrolls, a dialog opens and closes, and the app goes to the back and returns.
7. View, Compose and WebView screens have sensible roles, order and names. Tabs, switches and sliders in Compose need a close look.
8. `focus` is right on a secondary display, including inside a WebView.
9. A password shows as bullets while typing, with "show password" on, and in a WebView. Search the stream for the text.
10. Locking during steady updates sends `locked` and then nothing until the unlock.
11. Every action works on a real control, and `a11yFocus` scrolls an element into sight.
12. Clicks and drags from the Mac behave the same with the session open and closed.
13. An app with constant changes, such as a video player, stays responsive while a watch is open. Measure the time to read a large screen.
14. `logcat` has no app text from the service, and no SELinux denial for `player_guest_app`.

### Clock

`clock.set` sets Android's wall clock, and its time zone if the request has one.

```json
{"v":1,"op":"clock.set","millis":1798070400000,"timezone":"Australia/Brisbane"}
```

`millis` is the time in milliseconds since the epoch, from 2026 to 2099 UTC. `timezone` is an Olson ID that Android knows. A bad value in either field is rejected before anything changes. If Android then refuses the time zone, the error says so and the new time stays.

The engine stops guest time while the VM is paused or the Mac sleeps, and a clock that is behind breaks TLS. Send `clock.set` after each resume or wake. It carries no personal data, so it works while Android is locked. That matters because Android may lock before the Mac wakes.

The guest uses `TimeManager`. The operation turns off Android's automatic time setting and leaves it off. A request with `timezone` does the same to the automatic time zone setting. Two things rule out leaving them on:

- `TimeManager.setManualTime()` returns false while automatic time is on.
- `AlarmManager.setTime()` works, but does not tell the time detector. The detector keeps its last network time relative to elapsed realtime, which also stops during a pause. It can apply that time again when the network changes, and the clock goes back to being behind.

With the setting off, Android no longer corrects the clock from the network. The Mac is the only source. A user can turn the setting back on in Android, and the next `clock.set` turns it off again.

Android does not move a clock that is less than 2 seconds out, but still accepts the request.

### Host state

`host.state` makes Android match the Mac. Every field is optional, and the guest leaves an absent item alone.

```json
{"v":1,"op":"host.state","appearance":"dark","languages":["en-AU","fr-FR"],"hour24":true,"fontScale":1.0,"reduceMotion":true,"increaseContrast":false}
```

| Field | Value | How the guest applies it |
| --- | --- | --- |
| `appearance` | `light` or `dark` | `UiModeManager.setNightMode()`. AOSP locks night mode to holders of `MODIFY_DAY_NIGHT_MODE`. |
| `languages` | non-empty array of BCP 47 tags, preferred first | `IActivityManager.updatePersistentConfigurationWithAttribution()`, the call under Settings' `LocalePicker`. Needs `CHANGE_CONFIGURATION` and `WRITE_SETTINGS`. The tag Android selects for `persist.sys.locale` must fit in 91 UTF-8 bytes. |
| `hour24` | boolean | `Settings.System.TIME_12_24`, then the `TIME_SET` broadcast that tells running apps. The setting needs `WRITE_SETTINGS`. The broadcast is protected, and Android lets a persistent system app send it. |
| `fontScale` | number from 0.85 to 2.0 | The same persistent configuration update as languages. Needs `CHANGE_CONFIGURATION` and `WRITE_SETTINGS`. |
| `reduceMotion` | boolean | `Settings.Global` `window_animation_scale`, `transition_animation_scale` and `animator_duration_scale`, all floats. 0 when on, 1 when off. Needs `WRITE_SECURE_SETTINGS`. |
| `increaseContrast` | boolean | `Settings.Secure` `contrast_level`, a float from -1 to 1, set to 1 when on and 0 when off, and `high_text_contrast_enabled`, set to 1 or 0. Needs `WRITE_SECURE_SETTINGS`. |
| `resume` | array of the six names above | Follow these items again. |

The guest sends language and font scale changes in one configuration update. It reads the live configuration because Android saves both settings together later. Appearance, language and font changes can recreate activities, including a picker or install prompt.

Motion and contrast are each one item over several settings. The guest reads all of them, so a change to any one in Android stops that item. A new value such as half-speed animations or medium contrast counts too. Reduce Motion writes what Android's "Remove animations" switch writes. With `high_text_contrast_enabled` the guest also sets `accessibility_hct_rect_prompt_status` to 2, as Settings does. Without it, Settings turns high contrast text off after a system update and asks the user to choose again. Android 17 also has a `reduce_motion` key, but only among its Wear OS settings, so the guest leaves it alone.

A bad value in any field is rejected before anything changes. The guest writes only what differs from Android's current value. If Android refuses one item, the guest still applies the others and then replies with an error.

The Mac follows each item until the user changes it in Android. The guest remembers what Android reported after its last write. If the current value differs from that, it stops writing the item until a request names it in `resume`. Before the first write, a value that differs from both a new instance's default and the Mac's counts as the user's choice. The defaults are light, `en-US`, no time format, the device's font scale, full motion and standard contrast. The guest notices a change at the next request, so a user who changes a setting and changes it back before then goes unnoticed.

If the guest reads back a third value after a write, it treats that as an Android change and stops following the item. If the old value remains, the guest reports a refusal.

`following` lists the items that are not stopped, including any the request left out. `held` lists the stopped ones:

```json
{"v":1,"ok":true,"following":["appearance","hour24","languages","reduceMotion","increaseContrast"],"held":["fontScale"]}
```

A guest from before motion and contrast ignores the two fields, sends no `held` and rejects a `resume` that names them. The Mac then retries without those names and says the image is too old for them.

`host.state` works while Android is locked. The request holds settings, not content, and the reply holds only item names. That matters because Android may lock before the Mac sends a change.

Android apps can read motion and contrast, and either can hint at a disability. The Mac sends both unless the user switches them off.

The Mac reads `NSWorkspace`'s Reduce Motion and Increase Contrast options. One switch covers both, on by default, and each Android instance keeps its own. The Mac sends the request when the guest first answers, when one of these settings changes, after a resume or wake and when you open the Android Runtime page. macOS has no system-wide font scale, so Emulatte's Text size setting picks 0.85, 1.0, 1.15 or 1.3. A language tag without a region gets the Mac's region. If the first tag names a different region, the Mac keeps it and adds the `rg` extension, as in `en-US-u-rg-dezzzz`. Android's ICU uses that region for some formats, such as the first day of the week and measurement units, but not for the date order.

These platform calls were read in the `android-17.0.0_r2` sources and compiled against Android 17's platform classes. None of this has run on a device. For motion and contrast:

- [SettingsProvider.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java#1686) requires `WRITE_SECURE_SETTINGS` to write a global or [secure](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java#1994) setting, and [lets a platform-signed app read](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java#2521) hidden ones.
- [WindowManagerService.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/WindowManagerService.java#6334) applies a changed animation scale. [UiModeManagerService.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/UiModeManagerService.java#1715) reads the contrast level, and [AccessibilityManagerService.java](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AccessibilityManagerService.java#4551) reads high contrast text.
- Settings' [RemoveAnimationsPreference.kt](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/src/com/android/settings/accessibility/colorandmotion/ui/RemoveAnimationsPreference.kt#154) writes the three scales, and [HighContrastTextMigrationReceiver.java](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/src/com/android/settings/accessibility/HighContrastTextMigrationReceiver.java#101) is what the prompt status stops.

#### Device checklist

None of this has run on Android. A device run must confirm that:

1. The image boots, and no SELinux denial appears for `player_guest_app`.
2. With Reduce Motion on, window, activity and in-app animations stop without restarting apps. Turning it off brings them back.
3. With Increase Contrast on, system colours and text outlines change. Turning it off restores both. Note whether open apps restart.
4. Changing any one animation scale, the colour contrast or "Outline text" in Android stops that item, and the other keeps following. Turning the Mac's switch off and on brings it back.
5. A new instance takes the Mac's values, and one with settings already changed in Android keeps them.
6. An image update on the same data disk leaves high contrast text on.
7. Both arrive while Android is locked.
8. On the Mac, toggling either option in System Settings arrives without relaunching Emulatte, and dark appearance is still detected with Increase Contrast on.

### Location

`location.set` turns Android's location setting on or off for user 0.

```json
{"v":1,"op":"location.set","enabled":false}
```

`enabled` must be `true` or `false`. Android writes [LOCATION_MODE](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/location/injector/SystemSettingsHelper.java#127) for user 0. Off is 0 and on is 3. The guest reads the setting back and reports `refused` on a mismatch. This works while locked and needs no prompt. A user can change it again in Android.

The reply does not wait for provider updates. When a provider [observes the change to off](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/location/provider/LocationProviderManager.java#2793), it [clears the ordinary fine and coarse last locations](https://android.googlesource.com/platform/frameworks/base/+/android-17.0.0_r2/services/core/java/com/android/server/location/provider/LocationProviderManager.java#2956) for that user. This includes the passive provider. Bypass locations survive and can still update. Apps keep positions they already received. A quick off and on can skip the observed off state. The Mac also replaces the engine's real fix with its rough placeholder.

### Shutdown

`shutdown` calls `PowerManager.shutdown(false)` and replies once Android accepts it. The Mac resumes a paused VM before sending it, then waits for the engine to exit.

## Errors and logs

`error` is text for people, not a stable code. Some failures also carry a stable `code` at the top level:

| `code` | Meaning |
| --- | --- |
| `locked` | Android is locked. |
| `log_cooldown` | Wait one minute after a completed Android log request or six minutes after an interrupted one. |
| `not_installed` | The package is not installed, or Android hides it from the service. It mainly hides apps without a launcher activity that the service did not install. |
| `refused` | The guest or Android refused the operation. |
| `aborted` | Android cancelled the installation. |
| `app_changed` | The app changed during a game data request or no longer matches the requested version. |
| `cancelled` | The user cancelled the uninstall in Android. |
| `busy` | Another `clipboard.watch` or accessibility session is already open. From the Mac in a folder share, another handle is replacing the file. |
| `swapUnavailable` | The Mac drive can't swap files in one step. Save under a new name. |
| `unsupported` | No activity in the app accepts the offered content. |
| `unavailable` | Android did not start the accessibility bridge, or must restart before the service can reach expansion files. |
| `disabled` | No accessibility session is open with that grant. |
| `revoked` | Android denied notification access, removed the accessibility bridge or changed the permission revision. |
| `stale` | The notification has expired, or the accessibility element or its view is gone. |

Expected failures can include request values or Android detail, such as a part name, package name, launch exception or installer status message.

Unexpected request failures return `Android could not complete the request.` and log only the exception class. Malformed JSON is not echoed back. Clipboard, import, export and folder paths also hide provider exception details. Listener failures and a failure to open an install prompt log the full exception.

The Mac replaces Android's notification errors with fixed text, and the guest does not pass on or log the Mac's folder errors.

After an error on an ordinary request, the guest discards unread input until EOF or 5 seconds of silence, so the reply is not lost to a connection reset. Once export or folder streaming has begun, a broken stream may just close.

## Limitations

- User 0 only.
- The guest checks the host CID. The Mac app and engine control which clients can connect.
- The service sets no cap on concurrent connections. The listen backlog is 128.
- Installs, pickers and folder operations have no timeout. A stalled Mac can block Android apps using the shared folder until the connection closes.
- Import and export handle one file per connection, with no resume.
- Mirrored notifications support a click and dismissal. They have no action buttons, replies or images.
- Text input never reads an editor's text. A Mac input method cannot reconvert text that was already in the field, and dictation sees only what was typed since the caret last moved.
- Text input needs the editor to report selection changes for `replace` to stay safe. In an editor that never reports them, and does not say where its caret is when input starts, the guest trusts its own count.

## Host tests

Run this from the repository root with JDK 17 or newer on `PATH`.

```sh
sh Tests/GuestService/run.sh
```

It compiles the host tests into a temporary directory, runs them and removes the directory. Small test doubles under `Tests/GuestService/platform` run the Android-facing accessibility code on a host JVM. They cover the wire format, the checks on icon sizes, clock times, time zones, package names and `host.state` fields, the notification and follow rules, the refusals and the list of settings pages, the folder limits per app, how an export is cut off or cancelled, clipboard watch filtering and state, and content offer MIME and intent planning. They also cover the roles, pruning, order, IDs, limits, passwords, timing and encoding of accessibility snapshots. The OBB file tests cover names, replacement, free space, cleanup and removal on the host filesystem. They need no Android device or VM. Check the installer mount, ownership, game access, lock changes and image properties on a running guest.

### Protocol contract

[protocol.json](protocol.json) is the checked source for protocol v1: each operation's fields, error codes, lock rule and events. `Tests/Android/test_protocol_contract.py` compares it with the guest service, the Mac client and the Python test client. `Tests/Android/test_protocol_readme.py` compares it with the tables, examples and codes in this file. Both run with the other Python tests.

To add an operation, add its entry to `protocol.json`, add rows to the operation and lock tables, describe it in a section and run both tests. A new error code also goes in the table under [Errors and logs](#errors-and-logs). A new field in an existing operation needs the same five-line change: edit its entry, edit its row or field table and run both tests. A simple entry takes five lines:

```json
"example.set": {
  "request": {"package": "string", "level?": "integer"},
  "codes": ["locked"],
  "lock": "unlocked"
},
```

A type is `string`, `integer`, `number`, `boolean`, `any` for a value with more than one type, a one item array or an object. `?` after a field name makes it optional. `lock` is `any`, `unlocked`, or `content` for a stream that connects at any time and sends personal data only while unlocked. The `node_rules` on `a11y.watch` describe how to interpret node references and ranges. The other keys are `reply`, `events`, `bytes` and `reply_bytes` for raw bytes, `one_of`, `followups` for later messages from the Mac, `guest_ops` for requests from the guest, whose `codes` come from the Mac, and `matched_text` for error text that a client matches on.

A known mismatch is an expected failure in the tests. Once it is fixed, the run fails with an unexpected success until you delete that finding.

The tests scan source as text.

- They show that each operation has a dispatch case, that each name in the contract appears in a class that case reaches, and that the Mac declares each field in an `Encodable` or `Decodable` struct in a file it sends the operation from, or in a file that declares a type used there.
- They catch a field, event or error code that the guest names and the contract lacks. That check looks at all guest sources at once, so it cannot tell which operation is missing it.
- They cannot show that a name belongs to this operation rather than another in the same files, that the code treats it with the listed type or as optional, or that a lock check runs. The lock rule is compared with the lock table only.
- They say nothing about behaviour on a device. The Python client results are a report, apart from failing on an unknown operation name.

The scans know the ways the code builds and reads frames today. A new helper needs a new pattern in `Tests/Android/protocol_contract.py`.

## Checking a running VM

Run the probe after unlock. Set `RUNTIME` to the developer engine's private socket folder or use the [test starter](../../Tests/Acceptance/README.md#use-an-engine-without-named-sockets) for a disposable release instance. A managed release session has no named sockets. Run these commands from the repository root. `--probe` and `--inspect` work only in development builds.

```sh
Tools/build-macos.sh
build/Emulatte.app/Contents/MacOS/Emulatte --probe "$RUNTIME"
```

This checks `list` and `displays` only. It does not exercise the other operations or show the image's SELinux mode.
