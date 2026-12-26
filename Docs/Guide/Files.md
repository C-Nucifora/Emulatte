# Send or receive a file

Start Android and unlock it. Choose what to send each time. A transfer makes a copy. To edit the Mac original, [share a folder](Folder.md) instead.

## Send files to Android

In the library, open **Sharing** and click **Send Files…**, or drop files on that page. Find the copies in **Downloads** in Android. Emulatte tries to keep the last modified date of photos and videos. One that is more than 45 days old may be missing from **Recents**, so look in **Downloads**. Dropping on another library page opens the package inspector.

To open files in a particular Android app, drop them on its Mac window. Use ordinary files saved on the Mac. Folders, packages, aliases and links won't work. If the app can't open a file, check **Downloads** before sending it again.

You can also drop one plain text item onto an app that accepts text. Drop text and files separately.

Emulatte does not strip metadata, so a photo or video can carry its capture date and GPS position. For photos and videos, Emulatte also sends the file's modification date. Dropping a file on an app window gives that app read access to the copy. Dropped plain text goes straight to the app.

## Save a file on the Mac

1. Under **Sharing > Files**, click **Receive a File…**.
2. Choose one file in **Android System**.
3. Pick a folder and a new filename on your Mac. Emulatte won't replace an existing file.

If Emulatte can't check free space, it can still save a file if Android reports its size and the file stays within that size. Otherwise choose another location. [Check the message](Problems.md#when-a-file-wont-save) before trying again.

If you cancel near the end or lose the connection, check the destination first. The file may already be there.

Emulatte first writes a hidden partial file in the destination folder. If clean-up after an error fails, Emulatte tells you where the file is. A crash during a transfer leaves the partial file without a message.

## What installing and managing apps sends

You choose when to install or manage an app. Installing sends the package's contents and split names to Android's installer. Copying game data exchanges file names, sizes and Android's free space. Uninstalling, force-stopping and clearing data send requests to Android.

[Share a folder](Folder.md) · [User guide](README.md)
