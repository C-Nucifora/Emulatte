# Emulatte

Emulatte runs Android 17 in a virtual machine on Apple silicon Macs. Each Android app opens in its own Mac window with its own Dock icon. The guest is the ARM64 Cuttlefish phone from the Android Open Source Project (AOSP), without Google apps or services. You install apps from APK files. Google Play is not available.

[User guide](Docs/Guide/README.md) · Set up Android, install apps and use them on your Mac.

## State of the project

Emulatte is experimental and has had no release. There is nothing to download, no signing identity and no update feed. You build every part from source.

Save your work before testing windows. During one session, WindowServer crashed and macOS logged out the user. We haven't established the cause.

On 24 and 25 December 2026, on one M3 Pro Mac, we saw the following with development images, which are repacks of a Google CI build of Android 17.

- Android booted under the engine. A second start reached the app list in about 6 seconds, and a first start of a new instance in about 15.
- The Mac app listed the installed apps with their icons and opened each in its own window with its own Dock icon. Closing a window removed the app's task. The app quit cleanly with windows open.
- Installing a plain APK and a split package through the app worked. So did the first-apps guide that fetches F-Droid.
- A Markdown editor, a Chromium-based browser and a 3D kart game ran. All are open source. The game ran at about 60 frames per second.
- Wi-Fi inside Android connected and validated.
- A display resized in place with the patched composer, 17 times without a failure.
- Audio plays, with dropouts when a stream starts. A 30 second tone played without a dropped period.

These are the limits we measured.

- OpenGL ES 3.1 without the Android extension pack, so no geometry shaders, tessellation or texture border clamp
- Vulkan 1.4 through MoltenVK
- All video decoding in software

The guest is 64-bit only, so apps that ship only 32-bit native code do not run.

