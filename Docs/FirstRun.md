# First run on macOS

This guide lists the checks for a first run with an Android image. It records no results of its own. Treat an app's compatibility and performance as **unmeasured** until you have logged them as the last section describes.

You'll need an Apple silicon Mac running macOS 15 or later, the [player and engine](../Tools/Engine/README.md) and an [Android 17 arm64 `user` image](../Android/Image/README.md) with Emulatte Guest Service. Build the image yourself, or download a signed package as described below. Google Play is unavailable.

## Start or connect

Open `build/Emulatte.app` and choose a connection in **Android Runtime**.

### Test a signed download

There is no public image host yet. The app ships with an empty `EmulatteImageManifestURL`
string and an empty `EmulatteImagePublicKeys` array in Info.plist. Set the string to
the HTTPS URL of `manifest.json` and the array to one or more P-256 public keys in PEM
format. Raise `ImageSource.minimumSequence` from 1 before shipping a release that must
reject older packages on a new Mac.

To test a [signed package](../Tools/Release/image-package.md) without editing the bundle,
quit the app and run the executable with both variables set. Use your own HTTPS host.

```sh
EMULATTE_IMAGE_MANIFEST_URL=https://example.invalid/android/manifest.json \
EMULATTE_IMAGE_PUBLIC_KEY="$(cat image-key.pub.pem)" \
build/Emulatte.app/Contents/MacOS/Emulatte
```

Only a development build reads these variables. A copy signed with Developer ID ignores
them, because any program can set them for an app it opens. The override has its own
image store and its own Runtime settings, and the page names the host. Use the same
variables to resume or check for updates. Open **Android Runtime**. Check the download size and free space estimate
before choosing **Download Android**. The estimate covers a fresh install on a volume
that supports sparse files and clones. It excludes filesystem metadata and future
data disk writes. Cancel partway through, relaunch and choose **Download Android**
again. The store reuses saved parts if the server supports range requests.

After import, choose **Start Android**. A development build still needs a local engine.
To use your own images, choose **Choose Image Folder…** instead of downloading.
For an update with identical images, stop Android and choose **Install Update**.
The instance keeps its data disk. If any image changes, the app shows a notice.
It cannot migrate the data disk to the new build.

### Local engine

1. Set **Engine** to `build/Engine/avo-vmm` and **Android images** to the unpacked image folder. Select `build/Renderer` for **GPU renderer** or leave it empty for software rendering.
2. For a new instance, keep the suggested 64 GiB in **New data disk** or enter another positive whole number of GiB. The sparse disk takes up space on the Mac as Android writes to it.
3. Click **Start Android**. Emulatte saves a private snapshot of the images. Check that **Data disk** now shows the capacity as read-only.

### Running engine

Choose the private **Socket folder** containing `control.sock` and `vsock.sock`. Click **Connect**. Use one display manager per VM. **Disconnect** leaves Android running.

### Unlock Android

**Running** means the guest service returned the app list. Android may still show its lock screen. If you launch an app while Android is locked, Emulatte opens **Android System** and keeps the app window waiting. Unlock Android to continue or close the waiting window to cancel. This also works when you start an app from the Dock.

To unlock Android, choose **Window > Show Android System** from an app window, or **Show Android System** in **Android Runtime**. Use the same command to check for prompts if **Waiting for Android** persists.

## Install an app

1. Drop a trusted APK, APKS, APKM or XAPK into **Installer**. Check the package ID, version, **Requested permissions** and **Selected APKs**. Android verifies signatures. An XAPK's OBB files show as **Game data**, and Emulatte copies them into Android after Android confirms the install. A loose OBB file beside an APK is refused, so choose the XAPK that includes it.
2. Click **Install…**. Emulatte opens **Android System** and transfers the selected APKs. If you close the window, click **Show Android System** in **Installer**. If another app covers the prompt, right-click inside Android System to go back.
3. After the transfer, Android 17 may ask you to approve Emulatte Guest Service as the source. Choose the one-time option if offered. Confirm each installation in **Android System**.
4. When **Installed** appears, click **Show Applications** and find the app.

An XAPK can bring game data. No signature covers it, so Android cannot tell if someone changed it, even when the app itself is genuine. Get games with data only from a source you trust. If the archive holds other files that look like app data, **Installer** names the ones it does not install. Quitting during an install asks first and says what you would lose.

Start installing another new app. Click **Cancel** in **Installer** while Android awaits confirmation. Emulatte refreshes **Applications** after cancellation. Check that the app is absent and retry with **Install…** to check for a fresh prompt. If you already confirmed the install, Android may finish it after that refresh. Click **Refresh** again before retrying.

## Check two windows

