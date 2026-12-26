# Launchers from a notarised app

The app writes launcher bundles for Android activities into `~/Applications/Emulatte/` and signs them ad hoc on the user's Mac. Each Android instance has [its own launchers](../../Docs/Instances.md#app-launchers). The app creates up to four per package in each instance, and 256 in total across all instances, without waiting for you to open an app. Open any other entry from the library to make its launcher. This note asks whether that still works once the app itself is notarised and hardened, what `Runtime/Launchers` does about it and what is still open.

## Answer

Keep ad hoc signing with `/usr/bin/codesign`. Give launchers their own small program, shipped in the app, in place of a copy of the whole app.

## What holds it up

**Apple silicon needs a signature, and ad hoc is enough to run.** Apple's [macOS 11 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-big-sur-11_0_1-universal-apps-release-notes) say any executable must be signed and that an ad hoc signature is sufficient. They also say such code can't pass Gatekeeper.

**Gatekeeper only matters for quarantined files.** `spctl --assess` rejects an ad hoc bundle with or without quarantine, which is expected. macOS asks Gatekeeper at launch about files marked `com.apple.quarantine`. The launcher reads the program into memory and writes it out with `Data.write`. In my test a copy made by reading and writing bytes had no quarantine mark, though its source did. Two things would add one. `LSFileQuarantineEnabled` in the app's `Info.plist` marks everything the app writes, and `verify.sh` fails if it is set. `FileManager.copyItem` keeps a source's mark, so don't switch to it.

**A hardened app can still sign.** The hardened runtime doesn't restrict starting `/usr/bin/codesign`. A test program signed with it started `codesign`, which signed and verified a new bundle with no quarantine mark.

**Users don't need developer tools.** `/usr/bin/codesign` is part of macOS. It signed a bundle with Xcode and the Command Line Tools hidden by a sandbox profile, an empty environment and every other program blocked. The public Security framework can check signatures but has no call that makes one, so there is nothing to replace it with. The launcher code checks its own signatures with `SecStaticCodeCheckValidity`, so only signing starts `codesign`.

**An ad hoc identity changes with every rebuild.** Its designated requirement is the code hash. Anything macOS keys on that, such as a privacy permission or a keychain item, resets when the launcher is rebuilt. Launchers hold neither. Keep it that way and ask for permissions in the app.

**Dock pins follow the path and the folder.** The bundle identifier and path stay the same across updates, even when Android changes the label. A pinned item also stores a file bookmark. I tested bookmarks through Foundation, not the Dock itself.

| Update method | Bookmark |
| --- | --- |
| Swap the whole `.app`, same file name | Resolves by path, marked stale |
| Swap the whole `.app`, new file name | Does not resolve |
| Swap only `Contents`, same file name (now) | Resolves, not stale |
| Swap only `Contents`, new file name | Resolves to the new name |

A bundle whose `Contents` was swapped still passes `codesign --verify`. If something outside `Contents` is wrong, the launcher code swaps the whole `.app` instead, which costs the bookmark but keeps the path.

## The name people see

A launcher's file keeps the name it first got. `en.lproj/InfoPlist.strings` supplies the name macOS shows, so that can change without breaking a Dock pin. macOS reads it only while `CFBundleDisplayName` in `Info.plist` matches the file name.

An Android app with the same name as a Mac app is shown as "Name (Android)". A launcher that shows its instance, as in "Name (Work)", doesn't need that:

- The names compared are the ones the Finder and Spotlight show. Case and full or half width don't matter, and accents do.
- `MacAppNames` looks three folders deep in the folders macOS keeps apps in, then asks Spotlight for apps anywhere else. It leaves out Emulatte's launchers, programs inside other apps, macOS's own background helpers, simulator apps and the Trash. With Spotlight turned off, only the first part works.
- The check runs when Emulatte starts and whenever the library gets a new list of apps. Nothing watches for new Mac apps in between.
- A Mac app that arrives later adds the suffix at the next check. The suffix then stays, even if the Mac app is deleted, so it changes a name at most once.
- The launcher's own `Info.plist` records it as `PlayerNameHasSuffix`, and a rebuild copies that over. Removing the launcher also removes this record, so a later install is judged afresh. Emulatte checks a second app list before removing a missing activity's launcher. Launchers of other instances stay. An app missing from an external engine's list alone never triggers removal.
- Only the shown name changes. The file, its path, the bundle identifier and the label in the Emulatte library stay as they were.