In [125 launch checks](Tests/Compatibility/README.md#launch-checks-on-27-december-2026), 124 apps showed content for at least 150 ms. A permission prompt can count. Dolphin Emulator crashed on startup. These checks leave gameplay and sound untested.

The release engine also booted two Android 17 images signed with test keys. On the same M3 Pro, five starts with software rendering covered an [update, a manual rollback, confirmation and a restart](Tools/Engine/README.md#test-status). An ad hoc Mac bundle supplied the engine and GPU renderer for two more starts. Android Settings drew on its own display, resized and reopened on a new display. All seven command-line starts reported verified boot.

The [Mac library tests](Docs/FirstRun.md#verified-starts-on-28-december-2026) covered installation, rollback, an update and a restart. The release engine listed 11 apps on each boot. Six more boots checked what happens to device identifiers when opening or repairing a copy. A test program supplied the settings and answers.

On clean hosted Macs, the [packaged app](Docs/FirstRun.md#first-setup-from-the-disk-image) remembered the storage choice, rejected a modified manifest and resumed an interrupted local install. In a separate run it downloaded a signed test package over HTTPS and kept the same instance selected after relaunch. The test files cannot boot. We still need to install a notarised app on a clean Mac, download a real Android image and open an app from its Dock icon.

On 26 December 2026 we ran a development image headless from the command line with `avo-vmm-dev` on the same M3 Pro. An Android app could reach the Mac's LAN address over TCP only with `--allow-local-network`. The Mac's `127.0.0.1` stayed closed and public internet addresses answered either way. Without `--return-free-space`, Android reported about 11 MiB of free blocks and about 0.5 GiB after `sm fstrim`. The Mac got none back. In an earlier run with the flag, the data disk's allocation on the Mac fell from about 700 MiB to 184 MiB. The data we kept was intact. The Mac app passes `--return-free-space` only when the engine lists `return-free-space` and the instance has `returnFreeSpace` turned on. The setting is off by default. The app has no switch for it. A PIN lock blocked clipboard reads and log collection until unlock. Status queries still worked. The guest refused a second log request during the cooldown. We didn't test the full one-minute and six-minute waits.

### 26 December 2026 on a Mac

For the first time, Android started through the packaged app's windows. The [run on an M3 Pro](Docs/FirstRun.md#results-from-26-december-2026) used the developer engine and a development image. It installed a calculator and a notes app from APKs. Both opened in their own windows with their own Dock icons and took touch input. Typing and scrolling worked in the notes app. Resizing and rotating a window changed the app's layout.

We found five faults in this session.

1. On both starts before we installed any apps, **Applications** grew taller than its window when the list arrived. The sidebar and list were off screen. The window looked blank. This stopped after we installed both apps.
2. An instance in an older disk layout showed "No readable record". We couldn't select, rename or remove it.
3. With Android's confirmation behind another window, the Mac said only "Installing app…" and "Waiting for Android display 0…".
4. On the first install Android asked "Allow Emulatte Guest Service to install apps?" even though the image should grant this on first boot.
5. At the default window size the two help paragraphs under **Runtime** in **Android Runtime** sat side by side. The left paragraph was right-aligned.

The [hosted window tests](Tests/UISmoke/README.md) also showed what happens when a covering window closes. Emulatte keeps the last picture visible and discards clicks until Android sends a fresh frame. In one hosted run the window was ready 2.25 seconds after it became the key window.

In three runs on the M3 Pro, Android received the first click 59 to 83 ms after the covering window closed. The driver waited for the window to accept input before clicking. These times include the click itself. The time to the first usable frame on that Mac is still unknown.

A [later test run](Docs/FirstRun.md#third-window-session-on-26-december-2026) on the same Mac removed the older instance through the app. Android logged all 23 Mac key presses in Calculator. Resizing with the aspect ratio locked worked, and a recorded two-tap macro entered "86" four times out of four. Android Settings showed "128 GB total, 60 GB used" on an older 64 GiB disk because Android rounds up the combined size of the system and data filesystems. New instances account for [how Android rounds storage](Docs/Instances.md#android-storage).

On 28 December, a [headless game test](Tests/Lab/README.md#check-game-controls) on the M3 Pro held a joystick while tapping a second control. Android saw both touches, the separate releases and both fingers lifting on simulated focus loss.

The hosted window tests use a simulated guest. These checks still need a Mac running a real Android guest.

- Using VoiceOver to navigate Android apps
- Downloading the Android image on first run
- Playing a game with a physical keyboard or controller and switching Mac windows while a control is held

### Lab runs on 26 December 2026

The first two lab sessions used the developer engine and an Android guest on an M3 Pro with 36 GB of memory and macOS 27.0.1. With the engine built from `f4ca07f8`, the [device suite](Tests/Acceptance/README.md#run-the-device-suite) ran twice. Each run passed 103 checks, skipped 72 and failed none.

All eight apps installed, started, drew a picture and stayed alive for 30 seconds. They were Fossify Calculator, Markor, Binary Eye, Open Camera, Puzzles, App Manager, Cromite and SuperTuxKart. Open Camera stopped at the camera permission prompt. App Manager used a split install. Cromite showed `about:blank` after setup. SuperTuxKart reached the control selector. Its picture changed 93 times in the first 20 seconds. We didn't measure the frame rate.

We saw no crashes, "app not responding" messages, renderer errors or audio errors. Nobody listened to the sound.

Two engines ran side by side with separate runtime folders, adb servers and GPU caches. We saw no interference. We didn't try three.

The first [disk test](Tools/Engine/README.md#free-disk-space) checked a mounted file system. The revised check passed twice. It confirmed clean unmounts and matching file hashes after a cold boot.

The first capture diagnostic failed before its first frame. With a corrected guest, the mirror display delivered frames. The control detected all eight targets and reported zero exposed frames. It counts the expected targets separately. The stream stopped cleanly. Later tests caught password fields in the mirrored picture. [Capture in the app stays off](Docs/Privacy.md#screenshots-and-recording).

In a separate [memory test](Tests/Lab/README.md#memory-results-on-26-december-2026), the engine's median idle footprint was 5,262 MiB with memory return off and 5,201 MiB with it on. Both boots shared the Mac's file cache. One run on one Mac can't tell us what a second guest would cost.

### Evening lab results on 26 December 2026

Each part ran headless on the same M3 Pro with a fresh disposable Android guest, a private runtime folder and a private adb server. The developer engine was built from source.

#### Returning freed disk space

With `--return-free-space`, the engine returned space while Android was idle. It punched the first holes in the data disk 40 to 50 seconds after the test deleted a 2 GiB file, before the test requested maintenance or a trim. The data disk's allocation on the Mac fell from 2,301,824 to 179,428 KiB. The engine punched 2,173,337,600 bytes. A retained file's SHA-256 still matched.

A second run wrote and deleted 64 MiB and kept a 32 MiB file. At 60.2 seconds the engine had punched no holes. At 65.2 seconds it had punched 80,089,088 bytes, with 29 discards and no errors. The hashes matched and Android booted cleanly, including after the test replaced the retained file.

An earlier check failed because it read the counters immediately after deletion. It now polls for up to 120 seconds. The engine frees space only on the data partition. It refused four discards aimed at the metadata partition.

Median idle footprint was 5,271.86 MiB with `--return-free-space` off and 5,210.66 MiB with it on. The option stays off by default pending an investigation into interrupted writes. The app has no switch for it.

#### Lock screen and installs

On these images, choosing **Swipe** in Android Settings left **None** selected. Turning the display off and on brought up no lock screen. Set a PIN, pattern or password to lock Android.

With a PIN set, `install-locked` passed. Android refused the install immediately while locked. It created no session, showed no prompt and installed no package. An install question already open before locking stayed on screen across lock and unlock, and the installer resumed. The test sent the cancel key 24 ms after unlock. It didn't establish whether Android always receives a cancellation that soon.

#### VoiceOver and password fields

A test run with accessibility fixes under review found no readable password in 71 samples across native Android, Compose and WebView fields. When an app restarted in the same process slot, its ordinary field was readable again.

After focus moves through a password field, VoiceOver can read an ordinary field as bullets until the Android window goes away. The guest keeps the password mark until it can tell that the control is a different one. Closing the app from Android's recent apps gives it a fresh task and clears the mark. The test didn't check whether closing and reopening the Mac window alone clears it.

#### What the lab didn't check

The run stopped before the nearly full disk test. Recovery from a full disk, the audio output tap and the password mark lifetime test on the newest guest remain unchecked.

## What you need

To run the Mac side you need an Apple silicon Mac with macOS 15 or later.

| To build | You need |
| --- | --- |
| Mac app | Full Xcode with Swift 6 |
| Engine | Xcode Command Line Tools, Python 3.9 or later and a current stable Rust toolchain |
| GPU renderer | Full Xcode, CMake and Ninja |
| Development Android image | x86-64 Linux, about 40 GB free, Python 3.10 or later and the [tools the repacker lists](Android/Image/remix/README.md#build-on-linux) |

## How the pieces fit

The Mac app starts the engine. The first time, the engine copies eight system images from the image folder into a new instance and makes a blank data disk. Each release has a `disks-<n>` folder inside the instance. Later starts use those disks.

A compatible signed download can update Android in place. You can go back until the app confirms the update. Going back discards any changes you made in Android since the update.

A guest service inside Android answers the app over virtio-vsock. Each Android app you open goes to its own virtual display, which the Mac shows as a window. Android's own screen uses one more display. Up to 15 apps can have a window at once.

Emulatte creates the library window once per process, with a content area of 930 by 620 points. Reopening the library in the same process reuses that window. AppKit saves its frame under `Emulatte.Library`. On a fresh launch without a saved frame, macOS chooses the display. Each Android app window has a separate placement record that includes the display's identity.

In an app window, choose **Window > Always on Top** to keep it above ordinary windows. Choose **Window > Rotate** to switch between portrait and landscape. Android can turn the window back if the app requires one orientation.

| Piece | Source | What it does |
| --- | --- | --- |
| Engine, `avo-vmm` | [Tools/Engine](Tools/Engine/README.md) | The virtual machine monitor. It is [Avo](https://github.com/nizwar/avo)'s engine at a pinned commit with our [patch series](Tools/Engine/patches). |
| GPU renderer | [Tools/Engine](Tools/Engine/README.md#build-the-renderer) | gfxstream and MoltenVK draw Android's graphics with Metal. Without it Android renders in software. |
| Android image | [Android/Image](Android/Image/README.md) | The AOSP product, our settings for it and a patched display composer. |
| Guest service | [Android/GuestService](Android/GuestService/README.md) | A privileged Android system app. It lists, launches and installs apps and carries the sharing features. |
| Mac app | [macOS](macOS), [Runtime](Runtime), [Shared](Shared) | The library, the app windows, input and the launchers in the Dock. |
| Release tooling | [Tools/Release](Tools/Release/README.md) | Packaging, signing, notarising, the disk image and the Android image package. |

There are three ways to make the Android image.

| Way | State |
| --- | --- |
| [Repack a Google CI build](Android/Image/remix/README.md) | For development only. The runs above used it. The image starts adb and uses public test keys. |
| [Re-sign a Google CI build with private keys](Android/Image/release/README.md) | The release engine verified and booted two test releases. The images still need the release checks. |
| [Build from AOSP source](Android/Image/README.md) | The complete image has not been built or booted. AOSP asks for 400 GB of disk and at least 64 GB of RAM. |

## Build and run from source

Use a repacked image only for development. Keep it on an isolated network, put no personal data in it and never distribute it. It saves Android system and app messages on the Mac even when you don't collect diagnostics. Release images leave out that log stream.

1. On the Mac, from the checkout, build the developer engine, the renderer and the app. The repacked image is a `userdebug` build, and the [engine guide](Tools/Engine/README.md#build-the-developer-engine) says to use the developer engine for those.

   ```sh
   Tools/Engine/build-avo-vmm.sh --dev
   Tools/Engine/build-renderer.sh
   Tools/build-macos.sh
   ```

   Without `--dev` the first script builds `build/Engine/avo-vmm`, the release engine. It refuses a repacked image.

2. On x86-64 Linux, from the checkout, repack the image. Choose a work directory outside the repository.

   ```sh
   work="$HOME/emulatte-dev"
   Android/Image/remix/remix.py "$work"
   ```

   The first run downloads about 8.4 GB. The command prints the path of a new `images-17174557-*` folder. Copy the whole folder to the Mac.

3. On the Mac, [check the image folder](Android/Image/verify-images.md). This reads metadata and does not prove that the image boots.

   ```sh
   Android/Image/verify-images.sh /path/to/images-folder
   ```

4. Open the app.

   ```sh
   open build/Emulatte.app
   ```

5. In **Android Runtime**, keep **Local engine**. Set **Engine** to `build/Engine/avo-vmm-dev` and leave **Android public key** empty. Set **Android images** to the copied folder and **GPU renderer** to `build/Renderer`. Keep the suggested 64 GB for **Android storage** and click **Start Android**.

[First run](Docs/FirstRun.md) goes through unlocking, installing apps and sharing. If you use VoiceOver or Switch Control, Emulatte asks before sharing Android text and controls. It remembers your answer for each instance.

Android can use the internet. By default the engine refuses its connections to your local network and to the Mac. To allow the local network for one instance, turn on **Allow Android apps to reach your local network** in **Sharing** while Android runs, then stop and start Android. Apps can then also reach services that listen on the Mac's network addresses. The Mac's `127.0.0.1` stays closed.

To try the release engine, use an image that you [signed with your own keys](Android/Image/release/README.md). Set **Engine** to `build/Engine/avo-vmm` and **Android public key** to the `.avbpubkey` file that the signing tool wrote beside the image folder. Choosing a different folder asks you to set up a new instance. To start fresh from the same folder, choose **Set Up Another Android…** first. Neither engine can start an instance that the other one made.

A development build can also inspect a package without starting a VM. A build signed with Developer ID refuses `--inspect` and `--probe`.

```sh
build/Emulatte.app/Contents/MacOS/Emulatte --inspect /path/to/app.apk
```

In a development build, `--probe <socket-folder>` lists apps and displays. It needs a developer engine or a disposable release instance started with the [test starter](Tests/Acceptance/README.md#use-an-engine-without-named-sockets). A release engine started by Emulatte has no named sockets. Use `--diagnostics <output.zip>` to save [diagnostics](Docs/Privacy.md#diagnostics). Review the archive before sharing it.

## Read more

| Topic | Document |
| --- | --- |
| Contributing and tests | [CONTRIBUTING.md](CONTRIBUTING.md) |
| Sharing, permissions and local data | [Docs/Privacy.md](Docs/Privacy.md) |
| Reporting a vulnerability | [SECURITY.md](SECURITY.md) |
| Licences and source obligations | [Docs/Licences.md](Docs/Licences.md) |
| Display composer | [Android/Image/composer](Android/Image/composer/README.md) |
| Touch and keyboard setup in the image | [input](Android/Image/input/README.md), [keyboard](Android/Image/keyboard/README.md) |
| VoiceOver bridge | [Runtime/Accessibility](Runtime/Accessibility/README.md) |
| Screenshots and recording | [Runtime/Capture](Runtime/Capture/README.md) |
| Game controls | [Runtime/GameControls](Runtime/GameControls/README.md) |
| Instances, updates and going back | [Docs/Instances.md](Docs/Instances.md) |
| Image downloads | [Runtime/ImageStore](Runtime/ImageStore/README.md), [package format](Tools/Release/image-package.md) |
| App updates and launchers | [updates](Tools/Release/updates.md), [launchers](Tools/Release/launchers.md) |
| Checks against a running guest | [Tests/Acceptance](Tests/Acceptance/README.md), [Tests/Compatibility](Tests/Compatibility/README.md) |

## Licence

Emulatte's own code is under the [Apache License 2.0](LICENSE). Reused code keeps its own terms, listed in [NOTICE](NOTICE) and [Docs/Licences.md](Docs/Licences.md). The Android image contains GPL and LGPL software, including the Linux kernel. No binary build has been cleared for distribution.

Android is a trademark of Google LLC.
