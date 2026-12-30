# First run on macOS

Start with an Apple silicon Mac running macOS 15 or later. Follow the [build instructions](../README.md#build-and-run-from-source) to make the app, developer engine, renderer and Android 17 image. The image includes Emulatte Guest Service. Google Play is unavailable.

Use the [repacked development image](../Android/Image/remix/README.md) on an isolated network and keep personal data off it. It uses public test keys and starts adb. See [what has run on a Mac](../README.md#state-of-the-project) and [record your own results](#record-each-run) for each app you try.

## Start or connect

In a packaged release, open **Android Runtime**. Check **Android storage** before you click **Download Android**. If this build can’t download Android yet, click **Choose Android Folder…** and select the folder containing the Android system files. The **Developer guide** explains how to prepare them.

Under **Android setup**, the release includes **Android support**, **Android verification** and **Graphics**. Once Android is set up, **Android system files** shows the folder in use or **Saved with this instance**. If you see a saved **Running engine** selection, choose **Local engine**. Only a development build lets you choose a socket folder.

For the development steps below, open `build/Emulatte.app` and choose a connection under **Android Runtime > Runtime for development builds**.

### Local engine

1. Choose **Local engine**. For a repacked development image, set **Engine** to `build/Engine/avo-vmm-dev`. Check that **Development setup** appears. Leave **Android public key** empty.
2. Set **Android images** to the [checked image folder](../Android/Image/verify-images.md). If the download page appears, click **Choose Android Folder…**. Select `build/Renderer` for **GPU renderer** or leave it empty for software rendering.
3. In **Android storage**, keep the suggested 64 GB or choose another [size](Instances.md#android-storage). The sparse disk takes up space on the Mac as Android writes to it.
4. Click **Start Android**. Once the app list appears, check that **Storage for apps and data** is read-only. Continue with [unlocking Android](#unlock-android).

If Emulatte asks for a public key for a development image, check the engine filename. Build `avo-vmm-dev` with `Tools/Engine/build-avo-vmm.sh --dev`. A Developer ID build of the app accepts only verified images. Use the local development app for this check.

### Running engine

Use this option in a development build with a developer engine you started separately. Choose **Running engine** and select the private **Socket folder** containing `control.sock` and `vsock.sock`. Click **Connect**. Use one display manager per VM. **Disconnect** leaves Android running.

The current release engine takes its connections directly from Emulatte. For a normal start use **Local engine**. To attach test tools to a disposable release instance, use the [test starter](../Tests/Acceptance/README.md#use-an-engine-without-named-sockets). It opens sockets that other programs running as your Mac user can use.

### Test a signed download

To test a download over HTTPS, use your own host. There is no public download yet.
For a packaged app, set `EmulatteImageManifestURL` and `EmulatteImagePublicKeys`
before building. The [release guide](../Tools/Release/README.md) explains how to set
the address, keys and oldest supported release.

To test a [signed package](../Tools/Release/image-package.md) without editing the bundle,
quit the development app. Replace the example URL with your manifest URL and use the
P-256 public key for the package in PEM format.

```sh
EMULATTE_IMAGE_MANIFEST_URL=https://example.invalid/android/manifest.json \
EMULATTE_IMAGE_PUBLIC_KEY="$(cat image-key.pub.pem)" \
build/Emulatte.app/Contents/MacOS/Emulatte
```

Only a development build reads these variables. A copy signed with Developer ID ignores
them, because any program can set them for an app it opens. The override has its own
image store and its own Runtime settings, and the page names the host. Use the same
variables to resume or check for updates.

Open **Android Runtime**. Check the download size before choosing **Download Android**.
On APFS, Emulatte estimates how much of an update it can reuse from the saved
images. It also shows the full download size in case those files fail verification.
The space estimate covers a fresh install on a volume that supports sparse files.
Allow extra space for both versions during an update and for data you save in Android.

Try quitting during the download or installation. Check that Emulatte warns you and click **Cancel** to continue.

To test resuming, cancel partway through, relaunch and choose **Download Android**
again. Emulatte can resume a partial file if the server supports range requests.

To boot a [release image](../Android/Image/release/README.md), check that
`build/Engine/avo-vmm --features` lists `verified-boot` and `instance-state`. If either is missing,
stop after testing the download. With a compatible engine, choose **Local engine**,
set **Engine** to `build/Engine/avo-vmm` and set **Android public key** to the
trusted `.avbpubkey` from the image signing system. This key verifies Android.
The PEM key above verifies the download manifest. Keep the private keys off the Mac.
Start a fresh instance for the first verified boot. Android ties its data to the
boot state and signing key.

At first start the engine copies the eight system images and creates the data
disks. To test an in-place update, use a newer signed package and an engine
that reports `updates-in-place`. The instance's volume must support file cloning.
Stop Android and choose **Install Update**.
Unlock Android to finish. Before confirmation you can
[go back to the previous release](Instances.md#the-way-back) if it still
meets the app's minimum rollback index and passes verification.
Going back discards changes since the update and turns off accessibility sharing.

### Unlock Android

**Running** means the guest service returned the app list. Android may still show its lock screen. If you launch an app while Android is locked, Emulatte opens **Android System** and keeps the app window waiting. Unlock Android to continue or close the waiting window to cancel. This also works when you start an app from the Dock.

To unlock Android, choose **Android > Show Android System** in the library or **Window > Show Android System** in an app window. You can also click **Show Android System** in **Android Runtime**. Use the same command to check for prompts if **Waiting for Android** persists.

## Install an app

Choose **Help > Get Apps** in the library or an app window for installation instructions. If you click **Get F-Droid** and try to quit during the download, Emulatte warns you. Choose **Cancel** to keep downloading. If you choose **Quit Emulatte**, you’ll need to download F-Droid again.

1. In the library, choose **File > Open Package…** (Cmd-O) or drop a trusted APK, APKS, APKM or XAPK into **Installer**. Check the package ID, version, **Requested permissions** and **Selected APKs**. Android verifies signatures. An XAPK's OBB files show as **Game data**, and Emulatte copies them into Android after Android confirms the install. A loose OBB file beside an APK is refused, so choose the XAPK that includes it.
2. Click **Install…**. Emulatte transfers the selected APKs, then shows the question in **Android System**. If you switched to another Mac app, return to Emulatte from the Dock. If you closed the window, click **Show Android System** in **Installer**. If another Android app covers the question, right-click inside **Android System** to go back.
3. After the transfer, Android 17 may ask you to approve Emulatte Guest Service as the source. One-time approval covers this installation. Copying **Game data** also requires ongoing permission under **Install unknown apps** and may require [restarting Android](Guide/InstallProblems.md). Confirm each installation in **Android System**.
4. When **Installed** appears, wait for the app list to refresh. Click **Show Applications** if the package has a launcher. If the refresh fails, click **Refresh Applications**.

An XAPK can bring game data. No signature covers it, so Android cannot tell if someone changed it, even when the app itself is genuine. Get games with data only from a source you trust. If the archive holds other files that look like app data, **Installer** names the ones it does not install. Quitting during an install asks first and says what you would lose.

Start installing another new app. Click **Cancel** in **Installer** while Android awaits confirmation. Emulatte refreshes **Applications** after cancellation. Check that the app is absent. Click **Install Again…** and look for a fresh prompt. If you already confirmed the install, Android may finish it after that refresh. Click **Refresh** again before retrying.

Select an app in **Applications**. Choose **File > Get Info** (Cmd-I) to check its permissions or **File > Show in Android Settings** to open its settings. You can also right-click the app for these commands. In **Get Info**, **Clear Data…** opens Android's storage settings. **Force Stop…** can lose unsaved work. **Uninstall…** asks you to confirm in Android System.

If the app offers a choice of languages, **Language…** opens its language settings in Android System. The language of other apps stays the same.

If the app has expansion files, **Game Data** lists their names and sizes. Close the game on your Mac and in Android System before using **Remove…** next to a file. Removal cannot be undone. The game may download the data again or stop working until you reinstall it.

If a refresh fails and Emulatte offers **Show Android System**, choose **Not Now** to dismiss the alert without opening the window.

## Check two windows

Once the library lists apps, choose **Edit > Find…** (Cmd-F). Check that **Applications** opens with the cursor in **Search apps**. Search by name, package ID or category, then clear the search. App windows have no **Find…** command.

With Keyboard navigation off, click an app once. Move the selection with the arrow keys and press Return. Check that the selected app opens. Repeat with **File > Open**.

Select an app you installed and choose **File > Uninstall…**. Check that the confirmation offers **Uninstall** and **Cancel**. Click **Cancel** and check that the app is still there.

1. Double-click [Markor](https://github.com/gsantner/markor/releases) (`net.gsantner.markor`) and [Cromite](https://github.com/uazo/cromite/releases) (`org.cromite.cromite`) from **Applications**. Expect separate Dock icons and windows. Resize one and check click accuracy in both.
2. Save `https://example.org/` in Markor. Open it in Cromite from the note preview. Record which window shows the URL. Markor's window keeps its Dock icon even if it shows Cromite.
3. Switch away and back with Cmd-Tab. Click inside before typing because Android shares one keyboard. Copy the URL with Cmd-C, choose **Android > Back** and record where you land. Paste in Markor with Cmd-V. Verify that the URL appears in the note. While clipboard sync is off, the Mac clipboard stays unchanged.
4. Copy plain text in Markor. Choose **Edit > Copy Android Text to Mac Clipboard** and paste on the Mac. Copy different text on the Mac, click inside Markor, choose **Edit > Copy Mac Text to Android Clipboard** and paste. Then turn on **Sync plain text** in **Sharing**. Copy text in another Mac app, click inside Markor and paste without using the menu. Copy text in Markor and paste it on the Mac. Switch to a Mac app and wait a second. Check that new Android clips leave the Mac clipboard unchanged.

5. Use **Android > Back** until Android closes the first screen. If the window goes blank, choose **File > Reopen App**. The launcher asks Android to open the app on the same display. Clicking its Dock icon only focuses the window. Emulatte needs no access to the list of running Android tasks.

Each launcher gets an ad hoc signature for this Mac and one of 15 app displays. Closing a window releases its display. Android may keep the app alive.

Choose **Settings…** from the app menu or Emulatte’s menu bar icon. Check that the library opens to **Android Runtime**.

Return to an app window. Choose **Window > Always on Top** to keep it above ordinary windows.
The launcher remembers the choice for that app. Full screen and Split View
suspend it until the window returns to the desktop. **Android System** has no such command.

Choose **View > Size** to resize the app in Mac points. Phone and foldable
sizes follow the window's orientation. Tablet sizes always use landscape.
A checkmark shows an exact match. Sizes that don't fit the screen or the
locked aspect ratio are dimmed. You can still drag a window edge to resize it.

For **Android System**, stop Android and choose **System display size** under
**Android Runtime > Performance and display**. You can also type the width and height
in pixels. If they don't match a preset, the menu shows **Custom**.

Choose **Window > Rotate** to switch between portrait and landscape. The app
lays out its content for the new size. Android can turn the window back if
the app requires one orientation. **Lock Aspect Ratio** turns with the window.
Rotate is unavailable in full screen, in Split View, during a resize or when
the content is square.

## Transfer a file with either connection

1. Unlock Android. In Emulatte, use **File > Send Files to Android…** or drop a test clip on **Sharing**. Find it in Android **Downloads**. Drops elsewhere in the library inspect packages.
2. Choose **File > Receive a File from Android…**. Pick the clip in **Android System**. Check that the Mac save dialog rejects existing filenames. Save under a new name and compare the files byte for byte.

If you cancel near the end of a transfer, check the destination before trying again. The file may already be there.

## Choose what to share

Open **Sharing**. On a new **Local engine** instance, expect no shared folder and no mirrored alerts. Enable either independently. With **Running engine**, both controls should be unavailable.

Unlock Android before sharing files or clipboard text. If the image allows a swipe lock, dismiss it too. A failed lock check blocks sharing.

Local network access starts off. While the local engine runs, turn on **Allow Android apps to reach your local network**. This gives apps access to nearby devices and services on your Mac's network addresses. Restart Android after changing the switch. Whoever starts an external engine controls its network access.

### Shared folder

Choose one Mac folder at a time. Android can read, edit and add files in that folder and its subfolders. Edits change the Mac originals. Android cannot rename or delete them. The picker omits hidden files, links, executables and packages.

1. Click **Choose Folder…**, select a test folder and click **Share Folder**.
2. Once **Shared with Android** appears, open **Mac** in an Android app's file picker. Save an edit and verify it on the Mac.
3. Wait for the save to finish, click **Stop Sharing** and reopen the picker. **Mac** should disappear and the edit should remain. Choose the folder again for each new session or reconnection.

Check these two cases separately with disposable files. The [shared folder lab](../Tests/Lab/folder-saves.md#check-replacement-warnings) includes repeatable Mac tests.

- On a drive without atomic swaps, try replacing a nonempty file. Expect **Android couldn’t replace a shared file**. Check that the original is unchanged and that Android can save under another name.
- If Android loses the reply after a replacement, expect **Android didn’t confirm a shared file save**. Check the new file and the previous version if Emulatte kept it. Dismiss the alert and check **Sharing > Temporary save locations**. Share the folder again to reconnect.

### Public notifications

Opting in grants Emulatte Guest Service broad notification access. It filters alerts before sending them to the Mac. The player remembers your choice per VM.

1. Under **Show public Android notifications**, click **Turn On…**. Allow Emulatte notifications on macOS. If **Android System** opens, grant Emulatte Guest Service notification access there and click **Turn On…** again. Denying either permission should leave mirroring off.
2. With Android unlocked, trigger a new public alert. Check its app name, title and text in Notification Center. Dismissing it in Android should remove it on the Mac. Private, sensitive and local-only alerts should stay in Android. Click an alert. Its app window should open at the matching content. If no window opens within 60 seconds, the click is dropped.
3. Trigger another public alert, then click **Pause** in **Android Runtime**. Check that mirrored alerts clear from Notification Center. Locking Android, stopping it or losing the connection should also clear them.
4. Click **Resume** and unlock Android. Check that a fresh alert appears and old alerts stay cleared. Click **Turn Off** in **Sharing**. The alert should disappear and new ones should stay in Android. Revoke notification access separately in Android Settings.
5. Turn mirroring back on and trigger a public alert. Revoke notification access in Android while the alert is visible. Check that the Mac clears the alert and turns mirroring off. Restoring access in Android should leave mirroring off until you click **Turn On…** again.

## Check launchers of two instances

Use two instances that both have Markor, called Home and Work here. Start each one once and wait until its apps are listed. Note the time and what you saw for every step.

1. In `~/Applications/Emulatte`, find both launchers for Markor. One is called "Markor" and the other shows its instance in brackets. In the Finder, look at the second icon at 16, 32 and 128 points. The coloured dot should be visible at each size.
2. Open both, one after the other, and choose **Options > Keep in Dock** for each. The Dock should show two icons.
3. Start Home and open its Markor. Move and resize the window, then quit it. Do the same for Work with another place and size. Open each again. Each should return to its own place.
4. Restart the Mac. Click each Dock icon while no Android runs. Each should start its own instance, whichever is selected in **Android Runtime**.
5. While Home runs, click the icon for Work. Read the question and click **Cancel**. Home should go on running. Click it again and choose **Stop and Open**. Work should start and Markor should open.
6. Stop Android. Start Home, and click the icon for Work before Home has finished booting. Choose **Stop and Open**, then quit that launcher at once. Work should still start.
7. This step checks that quitting calls off a switch. While Home runs, open Work's launcher and choose **Stop and Open**. While Home stops, choose **Quit Emulatte**. If Home is still stopping, Emulatte asks "Force Android to stop?". Leave that question open so that Home can finish, for about a minute, then click **Keep Waiting**. If Home finishes first, the question never appears. Emulatte should quit without starting Work. If Home was still stopping when you clicked, **Keep Waiting** cancels the quit and Work starts. That is correct too, but repeat the step. Don't use **Force Stop** here, because it can damage Home's disk. Open Emulatte again and start each instance once to check that both still work.
8. This step erases a test instance, so use a third one with nothing in it, from a signed test download. Start it once so that its Markor gets a launcher, and stop Android. In **Android Runtime** click **Show in Finder**. Move everything in that folder except `Instance.json` and `Instance.lock` to the Trash. Start Home, open the test instance's launcher and choose **Stop and Open**. Emulatte should ask about an empty data disk while Home still runs. Click **Cancel**. Home should go on running.
9. Copy Work's launcher to the Desktop. Remove Work in **Android Runtime** and put its launcher back from the Trash. Open the copy on the Desktop. It should say that it was copied or moved, and the original should stay in its folder. Then open the original. It should offer to move itself to the Trash. Click **Cancel**, duplicate it in the Finder, open the duplicate and choose **Move to Trash**. Only the duplicate should go.

## Check game controls, media and splits

| App | Repeatable check |
| --- | --- |
| [SuperTuxKart](https://supertuxkart.net/Download) (`org.supertuxkart.stk`) | Run a three-lap time trial as Tux on Around the Lighthouse. Compare OpenGL ES and Vulkan if available. Keep quality, resolution and controls fixed. Log steering response and stalls. |
| [mpv-android](https://github.com/mpv-android/mpv-android/releases) (`is.xyz.mpv`) | Play the transferred clip. Seek, resize, pause and resume. Record dropped frames, audio output and any loss of sync. |
| [Luanti](https://www.luanti.org/downloads/) (`net.minetest.minetest`) | Select the base APK and matching splits together. Check **Selected APKs** for the base and arm64 split and **Skipped splits** for other ABIs. Install once and launch. A standalone APK leaves this check unmeasured. |

In SuperTuxKart, choose **Game > Edit Game Controls…**. Choose **Add > Tap**, click **Add Key** and press a key. Click **Place in Game…**. Drag the marker over a touch control. Check that the game keeps drawing and ignores the drag, the bound key and an unbound key. Press **Done** and check that the editor shows the new position. Click **Save** and close the editor. Click inside the game and hold the key. The touch should last until you release the key or switch windows. Check that the mapping survives relaunch. Uncheck **Game > Enable Game Controls**, or press the key above Tab, to restore normal keys.

Turn the mapping back on. Choose **Game > Place Game Controls…**. Resize the window, rotate it, move it to another display and try full screen. Check the markers against the picture edges, including when the window has side margins. Move the editing bar with the arrow beside **Done** and drag a handle where the bar used to be. Use Tab and Shift-Tab to reach overlapping handles. With VoiceOver on, select a handle, move it with the arrow keys and listen for its position. Check Cmd-Z and Shift-Cmd-Z. Move a handle again. Try Cmd-S with the controls folder read-only and check that the error appears over the game. Restore write access and save. Press Escape and check that a bound key does nothing until you click the game.

With the mapping on, click a text field in the game and type the bound key. It should type. Leave the field and check that the key touches again.

Give two tap controls the same key. Check that both markers show a warning triangle and VoiceOver announces the warning. Change one key and check that both warnings disappear.

Click a marker on the canvas and press Cmd-Delete. Check that **Edit > Undo** (Cmd-Z) restores it and **Edit > Redo** (Shift-Cmd-Z) removes it again. Undo once more and choose **File > Save** (Cmd-S).

Move and resize the editor. Change a label and check that the close button shows a dot. Save and check that the dot disappears. Close the editor and reopen it. Check that its size and position match.

Change a control and close the editor. Check that **Discard** appears as a destructive action. Click **Cancel** and check that the edit remains.

Change a control in the editor without saving, then click **Stop** in **Android Runtime**. Check that Emulatte warns you about closing apps. Click **Cancel** and check that the editor stays open. Click **Stop** again and confirm with **Stop Android**. Start Android, open the app and the editor again. The change should be back as an unsaved change, with a line that says so. **Revert** drops it and **Save** keeps it.

In a game that steers by tilting, open the editor, click **Starting Layout…** and choose **Tilt Steering**. Click **Use Layout** or **Replace Controls**, then **Save**. Hold A and D in turn and check that the game leans left and right, and that it returns upright when you let go. Choose **Game > Shake** and check that the game notices one shake. Both need an engine that lists `motion`. Without it, the list omits **Tilt Steering** and **Shake** stays disabled.

### Record a macro

The editor warns, "Recordings store where you tap. Do not record passwords or PINs."

1. Choose **Game > Edit Game Controls…**. Select a macro or choose **Add > Macro**, then click **Record**.
2. Look for a red dot and **Recording** at the top of the Android window. Click and drag as you play. Mapped keys and mouse controls are off while you record.
3. Click **Stop** in the Android window or press Escape in the editor. Check the taps, straight swipes and waits between them. If you completed at least one gesture, the recording replaces the macro's steps. Choose **Edit > Undo** to restore them.

A gesture counts as a tap if it ends less than 4 Android display pixels from where it started. Otherwise the macro swipes straight from start to finish. The recorder shortens holds over 60 seconds and splits longer pauses into waits of up to 60 seconds each. A macro holds up to 1,000 steps, including waits.

### Repeat a macro

In **Game > Edit Game Controls…**, select a macro. **Repeat count** includes the first run. Enter 1 to 999 and choose **Speed** (0.5×, 1×, 2× or 4×). Save the profile. One press plays the whole sequence. Recording new steps keeps these settings.

Try three runs at 2× with a pause between taps. Check that the Android window shows **2 repeats left**, then **1 repeat left**, then **0 repeats left**. The count disappears after the last run. Press the key above Tab to turn off game controls and stop playback. Turn controls back on and check that playback stays stopped.

Press the macro key again before the last run ends. The count should still reach zero after three runs. Set the count to 1 and press twice during playback. Only one replay should follow.

Try a macro that taps a chat field. Type a letter bound to a game control. Check that the letter appears in the field and the control stays idle. Press and hold the key above Tab, then release it. The macro should stop without adding a character. A fresh press should type normally. Repeat with an input method showing unfinished text. During a standalone swipe, the key should type and game controls should stay on.

Start a fresh sequence for each check below. Each action should stop the macro immediately, even during a wait. Returning to the game should leave it stopped.

- Switch windows, switch apps, open a sheet or menu, or reopen the game controls editor.
- Minimise the window, cover it completely, hide the app, switch Spaces or close the window.
- Put the display to sleep, put the Mac to sleep or switch users.
- Pause Android, stop Android or disconnect the Android engine.

## Check screenshots and recordings

Open **File** in an app window. Check that **Copy Screenshot**, **Save Screenshot** and **Start Recording** are absent. The current display paths can include protected content. Emulatte needs frames with that content removed by Android before it can capture them.

## Check VoiceOver and typing

Turn on VoiceOver or Switch Control. Emulatte asks once per Android instance
before sharing text and controls with macOS. This can include protected
windows and private notifications in the open notification shade while
Android is unlocked. Capture stays off. To change your choice or restore
sharing after turning the service off in Android, open **Emulatte > Settings…
> Android accessibility**. After you use **Go Back** to restore an older
Android version, check that sharing stays off until you allow it again.
For a local instance, you can also choose **Stop Sharing Android Text and
Controls** while Android is stopped. Check that switching instances shows
the saved choice for the selected instance only.

Follow the checks at the end of the [accessibility guide](../Runtime/Accessibility/README.md) with VoiceOver on, and the typing checks in the [guest service guide](../Android/GuestService/README.md). With VoiceOver on, also cover an app's window with another window and check that VoiceOver still finds the app's controls.

## Check a local instance after restart

Click **Stop**. If an app is open, an install is in progress or a file is being copied, Emulatte asks before stopping. Quitting asks the same question about work you could lose. With **Running engine**, **Disconnect** closes this Mac's app windows and leaves Android running. Return never confirms a destructive action in these alerts. Escape cancels it. If a local engine takes too long to stop, choose **Android > Force Stop Android…** in the library or click **Force Stop…** in **Android Runtime**. Then choose **Keep Waiting** or **Force Stop**.

For a local engine, confirm with **Stop Android** if asked and wait for **Offline**. Click **Start Android** without reselecting the images. The instance starts from its own disks even if the original folder has changed or gone. Unlock Android and check that Markor still has your note.

To switch back to an existing Android, stop Android and choose it from **Android instance**. The list shows each name, the release when known and the start of the folder UUID. Click **Start Android** and check that your note is still there. You don't need the original images to open an existing data disk.

Choosing the same image folder again keeps the selected instance. To try a fresh build from that folder, choose **Set Up Another Android…** first. Choosing a different folder also asks before setting up Android with an empty disk. Your existing instances stay in the list. Only a signed release from the download can update an instance and keep its data, as [Instances and updates in the app](Instances.md) describes.

## Check what macOS reopens at login

1. In the library, turn off **Android > Keep Android Ready**. Check that **Keep Android ready** is off under **Background activity** in **Android Runtime**. Open two Android apps and leave the library open.
2. Log out with **Reopen windows when logging back in** ticked, then log in.
3. Check that the library says **Offline**. Both Android apps should stay closed, with no running dot in the Dock. Check that Activity Monitor shows no `avo-vmm`. Wait a minute and check again.
4. Click one of the apps in the Dock. Android starts and the app opens.
5. Turn on **Android > Keep Android Ready**, open both apps, then log out and in the same way. Expect Android to start and both apps to open again.

## Results from 26 December 2026

A test run used the packaged app's windows on an M3 Pro with 36 GB of memory and macOS 27.0.1. It chose the developer engine, renderer and development image folder through the app's file panels and created a 64 GiB instance. See the [five faults from this run](../README.md#26-december-2026-on-a-mac).

The owner was using the Mac throughout. Load averages ranged from 5 to 82, so these timings are rough.

| Action | What we saw |
| --- | --- |
| First start | The toolbar appeared after 32 seconds. |
| Second start | **Time to app list** showed 5 seconds 600 ms. Accessibility could read the list 6.4 seconds after the click. |
| Third start | About 7 seconds. |
| Quit from the library | Emulatte quit in 2.65 seconds and left no engine running. |
| Quit with app windows open | Emulatte asked "Quit Emulatte and stop Android?" The windows, app and engine were gone within four seconds. |

**Android System** showed the home screen. A click and text typed on the Mac reached the search field. For both the calculator and the notes app, the **Installer** review sheet showed the package name, version, size, API levels and permissions. Android asked for confirmation and the Mac reported **Installed**.

Both apps took touch input. The notes app also took text and scroll wheel input. Dragging a window corner changed the layout without black bars. **Window > Rotate** changed a 574 by 700 window to 672 by 602 and the app laid out its content again. A second turn restored the original size. Accessibility reported minimisation, restoration and full screen at 2560 by 1440 on an external display.

After relaunch both windows returned to their exact positions and sizes. With **Window > Always on Top**, the window's layer changed and it stayed in front of an active Finder window.

**Android Runtime** showed "Uses 2.49 GB on this Mac". Android data took 362.3 MB, system images 2.1 GB and other files 26.3 MB. **Rename Instance…** and **Remove Instance…** were disabled while Android ran. After stopping Android, renaming worked. **Remove Instance…** asked for confirmation and **Cancel** kept the instance intact. With all three options off, the diagnostics ZIP had ten readable entries and no Android log.

The clipboard commands in **Edit** were not checked.

### Third window session on 26 December 2026

A test run on the same M3 Pro with 36 GB of memory and macOS 27.0.1 used build `625e8155` and a new Android instance. The image came from `f4ca07f8`.

1. With no text field focused in Calculator, Android logged all 23 Mac key presses. These included digits 0 to 9 (`KEY_0` to `KEY_9`), letters, Return, Escape, Tab, Space, Delete, the arrows, Shift+2 and Option+e. Calculator didn't act on digit keys. Return pressed the focused % button, which explained the 0% result. Markor received typed text and navigation keys. In Android Settings, Return opened the highlighted row.
2. For the instance in the older layout, **Show in Finder** selected its folder. **Cancel** left all 4,225,916 KiB untouched. Confirming **Move to Trash** moved that same folder to the Trash. Its row disappeared and the selected instance stayed the same.
3. For a readable instance, **Remove Instance…** followed by **Cancel** kept the instance. Confirming removal moved the folder to the Trash with its `Instance.json`.
4. The sound controls agreed across **Android Runtime**, the app window's **Window** menu, the library's **Android** menu and the menu bar item. Mute survived an Android restart. A volume set while Android was stopped persisted. Nobody listened to the audio.
5. With **Window > Lock Aspect Ratio** on, dragging either edge with the pointer resized the window. Dragging a corner kept the content ratio. The earlier drag that did nothing was synthetic.
6. A recorded two-tap macro bound to a key entered "86" on an empty display four times out of four.
7. In three controlled tests the main window reopened at its previous position and size. The earlier move to the built-in display did not recur.
8. **Get Info** for Markor had no **Language…** row. Emulatte shows it only when Android reports that the app offers a choice of languages. This still needs a check with an app that declares its languages.
9. The library layout was correct at widths of 820, 930 and 1,200 points, both offline and with Android running.
10. Android Settings showed "128 GB total, 60 GB used" for a 64 GiB data disk. That disk alone holds 68.72 GB. Android adds the system files and [rounds the total up](Instances.md#android-storage) to 128 GB. Later builds account for this when creating a disk.

## Verified starts on 27 December 2026

An ad hoc build at `d8c39e00` started the bundled release engine twice through the Mac library. A test program replaced the app's entry point. It supplied the settings, displayed the library and called `LibraryModel.start()`. It skipped launcher creation and sharing. The engine and four graphics libraries matched the [Package build](../Tools/Release/README.md#packaging-in-ci) byte for byte.

The M3 Pro had 36 GB of memory and ran macOS 27.0.1. Android 17 build `17174557.1` used test keys, guest service `c4241e1d`, six virtual CPUs, 9,216 MiB of memory and the GPU renderer. The system display was 720 by 1,280 pixels.

We checked every 100 ms for the library to report the app list. Each time below comes from one run.

| Start | Time from the start command to the app list |
| --- | --- |
| Import local images into a new 64 GB instance | 14.2 seconds |
| Boot the same instance after shutdown, with the original image folder unset | 4.4 seconds |

Both runs returned 11 apps on the first query and again on a second query. The boot configuration reported green verified boot, a locked device and enforcing SELinux. The second run reused all 12 disk files and kept all seven rollback indexes. Android powered off both times. The engine exited with status 0 and the Mac app removed the session files.

### Install and update from signed packages

On the same Mac, a second test used two local packages signed with test keys.
The test program called the app's setup and update code in a private home
folder. It used the same engine, renderer and VM settings as above.

| Action | Time from starting Android to the app list |
| --- | ---: |
| Install build `17174557.1` in a new instance | 16.7 seconds |
| Stage `17174557.2`, then go back before booting it | 5.0 seconds |
| Apply the update again and boot `17174557.2` | 5.4 seconds |
| Restart without supplying the original image folder | 4.1 seconds |

These times exclude installation. The first package took 37.5 seconds to
install from disk. The update used 363,083,712 bytes of changed chunks and
took 27.3 seconds to stage. Going back restored the original 12 disk files.
The next attempt reused the package already on the Mac. After Android
reported the expected build fingerprint, the app confirmed the update and
removed the old disks. All seven rollback indexes advanced from 1796428801
to 1796428802. The restart reused the updated disks and offered no duplicate
update. All four boots passed verification, listed 11 apps twice and shut
down cleanly.

We sampled the Mac manager's physical footprint about every 200 ms while
it staged the same update on two fresh instances. The highest sample fell
from 16.9 GiB to 22 MiB after we released temporary buffers on each read.
Each build ran once. The VM was off during installation.

## Verified starts on 28 December 2026

On the same M3 Pro, a headless test at `930d6629` used the Mac library to
install, roll back and update two local Android 17 packages signed with test
keys. The engine and four graphics libraries matched the ad hoc disk image
byte for byte. A test entry point supplied settings and called the library
without opening windows, creating launchers or starting optional sharing.
Android used six virtual CPUs, 9,216 MiB of memory, the GPU renderer and
guest revision `ac00caf7`. We chose [64 GB of Android storage](Instances.md#android-storage),
which gave the instance a 57 GiB data disk.

We checked for the app list every 100 ms. These are single runs. The clock
started after installation, which took 41.4 seconds for the first package.

| Start | Time to the app list |
| --- | ---: |
| Start a new instance of `17174557.1` | 18.1 seconds |
| Stage `17174557.2` and go back before booting it | 5.6 seconds |
| Apply the update again and start `17174557.2` | 5.8 seconds |
| Restart the confirmed update | 4.9 seconds |

Each boot returned 11 apps twice and shut down cleanly. The boot configuration
reported green verified boot, a locked device and enforcing SELinux.
We checked the private control and guest connections, the lease for
display 0 and the absence of named sockets in the runtime folder.
Going back restored all 12 original disk files. The confirmed update
advanced all seven rollback indexes and kept its new disks on restart.
The instance UUID and device seed stayed the same throughout.

We also tested eight cases on APFS clones of the stopped instance. The test
supplied the answers to the copy question in code. An unattended start and
**Cancel** left the clone unchanged. **Open as Original** kept the seed.
**Open as Copy** gave the clone a new one. Replacing a damaged seed produced
a notice that survived a restart and stayed gone after dismissal. A missing
seed was recreated without a notice. These checks included six more clean
boots and left the source instance unchanged.

### App connections on verified Android

In a separate command-line test on the same Mac, the [test starter](../Tests/Acceptance/engine_starter.py)
ran the release engine with four virtual CPUs, 4,096 MiB of memory, the GPU
renderer and a 57 GiB data disk. Android 17 at `fa08fc3e` used test keys.
We checked every 400 ms for the app list, image details, a reply from the
guest service about its expansion files and the unlock milestone. From
starting the test program, these checks took 14.6 seconds on first start
and 4.5 seconds on restart. Each ran once. Neither opened a Mac window.

Both boots listed 11 apps and passed verified boot. The boot settings showed
a locked device and enforcing SELinux. The seven rollback indexes matched,
and a test file survived the restart.

On each boot, the [window test](../Tests/Acceptance/release_window.py)
checked ports 3 and 15 in turn. Each connection listed only its own display,
reported only that display to subscribers and refused an empty install
request. Both event streams closed when the client left, even if it left
before the reply. The manager still answered and Android removed the
display. Both shutdowns removed all eight temporary sockets.

### First setup from the disk image

On 28 December a clean GitHub-hosted Mac ran the packaged app four times
in [Package](../.github/workflows/package.yml) run `52224251658`.
The [setup test](../Tests/UISmoke/packaged_setup.py) started the executable
directly from the read-only disk image. The disk image was unsigned and
the app had an ad hoc signature. The first two launches used the packaged
settings.

One **Applications** window opened. **Set Up Android…** opened **Android Runtime**.
With the test download address ending in `.invalid`, the app
offered **Check Again** and **Choose Android Folder…**. **Download Android**
was disabled and **Start Android** was absent. The suggested 64 GB, storage
advice and available space were visible together. We chose 128 GB, quit
and opened the app again. It kept 128 GB without creating an instance
record, disks or a session.

The last two launches used a local download signed with a test key.
The nine files contained test data. We added one space to the manifest.
The app reported a signature error, disabled **Download Android** and
left both image stores empty. We restored the signed bytes, clicked
**Check Again**, then **Download Android**. All nine unpacked files matched
their signed sizes and hashes. The app saved the release and selected
the same instance after relaunch. The ordinary settings still had 128 GB
and no instance selected. We stopped before booting Android.

Later that day, [run 52260233301](https://github.com/C-Nucifora/Emulatte/actions/runs/52260233301)
also tested a missing chunk. The app kept the chunk it had already
downloaded and finished the local install on retry.

In [run 52261991021](https://github.com/C-Nucifora/Emulatte/actions/runs/52261991021),
the mounted app used the HTTPS address and public key in its bundle.
**Download Android** fetched a [signed test package](../Tests/Fixtures/https-setup)
from the exact GitHub commit under test. The app unpacked five chunks
into nine files in its usual image store. The saved manifest and signature
matched the originals. Each file had the expected size and SHA-256.
After relaunch, the same instance was selected and **Start Android**
was available. These files contain synthetic data and cannot boot.

We still need to open a notarised app from the Finder on a clean Mac,
download a real Android image over HTTPS, finish setup and open an app
from a launcher it creates.

## Record each run

Log Mac model, macOS, player and guest builds, vCPUs, assigned MiB, graphics backend, app versions, pixel dimensions and refresh rate. Keep raw readings and failures. Leave missing values unmeasured.

| Measurement | Method |
| --- | --- |
| VM startup | Record **Android Runtime > Time to load the app list** separately for the first image import, a cold boot from the instance's own disks with **Start Android** and attachment with **Connect**. |
| App launch | Time the click in **Applications** to the first usable control after setup. Close the window between runs. Force-stop the app in Android Settings for cold launches only. Report separate medians for three cold and three warm launches. |
| CPU and memory | Keep **Android Runtime > How Android uses this Mac** expanded and visible for a local engine. Log **CPU usage** as a percentage and **Memory in use** with the unit shown. One busy core counts as 100%. Use Activity Monitor for an attached `avo-vmm`, Emulatte and each launcher separately. Name the memory column. |
| Frame times | Choose **View > Show Frame Rates**. The choice is remembered for each app. Keep the game visible and log the title bar each second over the same race segment. **fps shown** counts Metal presentations per second. **published** counts the frames the engine made for that display in the same second, when the engine reports them. A lower **shown** means frames are being lost on the Mac. **ms p95** shows the 95th percentile of gaps between presentations when available. Log freezes separately because p95 excludes gaps of a second or longer. Use an in-game counter for game FPS. |

For a local engine, leave **Pause Android when the last app closes** and **Keep Android ready** off in **Android Runtime** during measurement. Record mean CPU and peak memory for 60 seconds each during play, idle with guest windows closed and paused. **Pause** retains memory and suspends guest work, including notifications. Click **Resume** and reopen the saved note.

To check automatic pause, enable the setting, finish installations and transfers, stop folder sharing and turn off notification mirroring. Close **Android System** and the library window, then the last app. An open library keeps Android running. After 10 seconds the menu bar item should change from **Running** to **Paused**. Open the app's launcher under `~/Applications/Emulatte/` to resume Android.

For an optional black-box BlueStacks comparison, run one player at a time on the same Mac. Match workloads, versions, settings and timing endpoints. Use only visible controls, in-game counters and macOS measurements. Report any differences.
