# Work on files in a shared folder

No folder is shared when a session starts. Choose one folder whose contents you trust Android apps to change. Put copies in a separate folder if you want to protect the originals.

1. Start Android on this Mac and unlock it.
2. Open **Sharing > Shared folder** in the library. Click **Choose Folder…**, select the folder and click **Share Folder**.
3. Wait for **Shared with Android**. In an Android app's file picker, open **Mac**.
4. Finish saving in Android before clicking **Stop Sharing** on the Mac. Stopping during an edit can leave a file partly written.

Android can read, change and add files in the folder and its subfolders. Changes affect the originals on your Mac. Android can't rename or delete them. Hidden files, links, executables and packages stay out of the share.

While an Android app replaces a file, the Mac keeps the original until the app has finished. If a write fails on the way, the original stays. If Android stops the app on the way, the file on your Mac can end up with only a part. Another app that opens the same file for editing meanwhile gets an error and can try again later.

Sharing ends with the Android session. Emulatte forgets the folder. Stopping doesn't undo edits or erase copies an app already made.

[Send a copy instead](Files.md) · [User guide](README.md)
