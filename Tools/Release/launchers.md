# Launchers from a notarised app

The app writes one small bundle per Android app into `~/Applications/Emulatte/` and signs it ad hoc on the user's Mac. This note asks whether that still works once the app itself is notarised and hardened, and what `Runtime/Launchers` should change.

## Answer

Keep ad hoc signing with `/usr/bin/codesign`. Give launchers their own small program, shipped in the app, in place of a copy of the whole app.

## What holds it up

**Apple silicon needs a signature, and ad hoc is enough to run.** Apple's [macOS 11 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-big-sur-11_0_1-universal-apps-release-notes) say any executable must be signed and that an ad hoc signature is sufficient. They also say such code can't pass Gatekeeper.

**Gatekeeper only matters for quarantined files.** `spctl --assess` rejects an ad hoc bundle with or without quarantine, which is expected. macOS asks Gatekeeper at launch about files marked `com.apple.quarantine`. The launcher reads the program into memory and writes it out with `Data.write`. In my test a copy made by reading and writing bytes had no quarantine mark, though its source did. Two things would add one. `LSFileQuarantineEnabled` in the app's `Info.plist` marks everything the app writes, and `verify.sh` fails if it is set. `FileManager.copyItem` keeps a source's mark, so don't switch to it.

**A hardened app can still sign.** The hardened runtime doesn't restrict starting `/usr/bin/codesign`. A test program signed with it started `codesign`, which signed and verified a new bundle with no quarantine mark.

**Users don't need developer tools.** `/usr/bin/codesign` is part of macOS. It signed a bundle with Xcode and the Command Line Tools hidden by a sandbox profile, an empty environment and every other program blocked. The public Security framework can check signatures but has no call that makes one, so there is nothing to replace it with. `SecStaticCodeCheckValidity` could replace the `--verify` run if the extra process ever matters.

**An ad hoc identity changes with every rebuild.** Its designated requirement is the code hash. Anything macOS keys on that, such as a privacy permission or a keychain item, resets when the launcher is rebuilt. Launchers hold neither. Keep it that way and ask for permissions in the app.

**Dock pins follow the path and the folder.** The bundle identifier and path already stay the same across updates. A pinned item also stores a file bookmark. I tested bookmarks through Foundation, not the Dock itself.

| Update method | Bookmark |
| --- | --- |
| Swap the whole `.app`, same label (now) | Resolves by path, marked stale |
| Swap the whole `.app`, new label (now) | Does not resolve |
| Swap only `Contents`, same label | Resolves, not stale |
| Swap only `Contents`, new label | Resolves to the new name |

A bundle whose `Contents` was swapped still passes `codesign --verify`.

## A signed stub instead of ad hoc signing

The other way is to copy a program that already has your Developer ID signature and not sign anything on the user's Mac.

| Test | Result |
| --- | --- |
| Signed program copied beside a different `Info.plist` | The program runs. The bundle fails verification with "invalid Info.plist". |
| Program signed on its own, then copied into a bundle | The program runs with its identifier and hardened runtime. The bundle fails verification because nothing seals its resources. |

It keeps a team identity and needs no `codesign` at run time. It gives up the seal over the icon, name and package fields, `owns` and `isCurrent` would need another integrity check, and Gatekeeper would find a broken seal if the bundle were ever quarantined. I don't recommend it.

Copy the stub and sign the finished bundle ad hoc. That seals everything, as now.

## Why the program has to be separate

Today the launcher program is a copy of `Contents/MacOS/Emulatte`. Once that links Sparkle it needs `@rpath/Sparkle.framework`, found beside the program in `../Frameworks`. A launcher bundle has no such folder, so every launcher would fail to start. I confirmed the load command in a trial build. I didn't start a launcher.

There is a second reason. Apple says [local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) uses the main executable's UUID and may behave oddly when programs share one. Every launcher is now a copy of the app's executable, with the same UUID. The app relies on that permission for Android's network traffic.

A `PlayerLauncher` product that links only the launcher and window code avoids both. It is smaller, and launchers are rebuilt only when their own code changes, not on every app release.

This is more than a change to `Runtime/Launchers`. `LauncherDelegate` and the display window code live in the `Emulatte` target, so `Package.swift` and `macOS/Player` change too. Put the stub in `Contents/Helpers`, have `package.sh` sign it there, and pass it to `AppLauncher.make` in place of `Bundle.main.executableURL`.

A shortcut, if the split has to wait, is to copy Sparkle into each launcher. I don't recommend it, because it puts an updater in every launcher.

## Changes to `Runtime/Launchers`

1. **Swap `Contents`.** In `LockedFolder.publish`, when a bundle exists, call `renamex_np(built/Contents, destination/Contents, RENAME_SWAP)`. Keep the plain rename of the `.app` folder for a new label.
2. **Refresh after an update.** Add a call that rebuilds every existing launcher, reusing its `AppIcon.icns`, and run it when the app starts with a new build number. A pinned launcher otherwise keeps the old program until someone opens that app from the library, and may then speak an old protocol to the new app.
3. **Harden the signature.** Add `--options runtime` in `CodeSignature.signAdHoc`, once the launcher program links only system libraries. An ad hoc hardened program runs, and then ignores `DYLD_INSERT_LIBRARIES`.
4. **Rebuild old bundles with care.** The signing flags aren't part of the content digest. Raising `format` rebuilds them, but `owns` accepts only `"1"` and the current value. Make it accept `"2"` too, or every existing launcher reports `occupied`.
5. **Notices.** The launcher needs no Sparkle or engine licences if the stub links neither.

## During an update

A running launcher has its own copy of the program and isn't touched when the app is replaced. When the app quits to install, `LauncherDelegate` sees its manager exit and quits too. A Dock click during the few seconds of installation can start the app again, old or new. [updates.md](updates.md) covers holding the install until Android has stopped.

## Still to check

I didn't register or open any bundle through Launch Services. Before release, on a Mac that has never run Emulatte, install the notarised disk image, open an app, pin its launcher, restart, open it from the Dock and update the app. Watch for Gatekeeper and "App Management" notices.
