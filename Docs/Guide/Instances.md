# Keep separate copies of Android

An instance is a copy of Android with its own apps and data. Keep separate instances for different uses. Emulatte runs one at a time.

## Start another copy

1. Save your work. Open **Android Runtime** in the library and click **Stop**. Wait for Android to stop.
2. Choose **Set Up Another Android…**, then **Set Up Android** to confirm an empty data disk. Your existing instances stay on the Mac.
3. [Set up Android](Start.md) and choose the storage size for the new instance.

## Switch back

Stop Android. Choose the copy you want under **Android instance** and click **Start Android**. If two names match, use the short ID to tell them apart. With Android stopped, use **Rename Instance…** to give a copy a clearer name.

If you expected to see your apps and Emulatte asks to set up an empty data disk, click **Cancel**. An empty disk won't recover your apps or files. **Keep Android Ready** won't replace missing disks either.

Check the selected instance, then use **Manage Instances > Show in Finder** to look for its disks. If they're missing, restore the whole instance folder from a backup while Android is stopped.

## Open an app from the Dock

Each Dock icon opens the app in the instance it belongs to. If Android is stopped, Emulatte starts that instance. If another instance is running, save your work before choosing **Stop and Open**. This closes the apps in the running instance.

Install the same app in two instances and you get two Dock icons. Each remembers its own window position. The two copies share a game controls layout, but keep separate Android data.

## Remove one instance

Stop Android, select the instance and click **Remove Instance…**. Check its name, ID and size before choosing **Move to Trash**. **Cancel** keeps the instance. Finish a waiting update or [go back](Updates.md) before removing the active instance.

If an old instance can't open, use **Manage Instances**. Click **Show in Finder** to check the folder, then **Move to Trash…** on its row. Removing a different instance leaves the selection alone. Putting a folder back won't restore cleared settings.

If any launchers or saved window positions stay behind, Emulatte tries to move them to the Trash again when you open or quit Emulatte.

If Emulatte says it couldn't tell which launchers to remove, the instance is already in the Trash. You can also see this warning if checking the launcher folder takes longer than 5 seconds. In Finder, press Shift-Command-G and review the launchers in `~/Applications/Emulatte/`.

Open a launcher to check it. If the app opens or Emulatte asks to switch instances, keep the launcher. Choose **Move to Trash** only when the alert says "Its Android instance was removed or set aside. You can move this launcher to the Trash."

[Check storage](Storage.md) · [Remove Emulatte](Remove.md) · [User guide](README.md)
