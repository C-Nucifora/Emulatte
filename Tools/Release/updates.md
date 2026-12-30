# Updates with Sparkle 2

The plan is [Sparkle 2.11.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1), which downloads a new disk image, checks its signature and replaces the app. `Package.swift` doesn't depend on it yet. The packaging scripts are ready for it.

## Design

- The feed is one `appcast.xml` on an HTTPS host, next to the disk images.
- Every download carries an EdDSA signature. The private key stays off the web host.
- `package.sh --update-public-key` also sets `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction`, so a changed feed or archive is refused before anything is unpacked. With a notarised disk image this also allows the EdDSA key to be replaced later.
- When Sparkle is wired in, also set `SURequireFeedBundleIdentifier`. It ties the feed to this app, and [Sparkle recommends it](https://sparkle-project.org/documentation/customization/) for signed feeds. It needs Sparkle 2.11, `SURequireSignedFeed` and a `sparkle:bundleIdentifier` element in the feed's `channel`. Settle the bundle identifier first.
- The download is the same notarised disk image people get by hand.
- `SUEnableAutomaticChecks` stays unset, so Sparkle asks the user before it checks on its own.
- `sparkle:version` comes from `CFBundleVersion`. Raise `BUILD` in [version](version) every time, or nobody is offered the update.
- The Android image is not part of an update. It has [its own package](image-package.md) and a minimum app version.

## Where it sits

`Sparkle.framework` goes in `Contents/Frameworks`, with symbolic links intact. The app gets the search path `@executable_path/../Frameworks`. `package.sh` removes the XPC services, which only sandboxed apps use, then signs `Autoupdate`, `Updater.app` and the framework before the app, without `--deep`, as [Sparkle's guide](https://sparkle-project.org/documentation/sandboxing/#code-signing) describes.

With Developer ID the hardened app loads the framework because both carry your team. An ad hoc build needs library validation off for the app, and `package.sh` adds that only for ad hoc.

## Licence check

The [Sparkle 2.11.1 release](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1)
and its SwiftPM archive include the same [licence](https://github.com/sparkle-project/Sparkle/blob/7653e0fd5fedeac1951de8059ca891396f8b808c/LICENSE).
Both packaging routes copy it to `Contents/Resources/Licenses/Sparkle/LICENSE`.
Keep the original bytes, including whitespace, when using `--sparkle-license`.

Packaging and verification read the framework version and compare the installed
licence with its recorded SHA-256. Before upgrading Sparkle, compare both
archives with the new tag and update [the recorded versions](check-licenses.py).
This checks the licence text. Verify the framework download separately.

## Add it to the app

Do the launcher split in [launchers.md](launchers.md) first. Without it, linking Sparkle stops every launcher from starting.

1. In `Package.swift`, add the dependency and give the product to the app target only.

   ```swift
   dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")],
   // in the Emulatte target's dependencies
   .product(name: "Sparkle", package: "Sparkle"),
   ```

2. In the library's delegate, keep one updater and add a menu item.

   ```swift
   let updater = SPUStandardUpdaterController(
     startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
   // Menu item: target updater, action #selector(SPUStandardUpdaterController.checkForUpdates(_:))
   ```

3. Commit `Package.resolved`, which pins the revision.

`build-macos.sh` then copies the framework into the development app, and `package.sh` finds it there and takes the licence from SwiftPM's checkout. If `SWIFT_BUILD_PATH` is set for the build, set it for packaging too. I tried step 1 in a scratch copy, with a bare reference to the framework in place of step 2, and both scripts worked. No update has been run.

## Keys

Make the key once with Sparkle's `generate_keys`, which stores it in your login keychain, and export it with `generate_keys -x sparkle-key`. Both use the keychain and may ask for permission. Keep the exported file outside the repository, readable only by you, and back it up.

## Publish

Build the app with Sparkle first. The current app cannot check a feed. Use the Android key and the `oldest`, `record` and `download` arrays from the [release instructions](README.md#from-a-clean-checkout-to-a-disk-image).

Collect the disk images in one folder, keeping earlier ones so Sparkle can make small delta downloads.

```sh
Tools/Release/package.sh --identity "$identity" --avb-key player.avbpubkey "${oldest[@]}" "${record[@]}" "${download[@]}" \
    --feed-url https://updates.example.com/appcast.xml \
    --update-public-key 'the line generate_keys printed'
# then notarise and make the disk image, as in README.md
Tools/Release/appcast.sh --sparkle-bin ~/Sparkle-2.11.1/bin --key-file ~/keys/sparkle-key \
    --url-prefix https://updates.example.com/ ~/releases
```

Upload the folder's contents. `appcast.sh` reads the key from the file and fails if any download ends up unsigned.

## While Android and launchers are running

Quitting the app already asks Android to shut down, and the engine can take 30 seconds. An update must not cut that short or surprise someone mid-game.

- Implement `updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)`. If Android is running, ask the user, stop it, wait for the engine to exit and then call the block.
- For an install at quit, the same stop should finish before the app exits.
- Launchers quit when the app does. They run from their own copies, so replacing the app doesn't disturb them. Refresh them on the next start, as [launchers.md](launchers.md) describes.
- Sparkle can't update an app run from the disk image or from where Gatekeeper moved it. The disk image has a link to Applications for that reason.