1. Launch [Markor](https://github.com/gsantner/markor/releases) (`net.gsantner.markor`) and [Cromite](https://github.com/uazo/cromite/releases) (`org.cromite.cromite`) from **Applications**. Expect separate Dock icons and windows. Resize one and check click accuracy in both.
2. Save `https://example.org/` in Markor. Open it in Cromite from the note preview. Record which window shows the URL. Markor's window keeps its Dock icon even if it shows Cromite.
3. Switch away and back with Cmd-Tab. Click inside before typing because Android shares one keyboard. Copy the URL with Cmd-C, choose **File > Back** and record where you land. Paste in Markor with Cmd-V. Verify that the URL appears in the note. While clipboard sync is off, the Mac clipboard stays unchanged.
4. Copy plain text in Markor. Choose **Edit > Copy Android Text to Mac Clipboard** and paste on the Mac. Copy different text on the Mac, click inside Markor, choose **Edit > Copy Mac Text to Android Clipboard** and paste. Then turn on **Sync plain text** in **Sharing**. Copy text in another Mac app, click inside Markor and paste without using the menu. Copy text in Markor and paste it on the Mac.

5. Use **File > Back** until Android closes the first screen. If the window goes blank, choose **File > Reopen App**. The launcher asks Android to open the app on the same display. Clicking its Dock icon only focuses the window. Emulatte needs no access to the list of running Android tasks.

Each launcher gets an ad hoc signature for this Mac and one of 15 app displays. Closing a window releases its display. Android may keep the app alive.

## Transfer a file with either connection

1. Unlock Android. In Emulatte, use **File > Send Files to Android…** or drop a test clip on **Sharing**. Find it in Android **Downloads**. Drops elsewhere in the library inspect packages.
2. Choose **File > Receive a File from Android…**. Pick the clip in **Android System**. Check that the Mac save dialog rejects existing filenames. Save under a new name and compare the files byte for byte.

If you cancel near the end of a transfer, check the destination before trying again. The file may already be there.

## Choose what to share

Open **Sharing**. On a new **Local engine** instance, expect no shared folder and no mirrored alerts. Enable either independently. With **Running engine**, both controls should be unavailable.

### Shared folder

Choose one Mac folder at a time. Android can read, edit and add files in that folder and its subfolders. Edits change the Mac originals. Android cannot rename or delete them. The picker omits hidden files, links, executables and packages.

1. Click **Choose Folder…**, select a test folder and click **Share Folder**.
2. Once **Shared with Android** appears, open **Mac** in an Android app's file picker. Save an edit and verify it on the Mac.
3. Wait for the save to finish, click **Stop Sharing** and reopen the picker. **Mac** should disappear and the edit should remain. Choose the folder again for each new session or reconnection.

### Public notifications

Opting in grants Emulatte Guest Service broad notification access. It filters alerts before sending them to the Mac. The player remembers your choice per VM.

1. Under **Show public Android notifications**, click **Turn On…**. Allow Emulatte notifications on macOS. If **Android System** opens, grant Emulatte Guest Service notification access there and click **Turn On…** again. Denying either permission should leave mirroring off.
2. With Android unlocked, trigger a new public alert. Check its app name, title and text in Notification Center. Dismissing it in Android should remove it on the Mac. Private, sensitive and local-only alerts should stay in Android. Click an alert. Its app window should open at the matching content. If no window opens within 60 seconds, the click is dropped.
3. Trigger another public alert, then click **Pause** in **Android Runtime**. Check that mirrored alerts clear from Notification Center. Locking Android, stopping it or losing the connection should also clear them.
4. Click **Resume** and unlock Android. Check that a fresh alert appears and old alerts stay cleared. Click **Turn Off** in **Sharing**. The alert should disappear and new ones should stay in Android. Revoke notification access separately in Android Settings.

## Check game controls, media and splits

| App | Repeatable check |
| --- | --- |
| [SuperTuxKart](https://supertuxkart.net/Download) (`org.supertuxkart.stk`) | Run a three-lap time trial as Tux on Around the Lighthouse. Compare OpenGL ES and Vulkan if available. Keep quality, resolution and controls fixed. Log steering response and stalls. |
| [mpv-android](https://github.com/mpv-android/mpv-android/releases) (`is.xyz.mpv`) | Play the transferred clip. Seek, resize, pause and resume. Record dropped frames, audio output and any loss of sync. |
| [Luanti](https://www.luanti.org/downloads/) (`net.minetest.minetest`) | Select the base APK and matching splits together. Check **Selected APKs** for the base and arm64 split and **Skipped splits** for other ABIs. Install once and launch. A standalone APK leaves this check unmeasured. |

In SuperTuxKart, choose **Game > Edit Game Controls…**. The editor opens in its own window over a still picture of the game. Choose **Add > Tap**, drag the new marker onto a touch control, click **Add Key**, press a key and click **Save**. Click inside the game and hold the key. The touch should last until you release the key or switch windows. Check that the mapping survives relaunch. Uncheck **Game > Enable Game Controls**, or press the key above Tab, to restore normal keys.

With the mapping on, click a text field in the game and type the bound key. It should type. Leave the field and check that the key touches again.

Change a control in the editor without saving, then click **Stop** in **Android Runtime**. The app's window closes without a question. Start Android, open the app and the editor again. The change should be back as an unsaved change, with a line that says so. **Revert** drops it and **Save** keeps it.

In a game that steers by tilting, open the editor and choose **Presets > Tilt with A, D and the arrow keys**, then **Save**. Hold A and D and check that the game leans left and right, and that it returns upright when you let go. Choose **Game > Shake** and check that the game notices one shake. Both need an engine that lists `motion`. Without it **Shake** stays disabled.

## Check screenshots and recordings

1. With an app showing, choose **File > Copy Screenshot** and paste into Preview. Choose **File > Save Screenshot** and find a file like `Markor Screenshot 2026-03-01 at 14.05.09.png` on the Desktop. Both should show the app's picture in Android's own pixels, without the title bar.
2. Choose **File > Start Recording**. The line under the window's title should count up from `Recording 0:00`, and the menu item should read **Stop Recording**. Use the app, resize the window, then cover it with another window for a few seconds.
3. Choose **File > Stop Recording**. The Finder should show an `.mp4` on the Desktop. Play it. Expect the resized picture scaled to fit the first size, and the last picture held for as long as the window was covered.
4. Start another recording and quit the app with Cmd-Q. Check that the file on the Desktop plays to its end. Repeat by clicking **Stop** in **Android Runtime** instead.

## Check VoiceOver and typing

Follow the checks at the end of the [accessibility guide](../Runtime/Accessibility/README.md) with VoiceOver on, and the typing checks in the [guest service guide](../Android/GuestService/README.md). With VoiceOver on, also cover an app's window with another window and check that VoiceOver still finds the app's controls.

## Check a local instance after restart

Click **Stop** and wait for **Offline**. Click **Start Android** without reselecting the images. Emulatte reuses the private snapshot and data disk even if the original folder has changed. Unlock Android and check that Markor still has your note.

To import an updated build, stop Android and click **Choose…** beside **Android images**. Select the folder again, even if its path is unchanged, then click **Start Android**. A new build gets its own data disk. Selecting identical images reopens the existing instance at its original capacity, even if you entered a different size.

## Record each run

Log Mac model, macOS, player and guest builds, vCPUs, assigned MiB, graphics backend, app versions, pixel dimensions and refresh rate. Keep raw readings and failures. Leave missing values unmeasured.

| Measurement | Method |
| --- | --- |
| VM startup | Record **Android Runtime > Time to app list** separately for the first image import, a cold boot from the saved snapshot with **Start Android** and attachment with **Connect**. |
| App launch | Time the click in **Applications** to the first usable control after setup. Close the window between runs. Force-stop the app in Android Settings for cold launches only. Report separate medians for three cold and three warm launches. |
| CPU and memory | Keep **Android Runtime > Engine usage on this Mac** expanded and visible for a local engine. Log **CPU usage** as a percentage and **Physical memory footprint** in MiB. One busy core counts as 100%. Use Activity Monitor for an attached `avo-vmm`, Emulatte and each launcher separately. Name the memory column. |
| Frame times | Choose **Game > Show Frame Rates**. The choice is remembered for each app. Keep the game visible and log the title bar each second over the same race segment. **fps shown** counts Metal presentations per second. **published** counts the frames the engine made for that display in the same second, when the engine reports them. A lower **shown** means frames are being lost on the Mac. **ms p95** shows the 95th percentile of gaps between presentations when available. Log freezes separately because p95 excludes gaps of a second or longer. Use an in-game counter for game FPS. |

For a local engine, leave **Pause Android when the last app closes** and **Keep Android ready** off during measurement. Record mean CPU and peak memory for 60 seconds each during play, idle with guest windows closed and paused. **Pause** retains memory and suspends guest work, including notifications. Click **Resume** and reopen the saved note.

To check automatic pause, enable the setting, finish installations and transfers, stop folder sharing and turn off notification mirroring. Close **Android System** and the library window, then the last app. An open library keeps Android running. After 10 seconds the menu bar item should change from **Running** to **Paused**. Open the app's launcher under `~/Applications/Emulatte/` to resume Android.

For an optional black-box BlueStacks comparison, run one player at a time on the same Mac. Match workloads, versions, settings and timing endpoints. Use only visible controls, in-game counters and macOS measurements. Report any differences.
