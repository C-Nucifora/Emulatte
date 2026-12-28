# Instances and updates in the app

An instance is one Android with its data. The engine owns its disks. This page says what the app keeps beside them and what it does in each state. The engine's half is the section "Instances and updates" of the engine's protocol. The app builds against that text.

## Where an instance lives

Each instance is a folder in `~/Library/Application Support/Emulatte/Instances`. Its name is a UUID. That name is the instance's identity and stays the same through every update. The saved settings name the instance that starts next. Each boot gets a fresh session UUID. Launchers use that session UUID to reach the running guest. A new boot keeps the instance UUID and its settings. Each app launcher [belongs to one instance](#app-launchers) and opens only that one.

```text
Instances/
  6F9619FF-8B86-D011-B42D-00C04FC964FF/
    Instance.json       the app's record
    Instance.lock       held while the app starts or changes this instance
    EngineVersion.txt   the engine that last started it
    engine.log          what the engine printed
    instance.manifest   the engine's
    identity            the engine's: this instance's seed for its serial number
    vm.lock             the engine's
    disks-1/            the first release and its data
    disks-2/            the next release while the update waits
  6F96… set aside 2026-12-25 10.31.07/   out of use, with everything in it
```

The app never reads or changes the engine's files. It runs `avo-vmm state --instance DIR` and reads the one line that comes back. [InstanceState.swift](../Shared/PlayerCore/InstanceState.swift) is the only file that reads what the engine prints: the `state` line, the last `error:` line, the answer to `update-confirm` and the `milestone` events. A change to the contract is a change to that file.

Each `disks-<n>` folder holds eight system images and four writable disks for one release. The engine creates `userdata.img`, `metadata.img`, `misc.img` and `frp.img` at first start. An update clones them and keeps the old folder until confirmation. On later starts the engine ignores the original image path. A failed first start or update can consume a disk number. Only `state` tells the app which numbers to use.

While Android is stopped, **Android instance** lists the folders that haven't been set aside. The app checks the selected folder and record again under its lock, asks the engine for the state and checks the boot key. A missing or replaced folder, an unsupported layout or an incompatible key leaves the selection unchanged.

Choosing an installed instance saves its UUID and clears the old image path. On every restart, including a pending update, the app passes the new session’s temporary folder as the engine’s required `IMAGES` argument. That folder has no installation images. If the disks disappear between the status check and launch, the engine stops even when the original download is still available. A download that has yet to start needs its matching signed package and a separate confirmation to start empty.

Emulatte keeps the original folder open while you decide whether to set up an empty disk. If you restore another folder with the same name during the question, Emulatte stops and asks you to check it in Finder. It keeps the saved release details until it has checked the images and storage choice.

## Rename or remove an instance

In **Android Runtime**, click **Manage Instances** to see when each folder was created and how much space it uses. **Show in Finder** and **Move to Trash…** work from the row, even when Emulatte can’t open an older or damaged instance. Stop Android before removing a folder. Removing a different instance leaves your selection and its settings alone.

To rename or remove the selected instance, use the buttons below the picker or the **Android** menu.

- **Rename Instance…** changes the display name. Enter a different name. Adding or removing spaces alone doesn't count. A name can have up to 100 characters and 1,024 UTF-8 bytes. Some characters, such as emoji, take more space than others. If the name is too long, Emulatte asks for a shorter one and keeps the original. Older names over the limit are shortened at a character boundary for display and editing. Opening an instance leaves its saved name alone. Emulatte keeps up to 16 combining marks per character so a stack of accents can’t make a label impractically large. Line breaks become spaces. Emulatte keeps the joiners and emoji tags used in names and flags. It removes other formatting characters and control characters. A name needs at least one visible character. The picker and alerts shorten names longer than 40 characters with an ellipsis to leave room for the ID and buttons. Rename shows up to 100 characters within the byte limit. Two instances can share a name. The picker shows the first eight characters of each UUID, or the full UUID if those characters match.
- **Remove Instance…** shows the name, ID and space used on this Mac. If the app can't measure the space, it says so and still asks. For a damaged instance or a newer disk layout, the question explains how to recover the instance. Return shows the folder in the Finder. Escape cancels. Click **Move to Trash** to move the folder, its apps and its data. If an update is waiting, finish it or go back first. Emulatte selects another compatible instance with disks, or shows setup.

