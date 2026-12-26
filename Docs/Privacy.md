# Privacy

Emulatte runs Android on your Mac. Android and its apps can send data over the internet. Keep personal data off the [repacked development image](../Android/Image/remix/README.md). It uses public test keys and starts adb. Use it on an isolated network.

## What you share

Choose what to share under **Sharing**. To switch instances, stop Android, choose **Android Runtime > Android instance** and start that instance. Turning sharing off won't erase data an app already received.

Android checks that the main Android user is active and unlocked before sharing clipboard text, files, folder contents, notifications or accessibility content, and before collecting logs you ask for. On images that allow a swipe lock, dismiss it first. Emulatte's image disables swipe. If Android cannot check the lock, it blocks sharing. The lock does not hold back the [app list and app details](#apps-on-your-mac).

Clipboard sync, notification mirroring, camera and location start off. Emulatte remembers choices per instance. Development builds can resume camera and live location sharing when reopened. In builds signed with Developer ID, turn them on again each time you open Emulatte. Manage Mac permissions in **System Settings > Privacy & Security**.

### Clipboard

Turn off clipboard sync to stop automatic copying. **Edit** still copies plain text once when you ask.

With sync on, switching to Emulatte can send Android text you copied elsewhere, including unmarked passwords. Text copied before you start Android or turn on sync is not sent automatically. The Mac app receives Android clipboard changes even while another Mac program is in front. It puts them on the Mac clipboard only while an Android window is in front and for one second after you switch away. Any other Mac program can read or keep text on the Mac clipboard.

### Files and apps

Android gets copies of your files only when you send, drop or install them. Sending a file creates a copy in Android Downloads. Dropping a file on an app window also gives that app read access to the copy. Dropped plain text goes straight to the app.

Emulatte does not strip metadata, so a photo or video can carry its capture date and GPS position. For photos and videos, Emulatte also sends the file's modification date.

You choose where to save a file from Android. Emulatte first writes a hidden partial file in the same folder. If clean-up fails, that file stays and Emulatte tells you where it is.

Installing an app sends the package's contents and split names to Android's installer. Copying game data exchanges file names, sizes and Android's free space. Uninstalling, force-stopping and clearing data send requests to Android.

### Shared folder

Click **Stop Sharing** to end folder sharing after Android finishes saving. Until then, Android can read, add and edit files in the folder and its subfolders for this session. Edits to the originals remain.

### Camera and microphone

Turn camera or microphone sharing off under **Sharing**. Restart Android after turning camera sharing on. The selected Mac camera turns on when Android opens it. Emulatte saves that camera's identifier and which way it faces in the instance record.

Android apps can record from your Mac while microphone sharing is on. Microphone sharing starts off each boot. Pausing Android keeps your choice for when it resumes. If the engine can't turn the microphone off, stop Android.

### Location

Choose **No location** to stop updates. You can share a fixed place or your Mac's live location, including speed and direction. **No location** keeps the saved place. If Android can't clear the last position, apps may still read it.

### Notifications

Click **Turn Off** to stop mirroring and clear mirrored alerts. Turn mirroring on in both systems to use it. Notification Center then receives the app's name, its package identifier, and the title and text of new public alerts. A crash can leave alerts in Notification Center until Emulatte reconnects. Clicking or dismissing a mirrored alert on the Mac sends that action to Android.

Revoke Emulatte Guest Service's broad notification access separately in Android Settings. When Emulatte detects that Android has withdrawn it, Emulatte clears mirrored alerts and turns off mirroring. To resume, restore access in Android and choose **Turn On…** in **Sharing**.

## What you type and play

You can't turn off input to Android. It receives what you type, click, scroll, touch and press on a game controller in its windows. Dictated and composed text goes to Android too.

For typing, the Mac receives the focused field's app package, input type, password status, available actions and cursor position. Android does not send these while locked. The Mac keeps recent ordinary typing in memory until a click, a change of field or a similar reset. It trims older typing past 4,096 UTF-16 units, although one long insertion can stay whole. A recognised password does not pass through the Mac's input methods or dictation.

