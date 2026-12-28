# What Emulatte reads and saves

This reference covers apps, windows, device identifiers, typing and saved settings. The [privacy page](Privacy.md) says what you can turn off.

## Apps

You can't turn off the app list. [Removing Emulatte data](Removal.md) clears the saved list and moves the Mac apps to the Trash.

Emulatte reads the list of launchable Android apps automatically, even while Android is locked. The list includes packages, activities, names, categories, versions and whether an app is built in. Preferences keep package and activity names for each instance.

Emulatte makes Mac apps in `~/Applications/Emulatte`. They hold each Android app's name, icon, package, activity, version and instance identity. Finder, the Dock and Spotlight can show them before you open the apps. macOS may keep its registrations for a while after removal. Android app names also become Mac window titles and menu items.

Opening **App Info** reads the app's installation dates, granted permissions, activities, version and storage use, even while Android is locked. Emulatte reads the names of your installed Mac apps to avoid two apps with the same name.

## Windows

[Removing Emulatte data](Removal.md) deletes saved window positions.

Android sends display IDs, sizes, orientation and density to place windows. Emulatte saves window positions and sizes with the monitor's identifier or name and its visible area. It also saves the interface size, the locked shape and **Always on Top**. These go in launcher preferences and in `Window-<bundle-id>.json` files under Application Support/Emulatte.

## Device names

All instances share the `EMU_display_<n>` display names, the `Avo` input device and camera names, the `cutf_cvm` hardware name and the modem's IMEI.

An engine with [instance-identity](../Tools/Engine/README.md#what-android-can-tell-one-instance-by) derives the Android serial number, three network card addresses and a Wi-Fi address prefix from a random seed. Privileged apps, adb and key attestation can see the serial number.

Older engines shared the same serial number and addresses across instances. When an older instance first gets a seed, those values change without resetting Android.

The instance's `identity` file stores 32 random bytes as 64 hexadecimal digits and a newline. Other programs running as your Mac user can read it. The seed is separate from the instance UUID and the release identifier in `Instance.json`. Updates and rollbacks keep the seed.

If Emulatte asks about a moved, restored or copied folder, choose **Open as Original** to keep the seed when you no longer use the original elsewhere. Choose **Open as Copy** if you still use the original. With `instance-identity`, the copy gets a new seed on its next start. It still has the original's Android ID, keys, accounts and app data. **Cancel** leaves the folder alone. To start fresh, choose **Set Up Another Android…**.

On startup, the engine creates a missing seed without a notice. If it replaces invalid contents, an app may ask you to sign in again. Emulatte saves a notice in `Instance.json` under `identityNotice` until you click **Dismiss** in **Android Runtime**. The notice stores only a UUID. An unreadable file, a link or a folder in place of the file stops startup.

## Typing

You can't turn off input to Android. It receives what you type, click, scroll, touch and press on a game controller in its windows. Dictated and composed text goes to Android too.

For typing, the Mac receives the focused field's app package, input type, password status, available actions and cursor position. While Android is locked, it still tells the Mac when the lock screen wants a password. It sends no other typing details then.

The Mac keeps recent ordinary typing in memory until a click, a change of field or a similar reset. It remembers at most 4,096 UTF-16 units of finished typing and drops the oldest characters first. Android still receives everything you type. Text you are still composing does not count towards that limit.

## Game controls

Turn off **Game > Enable Game Controls** to stop mapped controls. Game controls and **Game > Shake** can send simulated tilt, shake and motion to Android's sensors. Emulatte reads no physical motion sensor.

Game profiles and drafts on your Mac hold bindings, layouts, recorded touches and their timing. Instances with the same app share them. They stay until you discard or remove them. Exported layouts stay where you put them.

## Messages between Emulatte processes

Stop Android to end these messages. Emulatte's processes send each other session and instance identifiers, process IDs, display ports, clipboard change counts and requests such as switching instances. Other Mac programs can receive them.

The private `Session.json` file holds the session identifier, runtime folder path, manager's process ID and any active accessibility grant. For an engine Emulatte started, it can also contain the instance UUID and display refresh rate. When launchers ask the manager for connections, it includes the service name they use. A session connected to an external engine has no managed instance UUID.

## Saved settings and logs

Open an instance folder with **Android Runtime > Show in Finder**. Instance folders are under `~/Library/Application Support/Emulatte/Instances`.

The folder can contain older copies of the logs and the last engine exit in `EngineExit.json`. Engine logs can also hold paths to graphics files and disk positions.

The Mac caches compiled graphics shaders until you remove Emulatte data.

If Emulatte can't read your **Match this Mac** choices, it turns that feature off. When you save new choices, the Mac preference `hostStateRequiresOptIn` keeps the switches off for other instances, including new ones, until you turn them on.