To restore an instance before emptying the Trash, stop Android. In the Finder, open the Trash, select the UUID folder and choose **File > Put Back**. If Put Back isn't available, move the folder back to `~/Library/Application Support/Emulatte/Instances` with its original UUID. Keep any folder already there. Choose the restored instance in **Android Runtime**. The settings inside the folder are gone. If another folder has the same UUID, Emulatte keeps the Mac preferences they share, including clipboard, notification, location, accessibility, Match this Mac and sound settings. Otherwise Emulatte clears them and may ask about sharing Android text and controls again when you use VoiceOver or Switch Control. Putting back the folder doesn't bring back app launchers or their saved window positions. Emulatte can make launchers again when Android lists its apps.

### Folders set aside earlier

In **Android Runtime**, click **Manage Instances** and look under **Set Aside Earlier**. These folders stay out of the picker. Emulatte never starts Android from them. Check the date and time beside the ID to tell copies apart. Each row shows the space used. **Show in Finder** reveals that folder.

Stop Android before choosing **Move to Trash…**. If an update is waiting in a folder you set aside, both versions go to the Trash together. Cancel keeps both. Emulatte accepts only the original folder name, a full UUID followed by ` set aside ` and the date and time, as in `2026-12-24 10.30.00`. If the name starts with the UUID and ` set aside ` but the rest differs, the folder still appears. This includes copies the Finder names in another language. Emulatte reads `Instance.json` in a copy to show its name and version. It never starts Android from the copy or writes to it. These rows offer only **Show in Finder**.

**Put Back** leaves the folder set aside. Removal clears the settings saved inside the folder, including camera and local network access. If another folder has the same UUID, Emulatte keeps the Mac preferences those folders share. Removing the last dated folder clears those preferences if there’s no active instance with that UUID. Removing a dated folder leaves app launchers and their window positions alone.

### When the settings file can’t be read

Emulatte can’t safely clear individual choices in an unreadable or newer `Instance.json`. Before moving the folder to the Trash, it renames that file to `Instance.json.set-aside` without changing its contents. If that name is already taken, removal stops without replacing either file. If the move fails, Emulatte tries to restore the original name and tells you if it can’t. A folder with no settings file needs no rename. If you remove a folder again after putting it back, the set-aside file stays as it is.

A folder with only the set-aside file can also be the result of an interrupted move. **Put Back** alone won’t make this Android usable. Emulatte never reads the set-aside file as settings. Stop Android and put the folder back if it’s in the Trash.

- To use this Android without its old settings, move `Instance.json.set-aside` out of the folder. If the disks are intact and compatible, choose the instance in **Android Runtime**. Emulatte creates a new settings file when it opens the disks. Camera and local network access start off. The old file still contains the old permissions. If the move to the Trash was interrupted, check the other sharing choices too. Emulatte may not have cleared the preferences it keeps outside the folder.
- To recover the old settings, check that the file belongs to this instance. Keep a backup. If there is no `Instance.json`, rename `Instance.json.set-aside` to `Instance.json` in the Finder. **This also restores the permissions saved in the file, including camera and local network access.** Use a version of Emulatte that understands the file and check these choices before starting Android.

Neither option repairs damaged disks, converts an old layout or changes the key the instance needs. Without a record of the installed release, Emulatte may need the matching download before it can update Android or confirm a pending update.

## Space on this Mac

Android Runtime shows how much space the selected instance uses. Expand the total to see Android data, system images, the previous version kept for going back and other files. The data disk can grow as you install apps and save files. A new instance can use much less space on the Mac than the capacity shown for that disk.

[InstanceStorage.swift](../Shared/PlayerCore/InstanceStorage.swift) reads file metadata without taking the instance lock. It records both the file length and the space allocated on disk (`st_blocks` in 512-byte units). It counts hard links once. On the same volume, files with the same nonzero clone ID share a data stream. The total counts that stream once, against the current version first. After a write, a copy can still share blocks with the original, even if you renamed it or moved it to another folder in the instance. When Emulatte can’t tell how much space the files share, it shows **Uses up to**. It checks system images by name because different images can each share space with the download store. These numbers measure the instance's files. They don't predict how much space removing a folder would free.

While Android runs and the Runtime page is visible, the app checks space once a minute. Opening the breakdown and changes to the disk-full warning also refresh it. The picker lists the instances before the scan starts. After 10 seconds without a result, the app reports that it couldn't measure the space. You can check another instance. Until the timed-out scan finishes, another request for the same instance returns immediately without a result. The app doesn't queue a new scan. Without a current state from the engine it shows only the total. Capacity and space in use both use decimal units like the Finder. The same units appear in **Manage Instances** and in the question before a folder moves to the Trash.

