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

If two game windows close with different edits, the first draft stays in Controls and the other goes here. If Emulatte can't read the existing draft, it leaves that draft alone and keeps new edits here. Use [Recovered Drafts](Layouts.md#recover-unsaved-edits) in the editor to open a copy. Emulatte keeps up to four distinct recovered drafts per game, subject to the shared limits below. Saving or discarding a layout leaves those copies in place. You can delete the files that start with `Draft.` in Finder when you no longer need them.

Before replacing unreadable runtime, location, sharing, sound, window or launcher preferences, Emulatte saves a copy under `~/Library/Application Support/Emulatte/Recovered Settings`. Emulatte keeps up to four copies per setting and up to 128 files or 256 MiB overall. When space runs short, it removes as few copies as it can, so a newer large copy can go before older small ones. It removes a setting's only copy only if removing spare copies isn't enough. Locked copies can remain above these limits. If they alone keep the folder over 256 MiB, Emulatte doesn't remove other copies to free space. Personal files don't count. Emulatte manages these copies even if you edit them. Move any copy you want to keep out of Recovered Settings first. For values over 64 MiB, Emulatte moves an existing record or saves a preference once if that leaves at least 1 GiB free. These larger files count toward the file limit only. If preservation fails, the original stays in place.

Before replacing a game layout over 1 MiB or an instance settings file over 64 MiB, Emulatte moves the original to Recovered Settings. Opening the editor, listing your instances or collecting diagnostics won't move it. If the alert says the folders are on different volumes, move the file to a safe place on its own volume and try again.

[Get Android working again](Problems.md) · [User guide](README.md)
