# Get Android working again

Open **Android Runtime** in the library. If you closed the library, click Emulatte's menu bar icon and choose **Open Library**.

| What you see | What to try |
| --- | --- |
| An app is waiting or Android needs attention | Choose **Android > Show Android System** in the library. Unlock Android or answer the question there. If Android is paused, click **Resume**. |
| An app window went blank after going back | Choose **File > Reopen App** in that window. |
| **Reopen App** fails after an app update | Open **Applications** in the Emulatte library, click **Refresh** and open the app from the list. |
| An app won't open from the Dock | If Emulatte is switching instances, wait for it to finish and try again. If you moved or copied the launcher, open the app from **Applications** in the library instead. |
| A launcher belongs to an instance you removed or set aside | Choose **Move to Trash** to remove the launcher. If you restore the instance, open the app from the library to make a new launcher. |
| **Emulatte couldn't read saved settings** | Click **Show in Finder**. [Check which settings changed](RecoveredSettings.md) before starting Android. |
| The app details or game data list were too large | Close the window. Select the app in **Applications** and choose **File > Get Info** again. The game files you saw may be from the last successful check. |
| **This Android instance can't start** | Use **Show in Finder** to identify the folder. Restore the whole instance from a backup if possible. **Set Aside and Start Fresh…** needs the Android image folder. If Emulatte asks for it, choose that folder first. Starting fresh keeps the old folder and starts Android with empty data. It won't recover the old apps. |
| **This copy of Emulatte is incomplete. Reinstall Emulatte.** | Reinstall the Mac app. Keep your instance folders intact. |
| Android can't finish starting or stopping because the Mac is full | [Free space](Storage.md#when-the-mac-disk-is-full) on the disk that holds Android, even if macOS still shows space left. Give Android time to try again. |
| An install is waiting or failed | [Check installer messages](InstallProblems.md) before installing again. |

If Android stops responding, save what you can. Click **Stop** and wait before clicking **Start Android** again. Use **Force Stop…** only if a local Android won't stop. You can lose unsaved work.

## When a file won't save

If you see **Couldn't save the file from Android**, read the message below it. If you were installing an app or downloading Android, check the message in **Installer** or **Android Runtime**.

| What you see | What to try |
| --- | --- |
| **Android couldn’t replace a shared file** | The drive can't swap files in one step. The original is still in place. Save under a new name in Android, even if the app says it saved. |
| **Android didn’t confirm a shared file save** | Check the new file on your Mac before saving again. If Emulatte kept the previous version, open **Sharing > Temporary save locations** and click **Show in Finder**. Move it somewhere safe. [Share the folder again](Folder.md) to reconnect. |
| **Emulatte couldn't check the available space here. Android didn't report the file size.** | Choose another location for the file. |
| **The file is larger than the `<size>` this disk has room for. Free up space or choose another disk.** | The size shown is the limit for this transfer. [Make room on your Mac](Storage.md#when-the-mac-disk-is-full), then try again. |
| **The file is larger than Android reported. Emulatte couldn't check the available space here.** | Save to another location where Emulatte can check the free space. |
| **There isn't enough space available on this disk.** | [Free up space](Storage.md#when-the-mac-disk-is-full) or choose another disk, then try again. |
| **Emulatte couldn't delete an unfinished file** | In Finder, open the folder in the alert. Press Command-Shift-Period if the file is hidden. Move only the file named in the alert to the Trash. |
| **Emulatte couldn't check the available space on this Mac, so it didn't unpack the package.** | Try again. If this keeps happening, restart your Mac. |
| **There isn't enough space available to unpack this package.** | Free up space on your Mac and choose the package again. |
| **Emulatte couldn't check the available space on this Mac, so it didn't download the Android system files.** | Try again. If this keeps happening, restart your Mac. |
| **There isn't enough space available to save the Android system files.** | Free up space on your Mac and try the download again. |

## Find your files

In Finder, press Shift-Command-G and enter a path below. The tilde means your home folder.

- `~/Library/Application Support/Emulatte/` holds Android instances, game layouts and window records. Look in `Instances` for the Android folders. Leave files inside an instance together.
- `~/Applications/Emulatte/` holds a separate launcher for each app in each instance. Leave the launchers there. [Opening one](Instances.md#open-an-app-from-the-dock) can switch instances.

[Save a diagnostic report](Diagnostics.md) · [User guide](README.md)