### Android storage

At setup, **Android storage** lets you choose the total Android shows, including system files. Choose 16, 32, 64, 128, 256 or 512 GB. After the first start, **Storage for apps and data** shows how large the data file can grow on this Mac. On the images tested in the lab, the suggested 64 GB leaves 61.20 GB for that file.

You can change **Android storage** before and after the download, up to the first start. When macOS reports how much space is available, it appears below the menu. You can choose a larger total because Android uses space as you add apps and data. If the Mac runs out of space, Android waits for you to free some.

Existing disks keep their size, including across updates. Emulatte shows **Checking…** while it looks up the capacity and **Preparing…** while it creates a new disk. If it can’t read the capacity, it shows **Unavailable**. The storage menu returns when you set up a new instance or the engine confirms that the selected instance has no disk yet.

After a download creates a new instance, you can click **Start Android** once without a second setup question. The same applies if you just confirmed an empty disk when choosing an instance. That permission stays with that folder and expires when you start Android, change instances or quit Emulatte.

If a saved instance loses its disks, **Keep Android Ready** leaves it stopped. When the installation files are still available, **Start Android** and saved launchers ask before creating a new disk. Check the storage choice in the question. Cancel leaves the record alone so you can look for the missing disks or change the size in **Android Runtime**. **Set Up Another Android** and **Set Aside and Start Fresh** also show the storage choice.

When you set an instance aside, its disk stays in the renamed folder. If you restore a different folder while the question is open, Emulatte stops. Click **Show in Finder** to check which folder you want to keep.

An older 64 GiB data disk is 68,719,476,736 bytes. Finder shows about 68.72 GB. Android continues to show 128 GB total and can report about 60 GB used even on a fresh disk. Old setup choices in GiB don't carry over to the next new instance.

