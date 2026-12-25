# Release the Mac app

These scripts turn the development build into an app the public can download. They sign with a Developer ID certificate, or ad hoc so the layout can be tested without one.

**Status.** Ad hoc packaging works and passes `verify.sh`. Nothing has been signed with Developer ID, notarised or downloaded by another Mac. The packaged app can't use its own engine yet, because the app still needs [a few changes](#changes-the-app-still-needs).

## What you need

- Apple silicon Mac, macOS 15 or later, full Xcode, Rust, CMake, Ninja and Python 3.9 or later.
- To publish, a paid Apple Developer membership and a "Developer ID Application" certificate with its private key in your keychain.
- To notarise, an app-specific password or an App Store Connect API key.
- For updates, the `bin` folder from a [Sparkle](updates.md) release.
- The [Android public key](#the-android-public-key) file that came with the signed Android images. Every package needs it, also an ad hoc one.

## From a clean checkout to a disk image

```sh
Tools/Engine/build-avo-vmm.sh
Tools/Engine/build-renderer.sh
```

Set `VERSION` and raise `BUILD` in [version](version). Then

```sh
Tools/build-macos.sh
mkdir -p build/release
dsymutil build/Emulatte.app/Contents/MacOS/Emulatte -o build/release/Emulatte.dSYM
identity='Developer ID Application: Your Name (TEAMID)'
avb_digest='the SHA-256 on record'
Tools/Release/package.sh --identity "$identity" --avb-key player.avbpubkey
Tools/Release/notarize.sh --keychain-profile emulatte-notary build/release/Emulatte.app
Tools/Release/verify.sh --notarized --avb-digest "$avb_digest" build/release/Emulatte.app
Tools/Release/dmg.sh --identity "$identity" build/release/Emulatte.app
Tools/Release/notarize.sh --keychain-profile emulatte-notary build/release/Emulatte-0.1.0.dmg
```

`package.sh` strips the debug symbol entries, which name folders on your Mac. Keep the `dSYM` so you can read crash reports.

Store the notary credentials once, before the first release.

```sh
xcrun notarytool store-credentials emulatte-notary --apple-id YOU --team-id TEAMID
```

`codesign` may ask for access to the private key the first time. Choose Always Allow, or run `security set-key-partition-list` for a build machine with no screen. `notarize.sh` and `dmg.sh` take no passwords and stop with a message when a credential is missing. A locked keychain can still make macOS ask to unlock it, so unlock it first, or use `--key`, `--key-id` and `--issuer`.

Notarising the app before the disk image puts a ticket inside the copy people drag to Applications, so it opens offline. Apple only needs the disk image to be notarised. Skip the first `notarize.sh` if you don't care about that.

Then publish the [update feed](updates.md) and, when the Android image changes, its [package](image-package.md).

## Release checklist

1. The images came from one [release.py](../../Android/Image/release/README.md) run and passed its checks and [verify-images.sh](../../Android/Image/verify-images.md).
2. `avb_digest` is the SHA-256 in your release records. Don't copy it from the output of `package.sh`, which only repeats what it was given.
3. No private key for the images or the image package is on the packaging Mac. The `.avbpubkey` file is all it needs.
4. The [image package](image-package.md) was built with the facts file from the same run, and with `--avb-key` and the same key file.
5. `--replaces-from` names the oldest release whose users keep their data. `compare.py` passed for every release from there on.
6. `package.sh` ran with a Developer ID identity, and `verify.sh --notarized --avb-digest` passed after notarising.
7. On a clean Mac, the app from the disk image boots the images from the published package. The engine logs `verified boot: key` with the same SHA-256.
8. If the key is not the one in the last release, stop. Read [If the Android key changes](#if-the-android-key-changes) first.

## The Android public key

The release engine starts only images that one key signed, and it has no key of its own. The app carries the public half in `Contents/Resources/Emulatte.avbpubkey` and passes it on. A Developer ID build takes no other key. Without a key in the bundle it would take one from its saved settings, which any program can edit. So `verify.sh` fails such a bundle, whatever its signature.

[release.py](../../Android/Image/release/README.md) signs the images on a Linux machine. It writes `player-<build>.avbpubkey` beside the image folder, never in it, and prints its SHA-256. Copy only that file to the Mac. The private `avb.pem` stays where it signs. `package.sh` refuses a PEM file.

Write the SHA-256 down once, when you make the key, and keep it with the release records. The app's signature protects the file from then on.

[avb-key.py](avb-key.py) checks the file. The engine takes RSA keys with 2048, 4096 or 8192 bits, and `release.py` makes 4096. The two other numbers in the file follow from the key, so a damaged copy is found too. It can't tell your key from someone else's. Only the SHA-256 can.

## If the Android key changes

Android ties the data of an instance to the key it first ran with. So an app with a new key can't open an old instance.

| Who | What happens to an instance made with the old key |
| --- | --- |
| The app | Refuses before it starts the engine. It says the instance was created with a different Android public key, and to choose the original in Runtime. A Developer ID build doesn't offer that choice. |
| The engine, with the old images | Exits 78, because another key signed them. |
| The engine, with images signed by the new key | Exits 79. The app says to use the original engine, image and key, or a backup. |

Nothing is deleted, but a released app can't open the old instance again. It accepts only the key it carries. The ways back are the last app release with the old key, or a development build and the old public key. An app update with a new key would lock every user out of their data at once. So a change needs a plan before the first public release.

A change can be forced on you. If the private key is lost, you can't sign another image. If it leaks, someone else can.

| Option | Users keep their data | Cost |
| --- | --- | --- |
| **A. Never change it** | Yes | None now. No answer to a lost or leaked key. |
| **B. Start over.** Ship the new key and let users make new instances | No, unless they copied it out first | None in code. |
| **C. Keep old public keys in the app.** It picks the one an instance was made with, from the record it already keeps. New images need the new key | Yes, but an old instance stays on its old images and gets no more updates | A small change in the app, `package.sh` and `verify.sh`. |

A package for another key is [never an update](image-package.md#updates-in-place). That is settled, so no option carries an instance over to new images.

**Recommendation: plan on A, and be ready for C.**

- Treat the key as permanent. Keep two offline backups in different places, and test one before the first release.
- Agree now that a forced change ships as C, never as B. C can wait until it is needed, as long as it is in the same release as the new key. The app already records each instance's key digest.
- Keep every public key you ever ship, and the last app release with each. Without them nobody can open that key's instances.
- After a leak, C still accepts the old key, but only for instances that already ran with it. Downloads need the new one.
- C leaves an old instance without security fixes for good. Tell its owner, and help them move their files to a new instance.

When you do change it, pass the package's own sequence as `--replaces-from`. Set `--min-app-version` of the first image package with the new key to the first app that carries it. Older apps then ask for an update.

## Test without a certificate

```sh
Tools/build-macos.sh
Tools/Release/package.sh --avb-key player.avbpubkey
Tools/Release/verify.sh build/release/Emulatte.app
Tools/Release/dmg.sh --adhoc build/release/Emulatte.app
python3 -B -m unittest discover -s Tests/Android
```

## What goes where

```text
Emulatte.app/Contents/
  MacOS/Emulatte
  Helpers/avo-vmm
  Frameworks/libgfxstream_backend.dylib
             libvulkan.dylib
             libMoltenVK.dylib
             libVkLayer_avo_native_astc.dylib
             Sparkle.framework              once updates are added
  Resources/Renderer/lib64/...              links to Frameworks, and MoltenVK_icd.json
            Renderer/avo-layer/             layer manifest and a link to the layer
            Renderer/source.properties
            Licenses/Engine, Renderer, Sparkle
            Emulatte.avbpubkey              Android public key
            LICENSE, NOTICE, AvoPackages/
```

Apple's [bundle layout](https://developer.apple.com/documentation/bundleresources/placing-content-in-a-bundle) puts helper programs in `Helpers`, libraries in `Frameworks` and data in `Resources`. The engine wants `lib64/` under one folder, so `Resources/Renderer` offers that layout with relative links. `codesign` seals the links.

The engine goes in `Helpers` and not `MacOS` so that macOS doesn't treat it as a second copy of the app. Launchers look for the running manager by bundle identifier.

The Android image is never inside the app.

## Signing and entitlements

`package.sh` signs from the inside out, libraries first and the app last, with the hardened runtime on every file. Developer ID builds also get a secure timestamp.

| File | Developer ID | Ad hoc | Why |
| --- | --- | --- | --- |
| `MacOS/Emulatte` | audio input, camera, location | the same, and library validation off with Sparkle | It asks for the microphone, camera or location when you turn on sharing. It captures the camera and reads the location itself, so the engine needs neither. It loads only system code. Asking the hypervisor for its CPU limit needs no entitlement. |
| `Helpers/avo-vmm` | hypervisor, audio input | the same, and library validation off | Without the first, `hv_vm_create` fails. It is the process that records. |
| The four libraries | none | none | A library runs with its host's entitlements. |
| Sparkle's `Autoupdate`, `Updater.app` and framework | none | none | Sparkle's documented signing for apps outside the sandbox. |

"Hypervisor" is `com.apple.security.hypervisor`, "audio input" is `com.apple.security.device.audio-input`, "camera" is `com.apple.security.device.camera`, "location" is `com.apple.security.personal-information.location` and "library validation off" is `com.apple.security.cs.disable-library-validation`. The development engine's [Engine.entitlements](../Engine/Engine.entitlements) has no audio input, which is why release builds use [engine.entitlements](engine.entitlements).

### Microphone and local network

The engine does the work in both cases. It records through Core Audio and makes the guest's network connections. macOS asks the user on behalf of the app, the engine's responsible code.

| Permission | `Info.plist` key, in the app | Entitlement on the app | Entitlement on the engine | Key for the engine |
| --- | --- | --- | --- | --- |
| Microphone | `NSMicrophoneUsageDescription` | audio input | audio input | none |
| Local network | `NSLocalNetworkUsageDescription` | none | none | none |

For the local network this is Apple's own account. [TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) says that when an app's helper tool uses the network, macOS holds the app responsible, shows the app's name and usage text and records one choice for the whole app. A helper like ours needs no key of its own, and macOS needs no entitlement.

For the microphone Apple says less. It [requires the usage key and the audio input entitlement](https://developer.apple.com/documentation/avfoundation/requesting-authorization-to-capture-and-save-media) before an app asks or captures, and the app is what asks. I found no Apple page on a helper that records. Third-party reports, such as [this one with its `tccd` log](https://github.com/mcdonc/msks/pull/1506), show macOS checking the responsible app's entitlement. The engine has the entitlement too, because it is the hardened process that opens the microphone. Whether its copy is required is untested, as is sharing itself under the hardened runtime. On the first Developer ID build, turn sharing on and watch `log stream --predicate 'subsystem == "com.apple.TCC"'`.

Ad hoc builds can ask again after every rebuild. Apple says local network privacy tracks a program by its signature and needs an Apple-issued identity to do it reliably.

**The renderer needs no library validation exception with Developer ID.** A hardened process may load libraries signed by Apple or by its own team. All of ours carry one team. An ad hoc signature has no team, so a hardened ad hoc engine refuses its own libraries. On macOS 27 a test host did refuse them, and loaded them with the exception. That is why only ad hoc builds have it.

**One library would have needed it.** The engine carries a Vulkan layer inside itself, writes it to the temporary folder and lets the Vulkan loader open it. That copy is signed ad hoc, so a Developer ID engine should refuse it, and games would lose native ASTC textures and multisampled render to texture. `package.sh` takes the same bytes out of the engine with [extract-layer.py](extract-layer.py), signs them with your identity and puts them in the bundle. The app then names that folder in `VK_ADD_LAYER_PATH`. The engine appends its temporary folder after it, and the loader takes the first match. A later engine change that reads the layer from the renderer folder would be cleaner, and would stop it writing code to a temporary folder at all.

**Not needed.** `allow-jit`, `allow-unsigned-executable-memory` and `disable-executable-page-protection` are for a process that runs code it wrote into its own memory. Guest code runs under the hypervisor. A hardened test program with only the hypervisor entitlement mapped a page as executable for a guest and ran it. MoltenVK hands shader compilation to Metal. Real guest rendering hasn't run under the hardened runtime yet. `allow-dyld-environment-variables` isn't needed because nothing sets `DYLD_` variables. `get-task-allow` would fail notarisation.

**Launchers have no entitlements.** They show windows and send input. Only the app captures the camera, reads the location and starts the engine. The app also rejects a launcher that carries an entitlement.

## Changes the app still needs

The packaged files are in place, but the app doesn't look for them. These are small changes in `Shared/PlayerCore/RuntimeConfiguration.swift`.

1. When `Contents/Helpers/avo-vmm` exists in the running bundle, use it and `Contents/Resources/Renderer` without asking. Work the paths out at each launch. Don't save them, because the app can move.
2. `validate()` must follow links. `resourceValues` on a link reports that it isn't a regular file, so the check rejects the renderer as it is laid out. Call `file.resolvingSymlinksInPath()` first.
3. In `prepare()`, give a bundled engine `VK_ADD_LAYER_PATH`, set to `Contents/Resources/Renderer/avo-layer`. If the variable already has a value, the bundled folder goes first.

```swift
environment["VK_ADD_LAYER_PATH"] = renderer.appending(path: "avo-layer").path
```

`verify.sh` warns about the third on an ad hoc build and fails a Developer ID build.

Launchers copy the app's own program, which breaks once Sparkle is linked into it. Read [launchers.md](launchers.md) before adding Sparkle.

`NOTICE` and the two READMEs still say the engine stays outside the app. Update them before the first release.

## What `verify.sh` checks

- `codesign --verify --deep --strict` on the bundle, and each Mach-O on its own.
- The exact entitlements in the table above, the hardened runtime, and with Developer ID a timestamp and one team.
- No unexpected Mach-O, arm64 code in each, and no newer minimum macOS than the app's.
- The engine calls itself a release one when run with `--version`. `package.sh` checks this first and refuses a developer engine, whatever its file name.
- The engine lists `verified-boot` when run with `--features`. A release engine from before that starts any image.
- The Android public key is there, is well formed and is on the list of files that the app's signature covers. Its SHA-256 is the one in `--avb-digest`. A Developer ID build fails without that option. An ad hoc build only warns.
- No `avo-vmm-dev` and no second engine under another name, also inside Sparkle.
- `Info.plist` has the usage texts for the microphone, camera, location and local network.
- Libraries and search paths stay inside the bundle or the system. Links are relative and stay inside.
- No path into the builder's home folder in any file, and no `LSFileQuarantineEnabled`.
- If there is an update feed, it uses HTTPS and comes with the update key and Sparkle's two signature settings.
- Every crate and source named in the two licence indexes has its own texts, as does the third-party code inside gfxstream and cereal, and the renderer's pins match [renderer.sources](../Engine/renderer.sources).
- Gatekeeper's verdict.

| Build | `spctl` should say |
| --- | --- |
| Ad hoc | rejected |
| Developer ID, not yet notarised | rejected, `source=Unnotarized Developer ID` |
| Notarised | accepted, `source=Notarized Developer ID` |

Use `verify.sh --notarized` for the last, which also checks the stapled ticket. It fails on a Mac where Gatekeeper is off.

## Tested and not tested

Tested on an M-series Mac with macOS 27 and ad hoc signatures, on copies of the build.

- `package.sh` and `verify.sh`, including failures for a missing licence, a changed file, an extra entitlement, an outside library and an absolute link.
- A hardened host with the engine's hypervisor and library validation entitlements loaded the packaged renderer through its links, and the loader inserted the signed layer. The packaged engine started and printed its usage. No VM ran.
- Sparkle 2.11.1 inside the bundle, both copied in by `--sparkle` and linked through SwiftPM in a scratch copy of the source.
- An unsigned disk image keeps the app's signature. `appcast.sh` signed a feed with a throwaway key and caught a wrong one.
- The refusals in `notarize.sh` and `dmg.sh` that happen before the keychain or network.

The Android tests also run these scripts on Linux and in CI, with stand-ins for the macOS tools. `package.sh` runs from start to finish that way. They show the checks, the order of the steps and the messages. They don't show what `codesign`, `plutil`, `otool` or `spctl` really answer.

Not run on a Mac since they were added: the Android key in the bundle, the list of signed files that the real `codesign` writes, and the `--version` and `--features` questions to a real engine.

Waiting for the certificate.

- Developer ID signing, timestamps and the same-team loading of the renderer.
- Notarisation, stapling, a signed disk image and Gatekeeper on a clean Mac.
- A launcher created by the notarised app and opened by macOS.
- An update from one notarised version to the next.

Not tested for other reasons. Nobody has started the packaged app, and there is no Android image to boot with it.

## Decisions before the first release

1. **Apple team.** Which account holds the Developer ID certificate. The team identifier is visible in every signature.
2. **Bundle identifier.** `org.local.emulatte` is a placeholder. Changing it after release loses settings, breaks pinned launchers and stops updates, so choose first. It appears in `Info.plist`, `PlayerPaths.identifier`, `LauncherIdentity` and these scripts.
3. **Update feed host.** It needs HTTPS and a stable address, since the app carries the URL.
4. **Image host.** A static file host that takes many files and Range requests. The image holds GPL code, so publish the matching source or a written offer beside it.
5. **Signing keys.** Who holds the Sparkle key and the image key, and where the backups are. Neither belongs on the web host. The same goes for the Android key, which nobody can replace without [a plan](#if-the-android-key-changes).
6. **Licences.** [The engine notes](../Engine/README.md#before-sharing-anything) still say binaries are not cleared for distribution. Settle the engine's BSD attribution and review the notices.
7. **Android key change.** Whether to accept [the recommendation](#if-the-android-key-changes), and who keeps the two backups.