Turn off **Game > Enable Game Controls** to stop mapped controls. Game controls and **Game > Shake** can send simulated tilt, shake and motion to Android's sensors. Emulatte reads no physical motion sensor.

Game profiles and drafts on your Mac hold bindings, layouts, recorded touches and their timing. Instances with the same app share them. They stay until you discard or remove them. Exported layouts stay where you put them.

## Pictures and sound

Stop Android to remove Android's pictures and sound from shared memory. No setting turns these copies off. Other programs running as your Mac user can open that shared memory.

Android's display pixels go to Mac windows, the graphics processor and shared memory for as long as each display exists. This includes windows that Android protects from screenshots.

Android's speaker audio goes to the engine and into shared memory that holds about the last ten seconds. It keeps the original sound there even while you mute Android. The Mac also caches compiled graphics shaders until [you remove Emulatte data](#uninstall).

## Apps on your Mac

You can't turn off the app list. [Removing Emulatte data](#uninstall) deletes what Emulatte saved from it.

Emulatte reads the list of launchable Android apps automatically, even while Android is locked. The list includes packages, activities, names, categories, versions and whether an app is built in. Preferences keep package and activity names for each instance.

Emulatte makes Mac apps in `~/Applications/Emulatte`. They hold each Android app's name, icon, package, activity, version and instance identity. Finder, the Dock and Spotlight can show them before you open the apps. macOS may keep its registrations for a while after removal. Android app names also become Mac window titles and menu items.

Opening **App Info** reads the app's installation dates, granted permissions, activities, version and storage use, even while Android is locked. Android also sends display IDs, sizes, orientation and density to place windows. Emulatte reads the names of your installed Mac apps to avoid two apps with the same name.

Emulatte saves window positions and sizes with the monitor's identifier or name, its visible area, the interface size, the locked shape and **Always on Top**. These go in launcher preferences and in `Window-<bundle-id>.json` files under Application Support/Emulatte.

## What Android can reach

The current engine blocks local network access by default. **Sharing > Local network** lets apps reach nearby devices and services on your Mac's network addresses. Restart Android after turning it on or off for an instance. macOS may ask separately.