Android 17 adds the filesystem sizes of [`/data` and `/system`](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/os/storage/StorageManager.java#1427) and [rounds up](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/os/FileUtils.java#1406) to a standard size. [StorageStatsService](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/usage/java/com/android/server/usage/StorageStatsService.java#269) uses that total through 512 GB. [Settings](https://android.googlesource.com/platform/packages/apps/Settings/+/refs/tags/android-17.0.0_r2/src/com/android/settings/deviceinfo/StorageDashboardFragment.java#389) subtracts free space, including cache Android can reclaim, to show how much is in use.

At first start Emulatte subtracts the `system` partition's `image_size` from the chosen total in bytes and leaves another 1,000,000,000 bytes for growth. An update can bring a larger system image while keeping the same data disk. The engine takes whole GiB, so Emulatte rounds the remainder down. With a 64 GB choice and a 1,180,057,600-byte system image the engine gets `--data-size-gib 57` and creates a 61,203,283,968-byte file. If the system grows by more than the space left for it, Android can still round up to a larger total.

Emulatte reads up to 64 KiB of `vbmeta_system.img`, the engine's metadata limit. It uses only the `system` entry. If the size is missing or unusable, Emulatte allows 2,000,000,000 bytes for the system plus the same 1,000,000,000 bytes for updates. It records both numbers in `engine.log`. The largest system image across twelve lab sets was 1,180,057,600 bytes. The extra room allows for larger development builds. If an image exceeds the allowance, Android can round up again. The engine still makes all its usual boot checks.

While the storage menu is available, **Collect Diagnostics** records the chosen total as `storageGB` in `runtime.json`. Once the engine reports a capacity for the selected disk, the app records that capacity in bytes as `data-size` in `engine.json`. A failed read leaves both fields out. See the [lab checks for 64 GB and 128 GB](../Tests/Lab/README.md#check-android-storage).

## The app's record

The settings file, `Instance.json`, belongs to Emulatte. The engine leaves it alone. Emulatte checks the file before opening an instance, including at startup. It must be a regular file owned by this Mac account. Emulatte refuses a symbolic link or a file with another hard link, even if an earlier version opened it. It also refuses to move that folder to the Trash.

```json
{
  "format": 1,
  "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
  "name": "Android",
  "created": "2026-12-25T00:31:07Z",
  "release": {
    "version": "2026.12.1",
    "sequence": 3,
    "identity": "<64 hex digits>",
    "android": {
      "avbKeySha256": "<64 hex digits>",
      "fingerprint": "emulatte/aosp_player_cf_arm64/player_arm64:17/<id>/<build>:user/release-keys",
      "rollbackIndex": 1796428801,
      "securityPatch": { "system": "2026-12-05", "vendor": "2026-12-05", "boot": "2026-12-05" }
    }
  },
  "wentBack": { "identity": "<64 hex digits>", "version": "2027.1.1", "date": "2027-01-09T03:12:44Z", "automatic": true },
  "settings": { }
}
```

| Field | Meaning |
| --- | --- |
| `format` | 1. The app refuses a higher number and says to update Emulatte |
| `id` | The folder's name. A record with another one is refused, so a copied file can't describe the wrong instance |
| `name` | For lists. A new instance is "Android", the next one "Android 2" |
| `created` | When the app made the folder |
| `release` | The release that the instance runs, from the signed image manifest. Missing for images from a folder someone chose, which have no sequence |
| `waiting` | The release of an update that has not been confirmed. Same shape as `release` |
| `returning` | Before going back, the app records which disks belong to each version and whether the return is automatic. If the same update is still pending when you reopen the app, it keeps this record. Only confirmation of the previous disks counts as a return |
| `returnNotice` | Identifies an automatic return until you dismiss the notice or start another update |
| `wentBack` | The last update that this instance went back from, and whether the app did that by itself |
| `settings` | Settings that belong to this instance, one key per part of the app |

The app passes `identity` to the engine as `--label`. The engine gives it back in `state`, and the record follows it. After a crash or a quit at any point, the labels say which release runs and which one waits. So the app has nothing to repair. `InstanceRecord.follow` does this, and it runs after every `state`.

The patch levels and the rollback index in `state` count more than the copy in the record. The record's copy is for the fingerprint and the sequence, which the engine doesn't know.

### Settings of an instance

A part of the app that has a setting per instance keeps it under a key of its own in `settings`. The value is any JSON.

```swift
var features = InstanceFeatures.load(selection.id)
features.allowLocalNetwork = true
try features.save(selection.id)
```

`InstanceRecord.update` reads, changes and writes the record in one step. Settings in the record move with the instance when you set it aside or restore a backup. Removing the instance removes those settings.

An engine with `instance-adopt` refuses an instance that was copied, moved to another disk or restored. When you start or choose one, the app asks whether it is a copy or the original and tells the engine with `adopt`. A copy also gets `--copy`, which gives it new device identifiers, if the engine lists `instance-identity`. Cancel changes nothing. The app never asks for a start that nobody asked for, such as the one that keeps Android ready.

Before using your answer, Emulatte checks that the instance, its disk folders and its manifest still match the ones it asked about. If another engine is using the instance or a folder changed, try again. Either choice turns off accessibility sharing before the engine accepts the disks. A restored disk might still hold permission you withdrew. You can allow sharing again in **Emulatte > Settings… > Android accessibility**.

If a start had to replace a damaged `identity` file, the record keeps a notice until somebody dismisses it in **Android Runtime**. Only an engine with `instance-identity` reports this. The notice holds none of the identifiers.

`InstanceStore.setting(_:of:fallback:)` and `save(_:as:of:)` work by instance UUID. The `features` entry holds the image's feature words, **Return unused memory to this Mac** and the local network choice. The camera uses `camera`.

Before moving an active instance to the Trash, Emulatte clears the instance's preferences for Match this Mac, clipboard sharing, location, notifications and accessibility. If the move fails and the original folder is still in place, Emulatte restores your accessibility choice. Clipboard sharing, notifications and location sharing stay off, and Match this Mac returns to its defaults. Emulatte tries to restore the settings in `Instance.json` and says if it can't. After the folder moves, Emulatte moves launchers and their saved window positions to the Trash, with any duplicates in the same folders. Other instances keep theirs.

Window positions belong to launchers. Emulatte saves them in preferences and in `Window-<bundle-id>.json` under Application Support/Emulatte. Activities of the same package share a game controls file and draft across instances.

## App launchers

The same Android app in two instances has two launchers, with two bundle identifiers, Dock icons and window positions. The instance's UUID is in the launcher's signed `Info.plist` as `PlayerInstance`, and its folder name and bundle identifier are made from it.

| When you open a launcher and | Emulatte |
| --- | --- |
| Its instance runs or is paused | Opens the app there |
| Nothing runs | Selects its instance, whichever was selected before, and starts it |
| Another instance runs | Asks before it stops that one and starts its own |
| Emulatte is already switching to another instance | Says so. Open the launcher again afterwards |
| Its instance was removed or set aside | Offers to move the launcher to the Trash. A duplicate beside it in the same folder stays. If the instance has come back or the launcher was replaced while the question was open, nothing is moved |
| The launcher is a copy, or was moved out of its folder | Says so and quits. It never touches the original |
| Emulatte is set to use the other kind of engine | Says which connection to choose in **Android Runtime**. A launcher made for a running engine opens normally while Emulatte is connected to one |

### Switching to another instance

The app carries out one switch at a time. Once you agree, the switch no longer needs the launcher that asked. It ends early if you quit Emulatte or cancel a question of the app. Before the other Android stops, the app takes the lock of the launcher's instance, checks everything that a start checks and asks its questions. It asks if the instance needs an empty data disk, or if stopping would cut off an installation or a file copy. If a check fails, the other Android goes on running.

This can't show that Android will boot. If the engine then fails, the app says that it stopped the one and couldn't start the other. It doesn't start the first one again.

If the other Android stops by itself during those checks, the switch goes on and starts the launcher's instance. That also holds if Android wanted to restart, because the switch takes the place of that restart. Emulatte doesn't start the other one again.

Agreeing to stop an Android counts for that boot only. If it had already restarted when you answered, the launcher asks again about the Android that runs now.

Several launchers can ask at the same time. When their own instance runs, the others close their questions and open their apps. If the Android named in a question has stopped or restarted, the launcher closes it. It then asks about the one that runs now, or starts its own if nothing runs.

A launcher that hears nothing from Emulatte for 10 seconds says so in its waiting window, also if Emulatte itself doesn't finish opening. It goes on asking until Emulatte answers or you click **Cancel**. While Emulatte works normally it confirms each request at once, so a slow start of Android alone doesn't show the message. Time that the Mac sleeps doesn't count.

### Names

With one instance, launchers have the app's plain name. If another instance already has a launcher for the same app, the later one shows its instance in brackets, as in "Notes (Work)", and has a coloured dot on its icon. It keeps both if the first launcher goes away. After a rename, the new name appears the next time Android lists its apps. Two instances whose names look the same also show the first characters of their IDs.

If a Mac app has the same name, the launcher shows "(Android)" after its own. Emulatte looks through the Mac's apps for up to 5 seconds, because a network volume may not answer. Names it didn't reach count as unknown. A launcher that exists keeps the name it has, and a new one starts with the plain name. Emulatte compares them again when it next opens.

### Clean-up

When Android next lists its apps, Emulatte tries to move the launchers of instances that are gone to the Trash. That includes duplicates in the same folders. Right before each move it checks again that the instance is still gone. If a launcher can't be moved, it tries again with a later list, when you open Emulatte and when you quit it. Android doesn't have to run for that. Quitting waits up to 5 seconds for it, and until then nothing can start Android again. Remove All Data first stops a clean-up and the repair of launchers after the launcher at hand, and goes on once they have stopped. If you cancel it, or it ends because the library window is busy with something else, they start again. An instance folder that can't be read is not gone.

If the saved launcher list is damaged, Emulatte rebuilds each instance’s list when Android next lists its apps. When you remove an instance whose list is missing from that rebuild, Emulatte checks for leftover launchers for up to 5 seconds. On a slow disk you may see a warning even if none remain. Quitting skips the rest of this check.

When the app opens, it also moves launchers from versions before launchers belonged to an instance. It only takes a bundle whose own package and activity give the name of the folder it is in, directly in `~/Applications/Emulatte` and not through a link. It leaves everything else there alone and names it in the system log, under the subsystem `org.local.emulatte` and the category `launchers`. If it can't clear the saved window position, it keeps the launcher and tries again the next time.

### What ties a launcher to its instance

The app reads `PlayerInstance` only after it has checked the launcher. The process must run the exact code in that bundle, and every file must be what this copy of Emulatte would write in that folder. An edited value fails the check. The app answers only for that instance, and the launcher compares the session record with its own `PlayerInstance` before it connects.

Other programs running as the same Mac user can change `Session.json`. With [connections passed by the app](../Tools/Engine/README.md#connections-from-the-app), the launcher uses the service name in that file to ask the manager for a connection. The manager checks the requesting process, its launcher bundle and the instance it belongs to before accepting it. The developer engine and some older engines also expose [named sockets](Privacy.md#running-sessions) to programs running as that Mac user.

## Locks

| Lock | Scope | Held |
| --- | --- | --- |
| `Manager.lock` in the support folder | The whole Mac account | By the one copy of Emulatte that runs Android, during a download into the shared image store, and when moving an instance folder. Removal of a dated folder takes an exclusive lock. Other moves take a shared lock |
| `Instance.lock` in the instance's folder | One instance | While Android runs from the instance, and during `update`, `update --revert`, renaming, setting aside and removal |
| `vm.lock` | One instance | By the engine. The Mac app checks the lock without taking it |

A managed start takes `Manager.lock` and then `Instance.lock` before it asks which disks to start. It releases both when the engine exits. The app still runs one guest at a time. Updates and reverts on a stopped instance take only its own instance lock. Renaming, setting aside or trashing an active instance takes a shared hold on `Manager.lock` because earlier versions run Android without `Instance.lock`. Removing a dated folder takes an exclusive hold so two copies can’t each leave the other to clear the last shared preferences. The shared store has a separate folder lock while a package is installed or handed to the engine.

An engine with `instance-held` reports `held=yes` while it uses an instance. If another engine holds the selected instance, **Android Runtime** checks again every five seconds. You can also click **Check Again**. Wait for the engine to finish before renaming the instance, removing it, setting it aside or going back to the previous version.

Before removal, the app asks the engine for the state again under both app locks. It refuses to move the folder if the engine reports `held=yes`. Before renaming, removing or setting aside an instance, it also checks `vm.lock`. This catches an engine still shutting down after its manager quit. A missing lock file is fine. A held lock or an error checking it leaves the folder in place.

For removal only, an instance refusal (exit 81) naming an old layout, a new layout or damage also goes through these lock checks. A busy reply, an unknown answer or a failed engine launch stops removal. A waiting update blocks removal of an active instance, even when the engine reports changed disk folders and lists both versions. For a dated folder, confirm the move of both versions. The update must still match the one in the question. If Emulatte can’t check a folder, verify that Android has stopped and no update is running before moving it in the Finder.

State queries use the exact folder path, including the date and time for a folder set aside earlier. A passive read can see an update in progress, but only a lock holder may reconcile the record. If the engine finds no disks, refreshing the view never creates or rewrites the record. An install offer names its instance, and a request to go back also names the pending disk number. If the selection changes, an action either finishes on its original target or stops. A late confirmation from a previous boot cannot reach the new one.

## What a start does in each state

| State | The app |
| --- | --- |
| `none` | Checks that all eight system images are regular, nonempty files. For a download, checks the selected release and each image's size and hash against the signed manifest. Saves the release and passes its identity as `--label`. Passes `--data-size-gib` |
| `confirmed` | Starts it |
| `pending` | Starts the new release and follows [the update](#an-update-that-waits) |
| `old-layout` | Doesn't start. Offers to set the instance aside or to move it to the Trash, and shows what the folder holds before it moves anything. Return chooses **Show in Finder** in the removal alert. Click **Move to Trash** to remove the folder |
| `new-layout` | Doesn't start. Says to update Emulatte |
| `damaged reason=replaced-disks` | Check the instance with **Show in Finder**. When you choose it or start Android, Emulatte asks whether it’s a copy or the original |
| `damaged reason=leftover-disks` | An interrupted update left a folder the engine couldn’t safely remove. Emulatte shows its name if available. Leave the disks in place and collect diagnostics. Click **Check Again** after restoring the folder |
| Other `damaged` states | Doesn't start. Says to restore the whole folder from a backup. Setting aside keeps the original files |
| Another word | Doesn't start. Says to update Emulatte |

Before any of this the app compares the instance's `boot` and `key` with the engine and the key it is about to use. Android would erase the data of an instance that starts with another one. A signed copy of Emulatte only uses the key it carries, so it says that it can't open the instance. A development build says to choose the original key.

An engine without the word `instance-state` is refused, with the advice to use the built-in one.

The signed app carries a minimum image sequence and rollback index. It checks both on downloads and first installs from the store. It passes `--avb-min-rollback INDEX` to the engine on every start, update and revert. An engine without `min-rollback` cannot enforce this check, so the app refuses it. An instance below the minimum can still update. The engine checks the new images on update and the previous images on revert.

Exit 81 from a start gets a message for each word. `busy` says to wait and start again. The others repeat what the state says.

## Deciding on an update

The app decides before it downloads anything. `UpdateDecision.decide` takes the offered release from the signed manifest, the record's release, the `state` line and the engine's words.

| Finding | Result |
| --- | --- |
| Another engine holds the instance | Wait until the engine lets go |
| The label is the offered release's identity | Up to date |
| `boot=orange`, or the developer engine | Refused. The developer engine makes no updates |
| The release names another key than `key` | Refused. It is never an update |
| The record has no release | Refused. The app can't tell whether the data survives |
| The sequence is not higher | Refused. Nothing to install |
| The instance's sequence is below `minimumReplaceableSequence` | Refused. The release can't take over data this old |
| A lower rollback index, patch level or Android version | Refused. Android couldn't open the data |
| The same fingerprint | Refused. The release contradicts itself |
| No `updates-in-place` | Refused. Update Emulatte first |
| `clone=no` | Refused. The volume can't clone files |
| Otherwise | The update is offered |

`ImageRelease.replacement(of:engineUpdatesInPlace:)` in [Replacement.swift](../Runtime/ImageStore/Replacement.swift) applies the middle rows. Each refusal has its own explanation on the Runtime page, and no download button.

## Installing an update

1. The app holds `Manager.lock` while the image store installs the selected package. Publication replaces the old package.
2. The app releases `Manager.lock`. Under the store's folder lock it checks the signed release again and verifies all eight system images.
3. It locks the chosen instance and asks the engine for its state. If the update still applies, it writes `waiting` to that instance's record.
4. With Android stopped, it runs `avo-vmm update IMAGES --instance DIR --avb-key FILE --label IDENTITY`. It asks for `state` again, even after a refusal, and reconciles the record.
5. The app releases the instance and store locks. If the same instance is still selected, it starts Android to finish the update.

Cancel ends the engine's command with SIGTERM, and kills it after 5 seconds. An error or cancellation can come after the engine has switched disks. The app discards the old update offer and asks for `state` again after setup ends, even if the Runtime page has closed. A failed start, including a busy manager lock, also refreshes the selected instance.

Each word of exit 80, and exit 78, 79 and 81, has a message in `UpdateText.explain(update:)`. The messages go by the word alone. The engine's reason is never shown, because it can name a folder under the person's account. When `no-space` includes the bytes needed and the bytes free, the app shows both in Finder units. If the volume filled during the copy, the engine may have no counts to report.

**The old package.** It goes when the new one is published in the store, which is before `update` runs. Going back never needs it, because the engine keeps the old images in its own folder until the confirm. After a way back the store therefore holds the package of the release that was sent back. A new instance made then would start from that release.

## An update that waits

[UpdateFlow.swift](../Shared/PlayerCore/UpdateFlow.swift) is a state machine without files, processes or windows. The app tells it what happened and does what it answers. It runs on Linux against a fake engine.

- The app matches the pending disk label to a saved release. If the note is missing, it checks the signed package in the store. **Check for Updates** can also recover the note from the publisher's signed manifest without downloading images. Both sources must pass the app's release floors and Android key check. A fresh state read verifies the label, key and any reported patch levels before the app saves the note for that instance.
- The guest service must answer `image.info` with that release's exact fingerprint. Only then does the app send `update-confirm <current>`. On `ok` the update is over. Replies and retries from an earlier boot or another set of disks cannot confirm this one.
- Each confirmation uses a separate connection to the same engine process. If the connection fails to open, nothing was sent and the app tries again after 5 seconds. If the reply is lost, the app reads `state` again. If the engine saved the update, the app removes Go Back. If the result is still unknown, restart Android to check again. The app won't repeat an unanswered confirmation during that boot or revert on its own because a reply went missing.
- `error not saved` is sent again every 5 seconds, and the Runtime page says to free up space.
- With `instance-held`, the engine can report that Android hasn’t started from these disks yet. Emulatte retries every five seconds. After a minute it explains the delay and keeps trying. If Android hasn’t reported reaching the data disk, Emulatte retries once. A second such reply leaves both versions on disk. Restart Android to try again.
- If the engine reports that a disk folder changed during confirmation, Emulatte stops Android and checks the instance again. It keeps both versions.
- An answer with another fingerprint confirms nothing. The page says that Android doesn't report the new version.
- Without a matching release, the update stays pending and the engine keeps both copies. A backup of `Instance.json` made before the update cannot identify the new release. Stop Android and check for updates. If no matching release is available, keep both copies or restore the whole instance from a backup.

| After a start that ended | The app |
| --- | --- |
| Because somebody asked | Nothing. The update goes on waiting |
| 78 with a recognized image failure before Android ran | Goes back automatically only if the engine can prove that the pending disks have never started. Otherwise asks and keeps both copies by default |
| 78 after any use of the update | Keeps both copies and warns that going back would lose changes |
| 78 with a missing, incomplete or unknown error | Keeps both versions and asks you to check the public key and try again |
| 78 with a recognized image failure from `--revert` | Says that neither release can start, and that nothing was erased |
| 79, 81, or 78 with `no-key` | Shows the usual message and says that it didn't go back |
| 75 before Android ran | Handles the renderer as always |
| 82 | Asks at once whether to go back |
| Anything else | Starts again once. After that it asks whether to go back or try again |

The app counts its own restart as well as reading `attempts`. `attempts` stays 0 for a start that fails before Android runs, and the app would otherwise start such a release forever.

A clean shutdown can also leave `attempts=0` after days of use. For an automatic revert the engine must advertise `guarded-revert` and report `started=no` and zero attempts for the same pending disks after the failure. The app checks again under `Instance.lock` and passes `--if-unstarted N` with the current disk number. The engine rechecks under `vm.lock`. On `not-unused` the app asks before doing anything else. It never retries without the guard on its own.

### The way back

"Go Back to the Previous Android Version…" is on the Runtime page and in the menu bar menu while the state is `pending` and no other engine holds the instance. Android need not answer, boot or unlock. Going back loses everything done in Android since the update.

When Emulatte offers **Try Again**, press Return to retry or Escape to keep both versions without starting Android. If the only choices are **Go Back** and **Not Now**, Return does nothing and Escape chooses **Not Now**. If **OK** is the only button, Return and Escape both dismiss the alert. If the engine confirms the update while Android is stopping for a requested revert, Emulatte explains why it can no longer go back and restarts the same release.

Choosing **Go Back** turns off accessibility sharing for this instance. An older disk can still hold permission that you withdrew in Android. If the engine refuses and confirms that the same disks are still in place, Emulatte keeps your existing choice. If it cannot confirm the outcome, sharing stays off. To allow it again, open **Emulatte > Settings… > Android accessibility**. An automatic return from an update that never started leaves your choice alone.

The engine's `rollback` still describes the confirmed release until the update finishes. If that index is below the app's minimum, the app warns before installation and disables the command while the update waits. When the index is unknown, the engine checks the previous release on revert. If it refuses the revert, both versions stay on disk. Try the new version again or restore the whole instance from a backup with a supported version.

The Runtime page also says what the update waits for, from the image's milestones.

| Seen | Text |
| --- | --- |
| Android is stopped | The update is installed. Start Android to finish it |
| No milestone | The new version is starting. Nothing more is known |
| `start` | The new version is starting |
| `start`, and no `boot` for 5 minutes | It has not finished starting. Keep waiting or go back |
| `boot` without `unlock` | Unlock Android to finish the update |
| `boot` and `unlock` | The update finishes when its apps are ready |

Outside updates the same milestones replace the following message while Android starts.

> Waiting for the guest service. Check Android System for prompts.

## Limits

| Setting | Value | Why |
| --- | --- | --- |
| Wait for `state` | 10 seconds, then the engine is killed | `state` takes no lock and starts nothing. A hung engine must not hold up the app |
| End of a cancelled `update` or `--revert` | SIGTERM, then SIGKILL after 5 seconds | The engine allows an end at any time. A crash leaves one state or the other |
| Output kept from an engine command | The last 64 KiB of each stream | Goes to `engine.log` for diagnostics |
| Boot patience | 5 minutes from `milestone start` | A first boot took 30 seconds on an M3 Pro. After this the page suggests going back. Nothing happens by itself |
| Wait for a confirmation reply | 30 seconds, excluding sleep | Check the saved state if the engine never replies. The manager can still pause, resume and stop Android |
| Confirm that could not be saved | Sent again every 5 seconds, without an end | Android goes on meanwhile |
| Automatic restarts of a waiting release | One | The second failure asks the person |
| Ask the guest for its fingerprint | Every 2 seconds until it answers | The service starts after the first unlock |

## Development builds

A development build can test a package without a server. Set `EMULATTE_IMAGE_MANIFEST_URL` to a `file:` address of a `manifest.json` and `EMULATTE_IMAGE_PUBLIC_KEY` to the package key. The store checks the signature and every hash as for a download. A copy signed with Developer ID ignores both variables. The [UI smoke test](../Tests/UISmoke/README.md) covers two instances, updates and recovery of a missing release note this way.
