# Remove Emulatte from your Mac

To remove one Android app, [uninstall it](Uninstall.md). To remove just one copy of Android, use [Remove Instance…](Instances.md) instead.

Save files you want to keep outside Emulatte's folders. [Export game layouts](Layouts.md) before you start. Move any [recovered settings](RecoveredSettings.md) you want to keep out of Emulatte's folders. Emulatte deletes its recovered copies even if you keep Android instances. Check your backups. Some items are deleted permanently.

1. In the library, choose **Emulatte > Remove All Emulatte Data…**. If asked, click **Stop Android**. This step only stops Android. Choose the command again.
2. If the scan takes longer than 0.3 seconds, Emulatte shows **Checking what Emulatte has stored…** for at least one second unless you click **Cancel**. You can also cancel while Emulatte waits for launcher cleanup. Nothing has been removed yet.
3. Review the list and sizes. **Android instances** starts selected when removal is available. Clear it to keep your Android apps, data, logs, downloaded images, camera and network choices and accessibility permission choice. If Emulatte can't safely remove the instances, it can offer to keep them all.
4. Click **Remove Data**. With **Android instances** selected, the folders go to the Trash, including both versions of a waiting update. Emulatte permanently deletes downloaded Android images.
5. If you see **Some items remain**, use **Show in Finder** when offered to check the recovered settings left behind. Click **Quit Emulatte** and move Emulatte itself to the Trash. Remove its Dock shortcuts. Check the Trash before emptying it.

## What happens either way

Emulatte moves app launchers, game layouts and drafts to the Trash. It deletes settings, records and caches, turns off login startup and clears its notifications. Restoring a folder from the Trash doesn't restore deleted preferences.

Your shared folder, files saved to locations you chose, exported layouts, diagnostics ZIPs and original Android folders stay on the Mac. macOS keeps its own permission records and crash reports. Review **System Settings > Privacy & Security** and **System Settings > Notifications** separately.

[Full removal details](../Privacy.md#removing-data) · [User guide](README.md)