Two Android apps with the same label in one instance get separate launchers that show the same name. The library shows the package under each of them.

Each launcher saves its window position in preferences and in `Window-<bundle-id>.json` under Application Support/Emulatte. It reads the file first when it opens again.

## A signed stub instead of ad hoc signing

The other way is to copy a program that already has your Developer ID signature and not sign anything on the user's Mac.

| Test | Result |
| --- | --- |
| Signed program copied beside a different `Info.plist` | The program runs. The bundle fails verification with "invalid Info.plist". |
| Program signed on its own, then copied into a bundle | The program runs with its identifier and hardened runtime. The bundle fails verification because nothing seals its resources. |

It keeps a team identity and needs no `codesign` at run time. It gives up the seal over the icon, name and package fields, `LauncherBundle.owns` and `LauncherBundle.verify(_:)` would need another integrity check, and Gatekeeper would find a broken seal if the bundle were ever quarantined. I don't recommend it.

Copy the stub and sign the finished bundle ad hoc. That seals everything, as now.

## Why the program has to be separate

Today the launcher program is a copy of `Contents/MacOS/Emulatte`. Once that links Sparkle it needs `@rpath/Sparkle.framework`, found beside the program in `../Frameworks`. A launcher bundle has no such folder, so every launcher would fail to start. I confirmed the load command in a trial build. I didn't start a launcher.

There is a second reason. Apple says [local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) uses the main executable's UUID and may behave oddly when programs share one. Every launcher is now a copy of the app's executable, with the same UUID. The app relies on that permission for Android's network traffic.

A `PlayerLauncher` product that links only the launcher and window code avoids both. It is smaller, and launchers are rebuilt only when their own code changes, not on every app release.

This is more than a change to `Runtime/Launchers`. `LauncherDelegate` and the display window code live in the `Emulatte` target, so `Package.swift` and `macOS/Player` change too. Put the stub in `Contents/Helpers`, have `package.sh` sign it there, and return it from `AppLauncher.program` in place of `Bundle.main.executableURL`.

A shortcut, if the split has to wait, is to copy Sparkle into each launcher. I don't recommend it, because it puts an updater in every launcher.

## Changes to `Runtime/Launchers`

Done:

- **`Contents` is swapped in place.** `LockedFolder.publish` uses `RENAME_SWAP`, and keeps the bundle's path when the label changes.
- **Launchers are refreshed at startup.** `AppLauncher.repairAll` checks each one when the app starts and rebuilds those that differ, reusing `AppIcon.icns`. A pinned launcher would otherwise keep the old program after an update, and might speak an old protocol to the new app.
- **The signature is hardened.** `CodeSignature.signAdHoc` passes `--options runtime`. An ad hoc hardened program runs, and then ignores `DYLD_INSERT_LIBRARIES`.
- **Old bundles need no version number.** `LauncherBundle.verify(_:)` compares every file and the signature with what this copy of Emulatte would write, so any change to the format rebuilds them. `LauncherBundle.owns` goes by `CFBundleIdentifier` or the presence of `Contents/MacOS/PlayerLauncher`. Keep both when changing the format, or every existing launcher reports `occupied`.

Still open:

- **The separate `PlayerLauncher` program**, as described above. `AppLauncher.program` still returns the app's own executable.
- **Notices.** The launcher needs no Sparkle or engine licences if the stub links neither.

## During an update

A running launcher has its own copy of the program and isn't touched when the app is replaced. When the app quits to install, `LauncherDelegate` sees its manager exit and quits too. A Dock click during the few seconds of installation can start the app again, old or new. [updates.md](updates.md) covers holding the install until Android has stopped.

## Still to check

I didn't register or open any bundle through Launch Services. Before release, on a Mac that has never run Emulatte, install the notarised disk image, open an app, pin its launcher, restart, open it from the Dock and update the app. Watch for Gatekeeper and "App Management" notices.
