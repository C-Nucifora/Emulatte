# Check how much space Android uses

Open **Android Runtime**. The storage size you chose at setup includes Android system files. **Storage for apps and data** shows the capacity for your apps and files. It includes space you've already used. Android can round up the total it displays.

The space used on your Mac is a different number. Expand the total under **Android instance** to see the breakdown when available.

| Item | What it counts |
| --- | --- |
| **Android data** | The space taken by Android's writable disks, including apps and their data. |
| **System images** | Files for the current Android version. |
| **Kept for going back** | The previous version while an update waits for confirmation. |
| **Other files** | Other files in the instance folder. |

Emulatte counts space allocated on the Mac. It counts the same file once even if it has several names. Two versions can share part of a file. When the app can't tell how much they share, it shows an upper limit. Removing the folder may free less than that.

## Make room

Click **Manage Instances** to compare folders. Check **Set Aside Earlier** for copies you no longer need. Use **Show in Finder** before removing anything. A folder in the Trash still takes space until you empty the Trash.

Deleting files inside Android frees room for Android to reuse. It may leave the space used on the Mac unchanged. If the Mac fills up, free space on the disk holding the instance. Android continues when there's room. Don't force quit while it waits to write.

[Manage instances](Instances.md) · [User guide](README.md)
