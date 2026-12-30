# Privacy

Emulatte runs Android on your Mac. Android and its apps can send data over the internet. Keep personal data off the [repacked development image](../Android/Image/remix/README.md). It uses public test keys and starts adb. Use it on an isolated network.

## What you share

Choose what to share under **Sharing**. Turning sharing off won't erase data an app already received.

Android checks that the main Android user is active and unlocked before sharing clipboard text, files, folder contents, notifications or accessibility content, and before collecting logs you ask for. On images that allow a swipe lock, dismiss it first. Emulatte's image disables swipe. If Android cannot check the lock, it blocks sharing. The lock does not hold back the app list or app details.

Clipboard sync, notification mirroring, camera and location start off. Emulatte remembers choices per instance. Development builds can resume camera and live location sharing when reopened. In builds signed with Developer ID, turn them on again each time you open Emulatte. Manage Mac permissions in **System Settings > Privacy & Security**.

### Clipboard

Turn off [clipboard sync](Guide/Clipboard.md) to stop automatic copying. With sync on, switching to Emulatte can send Android text you copied elsewhere, including unmarked passwords. The Mac receives Android clipboard changes even while another program is in front. It applies them only while an Android window is in front and for one second afterwards. Clips marked private are not synced or copied. Other Mac programs can read the Mac clipboard.

### Files and apps

Android gets copies of your [files](Guide/Files.md) only when you send, drop or install them. Emulatte does not strip metadata such as GPS position. A file dropped on an app window also lets that app read the copy.

When you receive a file from Android, the guest keeps temporary read access to the file you choose while the Mac save panel is open and during the transfer. It releases access when the last transfer of that file ends or you cancel it.

### Shared folder

Click **Stop Sharing** after Android finishes saving. Until then, Android can read, add and edit files in the [shared folder](Guide/Folder.md). Edits to the originals remain.

When Android replaces a file, Emulatte normally discards the previous version once Android confirms the save. It tries to keep that version in temporary storage on the same volume if confirmation fails or it detects that a Mac app edited the old file while it was still open. Older Android guests don't confirm saves. With those guests, Emulatte can miss a lost reply and discard the old version.

If Emulatte keeps the previous version, it shows its location. If two saves overlap and Emulatte can't identify the previous version, it leaves both files alone and shows the temporary folder if it can verify its location. Dismissing the warning doesn't delete the file. Move it to keep it or delete it in Finder. macOS can clear temporary storage. Edits in place have no recovery copy.

**Sharing > Temporary save locations** keeps the shared file's original path, the temporary path, the time and the temporary item's identity in memory until you hide the entry or quit Emulatte. Emulatte checks the identity before showing the item in Finder. This list gives Android no access to the temporary files.

### Camera and microphone

Turn either one off under **Sharing**. While on, Android apps can use your Mac's [camera or microphone](Guide/Camera.md). The microphone starts off each boot.

### Location

Choose **No location** to stop updates. A [shared location](Guide/Location.md) can be a fixed place or your Mac's live position.

### Notifications

Click **Turn Off** to stop [mirroring](Guide/Notifications.md). While it is on, Notification Center receives the text of new public Android alerts and details of the app.

## What you type and play

