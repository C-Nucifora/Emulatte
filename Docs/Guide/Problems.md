# Get Android working again

Open **Android Runtime** in the library. If you closed the library, click Emulatte's menu bar icon and choose **Open Library**.

| What you see | What to try |
| --- | --- |
| An app is waiting or Android needs attention | Choose **Android > Show Android System** in the library. Unlock Android or answer the question there. If Android is paused, click **Resume**. |
| An app window went blank after going back | Choose **File > Reopen App** in that window. |
| An app won't open from the Dock | If Emulatte is switching instances, wait for it to finish and try again. If you moved or copied the launcher, open the app from **Applications** in the library instead. |
| A launcher belongs to an instance you removed or set aside | Choose **Move to Trash** to remove the launcher. If you restore the instance, open the app from the library to make a new launcher. |
| **Emulatte couldn't read saved settings** | Click **Show in Finder**. [Check which settings changed](RecoveredSettings.md) before starting Android. |
| The app details or game data list were too large | Close the window. Select the app in **Applications** and choose **File > Get Info** again. The game files you saw may be from the last successful check. |
| **This Android instance can't start** | Use **Show in Finder** to identify the folder. Restore the whole instance from a backup if possible. **Set Aside and Start Fresh…** keeps the old folder and starts with empty data. It won't recover the old apps. |
| **This copy of Emulatte is incomplete. Reinstall Emulatte.** | Reinstall the Mac app. Keep your instance folders intact. |
| Android can't finish starting or stopping because the Mac is full | [Free space](Storage.md#when-the-mac-disk-is-full) on the disk that holds Android, even if macOS still shows space left. Give Android time to try again. |
| An install is waiting or failed | [Check installer messages](InstallProblems.md) before installing again. |

If Android stops responding, save what you can. Click **Stop** and wait before clicking **Start Android** again. Use **Force Stop…** only if a local Android won't stop. You can lose unsaved work.

## Find your files

In Finder, press Shift-Command-G and enter a path below. The tilde means your home folder.

- `~/Library/Application Support/Emulatte/` holds Android instances, game layouts and window records. Look in `Instances` for the Android folders. Leave files inside an instance together.
- `~/Applications/Emulatte/` holds a separate launcher for each app in each instance. Leave the launchers there. [Opening one](Instances.md#open-an-app-from-the-dock) can switch instances.

[Save a diagnostic report](Diagnostics.md) · [User guide](README.md)
