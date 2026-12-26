# Check how much space Android uses

Open **Android Runtime**. The storage size you chose at setup includes Android system files. **Storage for apps and data** shows the capacity for your apps and files. It includes space you've already used. Android can round up the total it displays.

The space used on your Mac is a different number. Expand the total under **Android instance** to see the breakdown when available.

| Item | What it counts |
| --- | --- |
| **Android data** | The space taken by Android's writable disks, including apps and their data. |
| **System images** | Files for the current Android version. |
| **Kept for going back** | The previous version while an update waits for confirmation. |
| **Other files** | Other files in the instance folder. |

Two Android versions can share space on your Mac. If Emulatte shows an upper limit, removing one version may free less space than the number suggests. Check your Mac's free space again after emptying the Trash.

## Make room

Click **Manage Instances** to compare folders. Check **Set Aside Earlier** for copies you no longer need. Use **Show in Finder** before removing anything. A folder in the Trash still takes space until you empty the Trash.

Deleting files inside Android frees room for Android to reuse. It may leave the space used on the Mac unchanged.

## When the Mac disk is full

The free space macOS shows is an estimate. Even if it shows space left, Android can still fail to save a file.

Free space on the Mac disk that holds the instance. Android normally retries writes that stalled for lack of space. Leave Android running and avoid a forced stop. Pausing Android can delay the retries.

If an update stops for lack of space, free more room before trying again. An update needs the estimated space for the copy plus 2 GiB. It can still run out of space while copying.

[Manage instances](Instances.md) · [User guide](README.md)
