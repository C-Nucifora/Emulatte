# Privacy

Emulatte runs Android on your Mac. Android and its apps can send data over the internet. Keep personal data off the [repacked development image](../Android/Image/remix/README.md). It uses public test keys and starts adb. Use it on an isolated network.

## What you share

To switch instances, stop Android and choose **Android Runtime > Android instance**. Start that instance and open **Sharing**. Turning sharing off won't erase data an app already received.

| Feature | What it shares |
| --- | --- |
| Clipboard | Use **Edit** to copy plain text once. With sync on, switching to Emulatte can send text copied elsewhere, including unmarked passwords. Text copied before starting Android or turning on sync stays on the Mac. Android can replace your Mac clipboard while an Android window is in front and for one second after you switch away. |
| Files | Sending a file creates a copy in Android Downloads. Dropping it on an app can also give that app access. You choose where to save incoming files on your Mac. |
| Shared folder | Android can read, add and edit files in the folder and its subfolders for this session. Wait for saves to finish before clicking **Stop Sharing**. Edits to the originals remain. |
| Camera | Restart Android after enabling sharing. The selected Mac camera turns on when Android opens it. |
| Microphone | Android apps can record from your Mac. Sharing starts off each boot. Pausing Android keeps your choice for when it resumes. If the engine can't turn the microphone off, stop Android. |
| Location | Share a fixed place or your Mac's live location, including speed and direction. **No location** stops updates but keeps the saved place. If Android can't clear the last position, apps may still read it. |
| Notifications | Opt in on both systems to show the app name, title and text of new public alerts on your Mac. **Turn Off** stops mirroring. Revoke Emulatte Guest Service's broad notification access separately in Android Settings. |

Clipboard sync, notification mirroring, camera and location start off. Emulatte remembers choices per instance. Development builds can resume camera and live location sharing when reopened. In builds signed with Developer ID, turn them on again each time you open Emulatte. Manage Mac permissions in **System Settings > Privacy & Security**.

When Emulatte detects that Android has withdrawn notification access, it clears mirrored alerts and turns off mirroring. To resume, restore access in Android and choose **Turn On…** in **Sharing**.

## What Android can reach

The current engine blocks local network access by default. **Sharing > Local network** lets apps reach nearby devices and services on your Mac's network addresses. Restart Android after turning it on or off for an instance. macOS may ask separately.

Android can still use your Mac's DNS server. Access to the Mac's `127.0.0.1` needs a separate [engine option](../Tools/Engine/README.md#access-to-the-macs-own-servers). Older engines may allow local connections. Whoever starts an external engine controls its settings.

## Accessibility and screen capture

When you use VoiceOver or Switch Control, Emulatte asks once per instance for permission to let macOS read text and use controls while Android is unlocked. This includes windows that block screenshots and private notifications in the open notification shade, even with mirroring off. Emulatte masks recognised password fields. If the guest service first sees a password already revealed, the text can reach the Mac.

Turning both Mac features off pauses sharing. To withdraw permission, choose **Emulatte > Settings > Android accessibility > Stop Sharing Android Text and Controls**. You can do this while a local instance is stopped. Select it in **Android Runtime** first. If another program runs Android, connect to that instance first.

You can also turn off Emulatte Guest Service in **Android Settings > Accessibility**. Once Emulatte detects the change, sharing stays off until you choose **Share Android Text and Controls…** in Emulatte Settings and give permission again. If you switch another accessibility service on or off as the session closes, Emulatte may ask for permission again even if you left the service on.

[Going back to an earlier Android version](Instances.md) turns off sharing for that instance. If Android gets a new identity or you switch connection modes, Emulatte won’t repeat the prompt or carry over an approval. Use Settings to share again.

Before restoring a backup outside Emulatte, stop sharing in Settings. An old disk can still contain a permission you withdrew later.

Older builds without this section can share automatically when VoiceOver or Switch Control is on.

Emulatte keeps screenshots, recording and game controls editor previews off on displays where it cannot confirm that Android removed protected content from each frame. Other Mac tools may still capture or share the visible window.

## Settings and downloads

Android receives your Mac's clock and time zone. In **Android Runtime > Match this Mac**, appearance, text size, Reduce Motion and Increase Contrast start on. Language, region and time format are optional. Turning off a switch leaves the last setting in Android.

If you configure a download server, Android setup and update checks can fetch the image list and signature automatically. You choose when to download images. **Get F-Droid** downloads an installer from `f-droid.org`. Servers can see your IP address and requested files.

Place searches go to Apple Maps. Enter a valid latitude and longitude in decimal degrees, separated by a comma, to skip the search.

## Local data and logs

**Android Runtime > Show in Finder** selects the instance folder under `~/Library/Application Support/Emulatte/Instances`. Switching instances or setting one aside keeps its disks, settings and logs. Mac preferences can include paths and saved places. Spotlight may show app names and icons before you open the apps.

Release images do not continuously copy Android system and app messages to the Mac. The engine can still create an empty `logcat.log`.

Development images and [lab builds with the log stream](../Android/Image/release/README.md#services-that-report-to-the-host) save these messages even without diagnostics. Apps can log personal data. Stop Android before deleting `logcat.log` and `logcat.1.log` from the instance folder. Logging restarts at boot.

The folder can also contain `kernel.log`, `console.log`, `engine.log`, older copies and the last engine exit in `EngineExit.json`.

## Diagnostics

**Help > Collect Diagnostics** saves a ZIP where you choose. Emulatte doesn't upload it. It can contain Mac and display details, runtime settings, engine and session status, performance counters, Android release and rollback history, and up to 512 KiB from the end of each kernel, console and engine log, including older copies.

The ZIP skips both logcat files. **Include Android logs** starts off. It requests up to five minutes of app, system and crash messages while Android is running and unlocked. Android may ask permission and remembers your answer for one minute. Wait a minute after collection finishes before requesting Android logs again. If collection stops before Android responds, wait six minutes. Time asleep does not count. If you try sooner, you can still save the other diagnostics. Emulatte shows up to 512 KiB of filtered text for `android.log`. You can cancel before saving.

Crash summaries and Android package names are separate options. Including package names keeps more lines about apps, websites and files. Filters can miss messages and secrets. Review every file before sharing.

## Removing data

Save what you need first. To remove one instance, locate it with **Show in Finder**, stop Android, quit Emulatte and move only that folder to the Trash. This removes its apps, accounts and files from Emulatte. Mac preferences, launchers and exported files can remain.

For a full removal, turn off **Open at Login**, stop Android and quit Emulatte. Trash the app and use Finder's **Go > Go to Folder** to check these locations.

| Location | What to remove |
| --- | --- |
| `~/Library/Application Support/Emulatte` | The whole folder, including every instance, image download and game control profile |
| `~/Applications/Emulatte` | Android app launchers |
| `~/Library/Caches/org.local.emulatte` | Installer and graphics caches |
| `~/Library/Preferences` | `org.local.emulatte.plist` and preferences starting with `org.local.emulatte.launcher.h` |
| `~/Library/Logs/DiagnosticReports` | This installation's Emulatte, PlayerLauncher, avo-vmm and avo-vmm-dev crash reports |

Check saved diagnostics, exported files and original image folders separately. Stop any external engine before removing its data folder.