Android can still use your Mac's DNS server. Access to the Mac's `127.0.0.1` needs a separate [engine option](../Tools/Engine/README.md#access-to-the-macs-own-servers). Older engines may allow local connections. Whoever starts an external engine controls its settings.

## Accessibility and screen capture

To withdraw permission, choose **Emulatte > Settings… > Android accessibility > Stop Sharing Android Text and Controls**. You can do this while a local instance is stopped. Select it in **Android Runtime** first. If another program runs Android, connect to that instance first.

When you use VoiceOver or Switch Control, Emulatte asks once per instance for permission to share Android text and controls. With permission, Mac accessibility clients can read text and use controls while Android is unlocked. This includes windows that block screenshots and private notifications in the open notification shade, even with mirroring off. It also includes text that an Android app marks as sensitive for accessibility tools.

A recognised password field shows one bullet for each character, so its length and your selection are visible. Android can mark a field as a password, and Emulatte Keyboard can identify one from the input type of the focused field. If a web page or a custom control shows a password before either recognises it, the text can reach the Mac.

Turning VoiceOver and Switch Control off pauses sharing.

You can also turn off Emulatte Guest Service in **Android Settings > Accessibility**. Once Emulatte detects the change, sharing stays off until you choose **Share Android Text and Controls…** in Emulatte Settings and give permission again. If you switch another accessibility service on or off as the session closes, Emulatte may ask for permission again even if you left the service on.

If you [go back to an earlier Android version](Instances.md), Emulatte turns off accessibility sharing. It restores your choice if the engine refuses and confirms that the disks have not changed. An automatic return from an update that never started keeps your choice. If Android gets a new identity or you switch connection modes, Emulatte won’t repeat the prompt or carry over an approval. Use Settings to share again.

Before restoring a backup outside Emulatte, stop sharing in Settings. An old disk can still contain a permission you withdrew later.

Older builds without this section can share automatically when VoiceOver or Switch Control is on.

Other Mac tools may capture or share a visible Android window.

## Screenshots and recording

Emulatte has no screenshot or recording feature for Android windows today. Android's redaction alone can't guarantee that every frame hides passwords.

On 26 December 2026 a lab test on an M3 Pro mirrored an Android display through Android's own protected-content path. It used coloured markers without real passwords. The table counts delivered frames that showed the marker.

| Test case | Frames showing the marker | Frames delivered |
| --- | ---: | ---: |
| Protected window | 0 | 9,921 |
| Ordinary Android password field | 0 | 9,729 |
| Compose 1.7.8 password field | 4,680 | 9,729 |
| WebView 149 password field | 4,786 | 10,289 |

Android never blanked the Compose or WebView password fields. It looks for a signal that Compose 1.7.8 password fields don't send and WebView 149 turns off by default.

When a password field appeared in a window that was already visible, the marker showed for one frame in 21 of 200 appearances. Android applied protection just after the first draw.

Unplugging or disabling the mirrored display ended the stream. Across 100 such interruptions, none of the 795 delivered frames showed Android's main screen. Five other cases gave no usable evidence. The test didn't cover protected video.

## Settings and downloads

Android receives your Mac's clock and time zone. In **Android Runtime > Match this Mac**, appearance, text size, Reduce Motion and Increase Contrast start on. Language, region and time format are optional. Turning off a switch leaves the last setting in Android.

If Emulatte can’t read these choices, it turns off Match this Mac. When you save new choices, the Mac preference `hostStateRequiresOptIn` keeps the switches off for other instances, including new ones, until you turn them on.

If you configure a download server, Android setup and update checks can fetch the image list and signature automatically. You choose when to download images. **Get F-Droid** downloads an installer from `f-droid.org`. Servers can see your IP address and requested files.

Place searches go to Apple Maps. Enter a valid latitude and longitude in decimal degrees, separated by a comma, to skip the search.

## Local data and logs

Choose **Android Runtime > Show in Finder** to open an instance folder under `~/Library/Application Support/Emulatte/Instances`. Switching instances or setting one aside keeps its disks, settings and logs. Mac preferences can include paths and saved places.

Before replacing unreadable runtime, location, sharing, sound, window or launcher preferences, Emulatte saves a copy under `~/Library/Application Support/Emulatte/Recovered Settings`. Copies can contain paths, places and app names. Emulatte keeps up to four copies per setting and up to 128 files or 256 MiB overall. When space runs short, it removes as few copies as it can, so a newer large copy can go before older small ones. It removes a setting’s only copy only if removing spare copies isn’t enough. Locked copies can remain above these limits. If they alone keep the folder over 256 MiB, Emulatte doesn’t remove other copies to free space. Personal files don’t count. Emulatte manages these copies even if you edit them. Move any copy you want to keep out of Recovered Settings first. For values over 64 MiB, Emulatte moves an existing record or saves a preference once if that leaves at least 1 GiB free. These larger files count toward the file limit only. If preservation fails, the original stays in place.

### Running sessions

Stop Android to end the session. While Android runs, a private session file and temporary sockets hold the session and instance identifiers, the runtime folder path, the manager's process ID and any active accessibility permission. Other programs running as your Mac user can reach these. They can use the sockets to ask Android for data and actions, subject to Android's prompts and lock checks.

Emulatte's processes send each other session and instance identifiers, process IDs, display ports, clipboard change counts and requests such as switching instances. Other Mac programs can receive these messages. Clipboard and notification text does not travel this way.

### Logs

You can't turn off these logs. Stop Android before deleting log files from the instance folder.

Emulatte writes `kernel.log`, `console.log` and `engine.log` automatically, including before you unlock Android. They can hold kernel and console output, engine errors, paths to graphics files, refused network ports and disk positions. The folder can also contain older copies and the last engine exit in `EngineExit.json`.

Release images do not copy Android's system and app logs to the Mac on their own. The engine can still create an empty `logcat.log`.

Emulatte also writes to the macOS system log. Entries can include names found in the launcher folder, setup error codes and timing notes. Emulatte marks some of these as public, so macOS does not hide them.

## Diagnostics

**Help > Collect Diagnostics…** saves a ZIP where you choose. Emulatte doesn't upload it. It can contain Mac and display details, runtime settings, engine and session status, performance counters, Android release and rollback history, and up to 512 KiB from the end of each kernel, console and engine log, including older copies.

The ZIP skips both logcat files. **Include Android logs with app names, account names and anything apps print** starts off. Select it and click **Collect** to request up to five minutes of app, system and crash messages while Android is running and unlocked. Check Android System for a permission prompt. Android remembers your answer for one minute.

Android accepts one log request at a time. Emulatte waits up to 60 seconds. If the reader reported its final size, even for no messages, wait 60 seconds after the request ends. If the reader stops before reporting the size, wait 360 seconds. If the guest service dies during collection, the six minutes start when it restarts. Sleep doesn't count.

Review up to 512 KiB of filtered text for `android.log` before choosing **Save…**. If the log is unavailable, you can still choose **Save Without Log…**. You can cancel before saving.

Crash summaries and Android package names are separate options. Including package names keeps more lines about apps, websites and files. Filters can miss messages and secrets. Review every file before sharing.

The command-line option `--diagnostics <output.zip>` accepts `--include-apps` and `--include-crashes`. It never requests Android logs.

`--probe <socket-folder>` prints app names, components and display details from a running Android to the terminal, even while Android is locked. `--inspect <package>` prints details of package files on your Mac, such as names, identifiers and permissions.

## Development and lab builds

This section does not apply to release builds. To avoid these logs, use a release image and engine.

Development images and [lab builds with the log stream](../Android/Image/release/README.md#services-that-report-to-the-host) write Android's system and app logs to `logcat.log` in the instance folder. These logs can include installed package names and personal data. This happens whether Android is locked or unlocked, without a diagnostics request. The log rotates to `logcat.1.log` at 16 MiB. Stop Android before deleting both files. Logging restarts at boot.

The developer engine can write speaker audio to a WAV file when started with `AVO_VMM_OUTPUT_WAV`.

## Removing data

Save what you need first. Stop Android, choose the instance in **Android Runtime**, then click **Remove Instance…**. Check the name and ID before clicking **Move to Trash**. The Trash still holds the Android apps, accounts and files until you empty it. You can [put the folder back](Instances.md#rename-or-remove-an-instance). Putting the folder back won’t restore its settings or launchers. If another folder has the same UUID, Emulatte keeps shared Mac preferences, including sharing permissions. Otherwise it clears them. Other instances keep their launchers and window positions. Exported files and shared game controls stay where they are.

## Uninstall

Open the library and choose **Emulatte > Remove All Emulatte Data…** before
moving Emulatte to the Trash. Review the sizes and stop Android if asked.
Cancel keeps the data. Clear **Android instances** to keep every instance,
including folders set aside during recovery, their disks, logs, `Instance.json`
records, update files and downloaded images with their signed installation
records. These let Emulatte find the instances and finish setup after a
reinstall. Select an instance again in **Android Runtime**. If you supplied
your own engine, images or key, choose them again. Camera and local network
choices stay with each instance you keep. Each instance that remains also
keeps your decision about sharing Android text and controls, even if its
move to the Trash failed.

If the list changes while the question is open, Emulatte asks again. If a
current instance has a pending update or cannot be removed, cancel or keep
all instances and remove the other data. For an update in a folder set aside
earlier, Emulatte asks again before moving both Android versions to the
Trash. Finder copies and folders with unrecognised dates stay in place and
appear in the report. Stop a running engine before either choice.

If you mounted a volume inside a cache folder, eject it and try again.
Emulatte skips folders that contain a mounted volume.

Sizes use the same disk measurement as Android Runtime. They are upper bounds
because cloned disks can share blocks. Moving files to the Trash only frees
space when you empty it.
After Emulatte quits, drag the app to the Trash. Dragging the app alone cannot
run the cleanup command.

In this table, support means `~/Library/Application Support/Emulatte`. A
launcher key is 32 lowercase hexadecimal characters. The preference domains
are `org.local.emulatte` and `org.local.emulatte.launcher.h<key>`.

| Location | What happens |
| --- | --- |
| Support, `Instances/<UUID>` and folders with a set-aside date | Clear Mac settings and permissions, then move to Trash with the instance record, disks, update files, locks and logs. These include the engine, console, kernel and Android logs and the last exit and version records. Emptying the Trash permanently removes them. |
| `~/Applications/Emulatte/<key>` | Move generated app bundles, icons and staging files to Trash. Keep unrelated files. macOS manages Launch Services registrations and Spotlight results. They may take time to disappear. |
| Support, `ImageStore` and `TestImageStore` | Delete downloaded Android images, manifests, chunks and unfinished downloads. Keep images, keys, renderers and engines you selected elsewhere. |
| Support, `Controls` and `Window-<domain>.json` | Move game control layouts and drafts to the Trash. Permanently delete window positions. |
| Support, `Recovered Settings` | Delete recovered preferences and unfinished copies. Keep unrelated files. |
| Support, `Session.json`, its partial writes, `Displays`, `Manager.lock` and `Launchers.lock` | Delete session records, the accessibility grant and display and app lock files after shutdown. |
| `~/Library/Preferences/<domain>.plist` and `~/Library/Saved Application State/<domain>.savedState` | Clear app and launcher defaults, including window settings, saved locations and the launcher list. Keep accessibility choices for remaining instances and marks for protected files. Delete saved window state. |
| `~/Library/Caches/<domain>` | Delete app and launcher caches, including GPU files and GetApps installers. |
| The system temporary folder for this Mac account | Delete Emulatte's marked `ap.XXXXXX` runtime folders, including control, vsock and optional console sockets, the boot public key and frame names. Delete leftover `emulatte-engine-`, `emulatte-key-` and `emulatte-diagnostics-` folders ending in a UUID. Keep unmarked and externally supplied runtime folders. |
| Shared memory | Normal engine shutdown releases frame buffers named `/avo.<pid>.<display>.<generation>` and the sound buffer `/avo.<pid>.audio`. Emulatte also cleans up known names on engine exit. Removal never guesses names from old process IDs. |
| Login and notifications | Turn off Open at Login and clear Emulatte notifications. macOS keeps its own background item history and permission records. |
| Left in place | Shared folder contents, exported game control layouts, files saved from Android to a folder you chose, diagnostics archives and original image folders. The shared folder choice lasts for one session. Emulatte saves no bookmark or Keychain item. |
| Files saved or shared inside Emulatte storage | For those choices Emulatte keeps hashes of overlapping paths in preferences. It skips those items during removal, lists them for review and keeps their marks for future removals. If you delete a saved file yourself, the next complete scan drops its mark. Older versions did not mark exports. Move personal files out of app storage before removal if they could be mistaken for working files. |
| `~/Library/Logs/DiagnosticReports` and the system log | Leave macOS crash reports and system logs alone. Emulatte reads reports for diagnostics and does not maintain a separate Library/Logs folder. |

To do this by hand, stop Android, quit Emulatte and its launchers, then use
**Finder > Go > Go to Folder** to visit the locations above. Move the listed
folders and files to the Trash. Check for other files before removing their
parents. Use `defaults delete org.local.emulatte` in Terminal and repeat
`defaults delete` with each full launcher domain shown in Preferences.
Use `open "$TMPDIR"` to inspect temporary files. Only remove a socket folder
with the `.emulatte-runtime` marker. Remove any Dock shortcuts yourself.
Check the Trash before emptying it. Restoring a folder does not restore
preferences that were cleared.

In **System Settings > General > Login Items & Extensions**, remove Emulatte
from Open at Login. Clear its alerts in Notification Centre. An app cannot
erase system permission records. In **System Settings > Privacy & Security**,
turn off access for Emulatte and its launchers under the relevant permissions,
including Camera, Microphone, Location Services and Local Network. Review
**System Settings > Notifications** separately.
