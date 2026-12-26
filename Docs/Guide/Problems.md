# Get Android working again

Open **Android Runtime** in the library. If you closed the library, click Emulatte's menu bar icon and choose **Open Library**.

| What you see | What to try |
| --- | --- |
| An app is waiting or Android needs attention | Choose **Android > Show Android System** in the library. Unlock Android or answer the question there. If Android is paused, click **Resume**. |
| An app window went blank after going back | Choose **File > Reopen App** in that window. |
| An app won't open from the Dock | Check **Applications** in the selected [instance](Instances.md). The app may belong to another copy of Android. |
| **This Android instance can't start** | Use **Show in Finder** to identify the folder. Restore the whole instance from a backup if possible. **Set Aside and Start Fresh…** keeps the old folder and starts with empty data. It won't recover the old apps. |
| **This copy of Emulatte is incomplete. Reinstall Emulatte.** | Reinstall the Mac app. Keep your instance folders intact. |
| Android can't finish starting or stopping because the Mac is full | [Free space](Storage.md) on the disk that holds Android. Let Android continue on its own. |
| An install is waiting or failed | [Check installer messages](InstallProblems.md) before installing again. |

If Android stops responding, save what you can. Click **Stop** and wait before clicking **Start Android** again. Use **Force Stop…** only if a local Android won't stop. You can lose unsaved work.

## Find your files

In Finder, press Shift-Command-G and enter a path below. The tilde means your home folder.

- `~/Library/Application Support/Emulatte/` holds Android instances, game layouts and window records. Look in `Instances` for the Android folders. Leave files inside an instance together.
- `~/Applications/Emulatte/` holds the launchers for Android apps. The apps' data lives inside Android.

[Save a diagnostic report](Diagnostics.md) · [User guide](README.md)
