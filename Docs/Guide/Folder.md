# Work on files in a shared folder

No folder is shared when a session starts. Choose one folder whose contents you trust Android apps to change. Put copies in a separate folder if you want to protect the originals.

1. Start Android on this Mac and unlock it.
2. Open **Sharing > Shared folder** in the library. Click **Choose Folder…**, select the folder and click **Share Folder**.
3. Wait for **Shared with Android**. In an Android app's file picker, open **Mac**.
4. Finish saving in Android before clicking **Stop Sharing** on the Mac. Stopping during an edit can leave a file partly written.

Android can read, change and add files in the folder and its subfolders. Changes affect the originals on your Mac. Android can't rename or delete them. Hidden files, links, executables and packages stay out of the share.

If you move the folder, Emulatte shows **Folder unavailable**. Put the original folder back at the path shown in **Sharing** to resume. A new folder with the same name stays private. To share a different folder or reconnect a drive, click **Stop Sharing** and choose the folder again.

When an Android app replaces a file, the original stays in place until the app syncs or closes the file. If a write fails before then, the original stays. Another Android app that tries to edit the file at the same time gets an error and can try again later.

If the drive can't swap two files in one step, Emulatte refuses to replace a file that already contains data. The original stays in place. An Android app that saves only when it closes the file may still report success. If your Mac warns that Android couldn't replace the file, save under a new name in Android. You can still create files, write to empty files, append and edit in place.

On exFAT drives, macOS can mark even text files as executable. Emulatte excludes those files and may refuse to create new ones there. If a folder looks empty in Android, try sharing a folder on your Mac's internal drive or [send a copy](Files.md).

If Android disconnects before confirming a replacement or doesn't confirm within a minute, Emulatte stops sharing that folder. Time while your Mac sleeps doesn't count. The new file stays on your Mac even if Android reports a failed save. Check it before saving again. Choose the folder again to resume sharing.

Emulatte tries to keep the previous version in temporary storage on the same drive. If it succeeds, the warning shows the path and offers **Show in Finder**. Move the previous version somewhere safe before macOS clears it. If Emulatte couldn't keep it, the warning says so.

If you dismissed the warning, open **Sharing > Temporary save locations**. Each entry shows the shared file's original path and the temporary location, newest first. Check the original path if two files have the same name. You can select either path to copy it.

Click **Show in Finder** to see the temporary file or folder. If the item moved or another file took its place, Emulatte explains why it can't show it. **Hide** removes that entry from the list. Quitting Emulatte clears the list. Neither action deletes the files.

If a Mac app still has the old file open, it can write changes to that version. When Emulatte detects those edits before discarding the old file, it tries to keep them and warns you even if Android confirmed the save. Sharing continues. Compare the two versions before choosing which to keep.

If a Mac app saves at the same moment as Android, Emulatte may be unable to tell which version to put back. Android may report a failed save even though the shared file already contains its changes. Check the shared file. If Emulatte can locate the temporary folder, click **Show in Finder** to check it too. Move any version you want to keep somewhere safe.

Older Android guests don't confirm saves. Emulatte can detect a reply it couldn't send, but it can't tell if Android missed a reply the Mac sent successfully. In that case you may get no warning or recovery copy.

If you quit during recovery, Emulatte waits up to a minute for the copy. If it needs more time or has a save warning to show, it stays open. Read the warning, then quit again.

Avoid editing the same file on both sides. If Emulatte detects a Mac edit before it replaces the file, the Android save fails and the Mac edit stays. Reopen the file in Android before trying again. An app that stops midway through a save can still leave a partial file.

Sharing ends with the Android session. Choose a folder again next time. Stopping doesn't undo edits or erase copies an app already made.

[Send a copy instead](Files.md) · [User guide](README.md)
