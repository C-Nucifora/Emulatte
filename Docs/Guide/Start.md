# Start Android for the first time

You need a Mac with Apple silicon and macOS 15 or later. Emulatte runs one copy of Android 17 at a time. Your apps share that copy, even when they open in separate Mac windows. Google Play and Google services aren't included.

## Get Android ready

There is no public download yet. If you don't have Emulatte, [build it from source](../../README.md#build-and-run-from-source).

On the welcome screen, click **Set Up Android…**. You can also select **Android Runtime** in the library. If you see **Connection**, choose **Local engine** to run Android on this Mac.

- If **Download Android** is available, check the download size and the free space needed. Click **Download Android** and wait for setup to finish.
- If **Download Android** is dimmed, wait for the check to finish. If it fails, read the message and click **Check Again** to retry.
- If you already have the eight Android system files, click **Choose Android Folder…** and select their folder. A build that says **Choose Android system files** needs this folder. **Developer guide** explains how to prepare it.
- If you built Emulatte yourself, follow the [local setup instructions](../FirstRun.md#local-engine). Keep personal data off a development image.

## Choose storage before you start

Under **Android storage**, choose 16, 32, 64, 128, 256 or 512 GB. The suggested size is 64 GB. The total includes Android itself and 1 GB for system updates. Leave room for games, downloads and updates.

The files grow on your Mac as Android writes data. Choosing a large size doesn't reserve that much space. Android can run out of room to write even when macOS shows free space. [Learn what to do if the disk fills up](Storage.md#when-the-mac-disk-is-full). You can't change this size for an existing instance. You can [start another one](Instances.md).

## Unlock Android

Click **Start Android**. If you meant to open an existing copy and Emulatte asks to create an empty disk, [cancel and check the instance](Instances.md#switch-back).

Open **Applications** when the app list is ready. Android can still be locked even when you see the list.

Choose **Android > Show Android System** in the library to see the lock screen or a question from Android. Unlock there with the PIN, pattern or password you set. If you opened an app while locked, its window waits for you. Close the waiting window to cancel.

[Install an app](Install.md) · [User guide](README.md)
