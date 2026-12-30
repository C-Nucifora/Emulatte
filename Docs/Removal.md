# Remove Emulatte data

These are the full details of what removal deletes and keeps. For the short steps, see [Remove Emulatte from your Mac](Guide/Remove.md).

## Removing data

Save what you need first. Stop Android, choose the instance in **Android Runtime**, then click **Remove Instance…**. Check the name and ID before clicking **Move to Trash**. The Trash still holds the Android apps, accounts and files until you empty it. You can [put the folder back](Instances.md#rename-or-remove-an-instance). Putting the folder back won't restore its settings or launchers. If another folder has the same UUID, Emulatte keeps shared Mac preferences, including sharing permissions. Otherwise it clears them. Other instances keep their launchers and window positions. Exported files and shared game controls stay where they are.

## Uninstall

Open the library and choose **Emulatte > Remove All Emulatte Data…** before
moving Emulatte to the Trash. Review the sizes and stop Android if asked.
Cancel keeps the data. Clear **Android instances** to keep every instance,
including folders set aside during recovery, their disks, logs, [device
identifier seeds](DataDetails.md#device-names), `Instance.json` records,
update files and downloaded images with their signed installation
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
| Support, `Instances/<UUID>` and folders with a set-aside date | Clear Mac settings and permissions, then move the folder to the Trash with its instance record, `identity` seed, disks, update files, locks, logs and last exit and version records. Emptying the Trash permanently removes them. |
| `~/Applications/Emulatte/<key>` | Move generated app bundles, icons and staging files to Trash. Keep unrelated files. macOS manages Launch Services registrations and Spotlight results. They may take time to disappear. |
| Support, `ImageStore` and `TestImageStore` | Delete downloaded Android images, manifests, chunks and unfinished downloads. Keep images, keys, renderers and engines you selected elsewhere. |
| Support, `Controls` and `Window-<domain>.json` | Move game control layouts and drafts to the Trash. Permanently delete window positions. |
| Support, `Recovered Settings` | Delete recovered preferences, extra game control drafts and unfinished copies. Keep unrelated files. |
| Support, `Session.json`, its partial writes, `Displays`, `Manager.lock` and `Launchers.lock` | Delete session records, the accessibility grant and display and app lock files after shutdown. |
| `~/Library/Preferences/<domain>.plist` and `~/Library/Saved Application State/<domain>.savedState` | Clear app and launcher defaults, including window settings, saved locations and the launcher list. Keep accessibility choices for remaining instances and marks for protected files. Delete saved window state. |
| `~/Library/Caches/<domain>` | Delete app and launcher caches, including GPU files and GetApps installers. |
| The system temporary folder for this Mac account | Delete Emulatte's marked `ap.XXXXXX` runtime folders, including the boot public key, frame names and any sockets left by developer or older engines. Delete leftover `emulatte-engine-`, `emulatte-key-` and `emulatte-diagnostics-` folders ending in a UUID. Keep unmarked and externally supplied runtime folders. |
| Shared memory | Normal shutdown removes the names of frame buffers `/avo.<pid>.<display>.<generation>`. Only older engines also create a sound buffer. After an engine it started exits, Emulatte removes known frame names and the old sound name `/avo.<pid>.audio`. [Unrecorded buffers can remain until your Mac restarts](Privacy.md#pictures-and-sound). Removal never guesses names from old process IDs. |
| Login and notifications | Turn off Open at Login and clear Emulatte notifications. Emulatte does not remove macOS permission records. |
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
from Open at Login. Clear its alerts in Notification Center. Emulatte cannot
erase system permission records. In **System Settings > Privacy & Security**,
turn off access for Emulatte and its launchers under the relevant permissions,
including Camera, Microphone, Location Services and Local Network. Review
**System Settings > Notifications** separately.

[Privacy](Privacy.md)