You can't turn off input to Android. It receives what you type, click and play. The Mac keeps some recent typing in memory. A recognised password skips the Mac's input methods and dictation. The [data reference](DataDetails.md#typing) has the details.

## Pictures and sound

Android's pictures go to Mac windows and the graphics processor. When the engine uses a named shared memory buffer, other programs running as your Mac user can read the pictures there. This includes windows that Android protects from screenshots.

When the last viewer leaves, the current engine removes the buffer at the next skipped frame or during a check it runs about once a second. It also reads the first picture at boot and can keep it until the next check finishes. A window that accepts [GPU surfaces](../Tools/Engine/README.md#frames-in-iosurfaces) uses those instead and the engine frees the named buffer.

Both current engines keep speaker audio out of shared memory. Older engines without `private-sound` kept about ten seconds of the original sound there, even while muted.

Stopping Android normally removes the remaining buffer names. Programs that already have the memory open can keep reading it. After a crash or forced stop, Emulatte removes the names it knows for an engine it started. A picture in an unrecorded buffer can remain available until you restart your Mac.

## Apps on your Mac

You can't turn off the app list. Emulatte reads it even while Android is locked. It makes [Mac apps](DataDetails.md#apps) that Finder, the Dock and Spotlight can show. [Removing Emulatte data](Removal.md) clears the saved list and moves those Mac apps to the Trash.

## What apps learn about the device

Apps can read the same device names on every Emulatte. They can learn what kind of processor your Mac has and, with Mac graphics, the name of its graphics processor. Emulatte does not give Android your Mac's computer name, user name or serial number. Other machines see your Mac's network address.

The current engine gives each instance its own serial number and network addresses. The modem's IMEI is the same across instances. Android hides both the serial number and IMEI from ordinary apps. Privileged apps can read them. See [which identifiers a copy keeps](DataDetails.md#device-names) before you copy an instance.

## What Android can reach

The current engine blocks local network access by default. **Sharing > Local network** lets apps reach nearby devices and services on your Mac's network addresses. Restart Android after turning it on or off for an instance. macOS may ask separately.

Android can still use your Mac's DNS server. Access to the Mac's `127.0.0.1` needs a separate [engine option](../Tools/Engine/README.md#access-to-the-macs-own-servers). Older engines may allow local connections. Whoever starts an external engine controls its settings.

## Accessibility and screen capture

To withdraw permission, choose **Emulatte > Settings… > Android accessibility > Stop Sharing Android Text and Controls**. You can also turn off Emulatte Guest Service in **Android Settings > Accessibility**. The [VoiceOver guide](Guide/VoiceOver.md#stop-sharing) covers stopped instances, restores and backups.

When you use VoiceOver or Switch Control, Emulatte asks once per instance for permission to share Android text and controls. With permission, Mac accessibility clients can read text and use controls while Android is unlocked. This includes windows that block screenshots. It includes private notifications in the open notification shade, even with mirroring off. It also includes text that an app marks as sensitive for accessibility tools.

A recognised password field shows bullets, so its length and your selection are visible. An emoji can count as two bullets or more. If a web page or custom control shows a password before Android or Emulatte Keyboard recognises the field, the text can reach the Mac.

Other Mac tools may capture or share a visible Android window.

## Screenshots and recording

There is nothing to turn off, because the app has no screenshot or recording feature for Android windows today. Android's redaction can miss passwords.

## Settings and downloads

Turn off switches in **Android Runtime > Match this Mac** to stop later updates. Android keeps the last setting. Appearance, text size, Reduce Motion and Increase Contrast start on. Language, region and time format are optional. Android always receives your Mac's clock and time zone.

If you configure a download server, opening **Android Runtime** can fetch the image list and signature. You choose when to download images. **Get F-Droid** downloads an installer from `f-droid.org`. Servers can see your IP address and requested files.

Place searches go to Apple Maps. Enter latitude and longitude separated by a comma to skip the search.

## Local data and logs

Choose **Android Runtime > Show in Finder** to open an instance folder. Switching instances or setting one aside keeps its disks, settings and logs. Mac preferences can include paths and saved places. Emulatte also keeps [copies of unreadable settings](Guide/RecoveredSettings.md).

### Running sessions

Choose **Android > Stop Android** or **Android Runtime > Stop** to end a session Emulatte started. With the current release engine, Emulatte passes connections directly to the engine. It leaves no control or guest sockets in the runtime folder.

The developer engine keeps control, guest and console sockets open, even when Emulatte passes it connections. Older engines can also leave sockets open. Other programs running as your Mac user can use these sockets to see and control Android, including sending input or changing the location, without asking Emulatte. Android's lock blocks only some requests.

In a development build, choosing **Disconnect** for a **Running engine** leaves Android running. Stop it where you started it. A copy of Emulatte signed with Developer ID cannot connect to an engine you started separately.

Emulatte's processes also send each other identifiers and requests that other Mac programs can receive. Clipboard and notification text does not travel this way.

### Logs

You can't turn off these logs. Stop Android before deleting them from the instance folder.

Emulatte writes `kernel.log` and `engine.log` automatically, including before you unlock Android. The developer engine also writes `console.log`. These logs can hold system output, errors, file paths, refused network ports and app names.

Release images do not copy Android's system and app logs to the Mac on their own. The engine can still create an empty `logcat.log`.

Emulatte also writes to the macOS system log. Entries can include names found in the launcher folder, setup error codes and timing notes. Emulatte marks the names private, so macOS hides them by default. It does not hide the codes or timing notes.

## Diagnostics

**Help > Collect Diagnostics…** saves a ZIP where you choose. Emulatte doesn't upload it. The ZIP can contain Mac details, settings and engine logs. It asks for Android app logs only if you select them. The filters can miss identifiers and other personal information. Review every file before sharing. The [diagnostics guide](Guide/Diagnostics.md) lists the options.

## Development and lab builds

Release builds leave out these features. Use a release image and engine to avoid them.

Development images and [lab builds with the log stream](../Android/Image/release/README.md#services-that-report-to-the-host) write Android's system and app logs to `logcat.log` in the instance folder. These logs can include installed package names and personal data. This happens whether Android is locked or unlocked, without a diagnostics request. The log rotates to `logcat.1.log` at 16 MiB. Stop Android before deleting both files. Logging restarts at boot.

The developer engine can write speaker audio to a WAV file when started with `AVO_VMM_OUTPUT_WAV`. The recording follows the volume and mute settings.

The `--inspect` and `--probe` command-line flags work only in development builds of the Emulatte app. App launchers refuse them and `--diagnostics`.

## Removing data

Save what you need first. Then choose **Emulatte > Remove All Emulatte Data…**, or remove one instance in **Android Runtime**. Moving files to the Trash does not delete them until you empty it. Read [what removal deletes and keeps](Removal.md).
