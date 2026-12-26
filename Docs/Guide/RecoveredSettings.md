# Find a copy of damaged settings

When Emulatte warns that it couldn't read saved settings, check the alert to see which setting it found. Click **Show in Finder** to see the file or folder. Choose **Close** to dismiss the alert. Emulatte won't keep repeating the same warning during automatic checks.

In Finder, press Shift-Command-G and enter `~/Library/Application Support/Emulatte/Recovered Settings/`. Move any copy you want to keep outside Emulatte's folders. Copies can contain private paths, places and app names.

## Check what changed

- If Emulatte reset the connection or startup settings, open **Android Runtime**. Select your instance again and check the settings before starting Android.
- If **Match this Mac** is off for existing and new Android instances, open **Android Runtime**. Under **Match this Mac**, turn on the settings you want.
- If Emulatte couldn't read the launcher list, start an Android instance to rebuild its list. Older launchers may remain in `~/Applications/Emulatte/`.
- If Emulatte reset sharing, open **Sharing** and turn on only the features you want. If it lost your accessibility choice, [allow access again](VoiceOver.md).
- If Emulatte moved an oversized instance settings file or says it saved the new `Instance.json`, look for **Android** and check the instance ID. Emulatte reset the other settings and version details. Your Android apps and data stay in place.
- If Emulatte says it couldn't restore `Instance.json`, check Recovered Settings before trying again. In Finder, choose **Go > Go to Folder…** and paste the path shown on its own line in the alert.
- If Emulatte couldn't save a copy, it leaves the original in place. Follow the alert, then try saving again. If the alert asks for more space, [free space on your Mac](Storage.md).

## Which copies stay

Emulatte saves unreadable preferences before replacing them. It reuses an identical copy. For a preference larger than 64 MiB, Emulatte checks that making the first copy would leave at least 1 GiB free.

For files over 64 MiB, such as a damaged instance settings file, Emulatte moves the original to Recovered Settings just before replacing it. Listing your instances or collecting diagnostics won't move it. If the alert says the folders are on different volumes, move the file to a safe place on its own volume and try again.

Emulatte normally keeps up to four copies per setting and 128 files in all. Files up to 64 MiB share a 256 MiB limit. Larger files count only toward the file limits.

When a setting has more than four copies, Emulatte removes its oldest copies first. If the folder still exceeds either limit, Emulatte tries to keep two copies of each setting, then one. It can remove the last copy of another setting if it still needs room. Locked files can leave the folder over those limits. Editing a copy won't protect it from removal.

[Get Android working again](Problems.md) · [User guide](README.md)
