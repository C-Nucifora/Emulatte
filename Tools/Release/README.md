# Release the Mac app

These scripts turn the development build into an app the public can download. They sign with a Developer ID certificate, or ad hoc so the layout can be tested without one.

**Status.** The Package workflow produces an unsigned disk image containing an ad hoc app for packaging checks. Gatekeeper rejects it. Do not install it. A clean hosted Mac [tested the setup screens](../../Docs/FirstRun.md#first-setup-from-the-disk-image) with the Android download unavailable. A separate test [started the release engine through the Mac library](../../Docs/FirstRun.md#verified-starts-on-28-december-2026) with local Android images and test keys. Nothing has been signed with Developer ID or notarised.

## Packaging in CI

[Package](../../.github/workflows/package.yml) runs on Sundays, on manual dispatch and on pushes that change `Tools/Release/**`, [the setup test](../../Tests/UISmoke/packaged_setup.py) or the workflow itself. It builds the release engine, renderer and app on Apple silicon. A throwaway Android public key and a signed test manifest let it check the image requirements without Android images.

The job verifies the ad hoc app and its licences, then mounts the unsigned disk image read-only and verifies the app again. The first two launches check an unavailable download at a `.invalid` address and the saved storage choice.

The next two launches use a local copy of a signed test package. The test changes the manifest to check signature rejection, restores it and withholds the second image's first chunk. Before retrying, it restores that chunk and removes the first image's chunk from the source. Setup must reuse the verified cache, install all nine files and keep the same instance selected after relaunch. This fixture exercises recovery without booting Android or testing a live HTTPS host.

The `emulatte-adhoc-<commit>` artifact holds the disk image and the app's dSYM for 14 days. The job uses no Developer ID certificate or notary credentials.

For a [live HTTPS check](../../Tests/UISmoke/README.md#first-launch-from-the-disk-image), run **Package** manually on a public commit and select `https_setup`. This run downloads synthetic data from the same commit on GitHub, checks the ordinary image store after relaunch and skips the artifact upload. It needs no release keys or Android binaries.

## What you need

Start with the [release key checklist](keys.md) before making any signing keys.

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

Publish the [Android image package](image-package.md) before the app that needs it.

Set `VERSION` and raise `BUILD` in [version](version). Keep `manifest.json.sig` beside `manifest.json`. Pass the HTTPS address of the manifest and the trusted P-256 public PEM to `package.sh`. Use ASCII letters, digits, dots and hyphens in the host or a bracketed IPv6 address. For an internationalised host name, use its `xn--` form, such as `xn--bcher-kva.example` for `bücher.example`. An explicit port is allowed. The script verifies the signature before writing `EmulatteImageManifestURL` and `EmulatteImagePublicKeys` to the staged app. Repeat `--public-key` to trust both keys during a change. If the app already has these settings, omit both options to check them as they stand.

Read the expected URL and each [download key digest](keys.md#android-and-its-download) from your independent release record. Both scripts require these for Developer ID. Repeat `--public-key-digest` for every trusted key. An extra or missing key fails the check.

```sh
. Tools/Release/version
Tools/build-macos.sh
mkdir -p build/release
dsymutil build/Emulatte.app/Contents/MacOS/Emulatte -o build/release/Emulatte.dSYM
identity='Developer ID Application: Your Name (TEAMID)'
avb_digest='the SHA-256 on record'
record=(--expected-manifest-url 'the HTTPS URL on record' --public-key-digest 'the DER key SHA-256 on record')
oldest=(--min-image-sequence 12 --min-rollback-index 1796428801 --newest-release package/manifest.json)
download=(--manifest-url https://images.example.com/manifest.json --public-key image-key.pub.pem)
Tools/Release/package.sh --identity "$identity" --avb-key player.avbpubkey "${oldest[@]}" "${record[@]}" "${download[@]}"
Tools/Release/notarize.sh --keychain-profile emulatte-notary build/release/Emulatte.app
Tools/Release/verify.sh --notarized --avb-digest "$avb_digest" "${oldest[@]}" "${record[@]}" build/release/Emulatte.app
Tools/Release/dmg.sh --identity "$identity" build/release/Emulatte.app
Tools/Release/notarize.sh --keychain-profile emulatte-notary "build/release/Emulatte-$VERSION.dmg"
(
  set -e
  work=$(mktemp -d "${TMPDIR:-/tmp}/emulatte.XXXXXXXX")
  mount="$work/image"
  trap 'rmdir "$work"' EXIT
  hdiutil attach -readonly -nobrowse -mountpoint "$mount" "build/release/Emulatte-$VERSION.dmg"
  trap 'diskutil eject "$mount" && rmdir "$work"' EXIT
  Tools/Release/verify.sh --notarized --avb-digest "$avb_digest" "${oldest[@]}" "${record[@]}" "$mount/Emulatte.app"
)
```

Take the two numbers in `oldest` from [the rule below](#the-oldest-android-a-release-takes). The manifest is the one of the newest image package.

`package.sh` strips the debug symbol entries, which name folders on your Mac. Keep the `dSYM` so you can read crash reports.

Store the notary credentials once, before the first release.

```sh
xcrun notarytool store-credentials emulatte-notary --apple-id YOU --team-id TEAMID
```

`codesign` may ask for access to the private key the first time. Choose Always Allow, or run `security set-key-partition-list` for a build machine with no screen. `notarize.sh` and `dmg.sh` take no passwords and stop with a message when a credential is missing. A locked keychain can still make macOS ask to unlock it, so unlock it first, or use `--key`, `--key-id` and `--issuer`.

Notarise the app and staple its ticket before creating the disk image. This lets Gatekeeper check the copy in Applications offline. `verify.sh --notarized` checks for the app's ticket even when the disk image has its own.

Once the app can check for Mac updates with Sparkle, publish the [update feed](updates.md) too.

## Release checklist

1. The images came from one [release.py](../../Android/Image/release/README.md) run and passed its checks and [verify-images.sh](../../Android/Image/verify-images.md).
2. `avb_digest` is the SHA-256 in your release records. Don't copy it from the output of `package.sh`, which only repeats what it was given.
3. No private key for the images or the image package is on the packaging Mac. Bring the `.avbpubkey` file, the newest package manifest, its detached signature and the package verification keys.
4. The [image package](image-package.md) was built with the facts file from the same run, and with `--avb-key` and the same key file.
5. `--replaces-from` names the oldest release whose users keep their data. `compare.py` passed for every release from there on.
6. The image package is on the server before the app that names it. `image-package.py verify` passed on the published copy with `--avb-key`, `--minimum-sequence` and `--minimum-rollback-index` set to what the app carries.
7. Both numbers follow [the rule](#the-oldest-android-a-release-takes) and are in your release records. If the rollback index went up, every condition there holds.
8. `package.sh` ran with a Developer ID identity, and `verify.sh --notarized` passed on the notarised app and again on the mounted disk image, with the recorded URL, key digests and both minimums.
9. On a clean Mac, the app from the disk image boots the images from the published package. The engine logs `verified boot: key` with the same SHA-256.
10. If the key is not the one in the last release, stop. Read [If the Android key changes](#if-the-android-key-changes) first.

## The Android public key

### What the engine checks today

The release engine checks the images against the supplied Android public key and enforces a minimum rollback index. Both `package.sh` and `verify.sh` check the [engine features](#what-verifysh-checks) that the app needs. Two images signed with test keys passed [five command-line boots](../Engine/README.md#test-status), including an update and a manual rollback.

An earlier engine entered a restart loop when dm-verity found damage it couldn't repair. The release engine now exits with code 78 in that case. We still need to verify this on a running guest.

### Where the key goes

With verified boot, the release engine starts only images that one key signed, and it has no key of its own. The app carries the public half in `Contents/Resources/Emulatte.avbpubkey` and passes it on. A Developer ID build takes no other key. Without a key in the bundle it refuses to start Android, and `verify.sh` fails such a bundle, whatever its signature.

[release.py](../../Android/Image/release/README.md) signs the images on a Linux machine. It writes `player-<build>.avbpubkey` beside the image folder, never in it, and prints its SHA-256. Copy only that file to the Mac. The private `avb.pem` stays where it signs. `package.sh` refuses a PEM file.

Write the SHA-256 down once, when you make the key, and keep it with the release records. The app's signature protects the file from then on.

[avb-key.py](avb-key.py) checks the file. The engine takes RSA keys with 2048, 4096 or 8192 bits, and `release.py` makes 4096. The two other numbers in the file follow from the key, so a damaged copy is found too. It can't tell your key from someone else's. Only the SHA-256 can.

## The oldest Android a release takes

Any program that runs under the person's account can edit or delete everything in the app's support folder. That includes the engine's rollback record and the record of the installed images. So the app carries the oldest Android it takes in its signed `Info.plist`.

| `Info.plist` key | Option of `package.sh` | Holds for |
| --- | --- | --- |
| `EmulatteMinimumImageSequence` | `--min-image-sequence` | Downloads, and new instances made from them |
| `EmulatteMinimumRollbackIndex` | `--min-rollback-index` | Every start of every instance. The engine gets it as `--avb-min-rollback`. The app starts no engine that doesn't list `min-rollback` |

A Developer ID build needs both and has no default. Without them the signed app refuses to download or start Android. An ad hoc build can leave both out. `verify.sh` warns if both are missing. The release engine still checks the Android key and the image store still verifies package signatures. If you set either minimum, set both.

**Only the rollback index stops a hostile program.** The sequence is checked when images are downloaded or imported from the app's own store. A program can also edit the saved settings to name a folder with older signed images. The engine then checks the key and the rollback index, and never sees a sequence.

### Which numbers go in

**Image sequence: raise it in every app release.** Use the `sequence` of the newest image package on the server. Publish the package first, or a new user can't download anything. Existing instances are left alone. They keep starting and can still be updated.

**Rollback index: keep it, unless an old image has become dangerous.** Use the `rollbackIndex` from the facts file of the oldest release that may still start. In the first release, that is the release itself. Raise it when a newer image fixes a hole that you must not let people go back to. Until you raise it, a program can bring that hole back by swapping in the older signed images.

**Never set a number above the newest release that the app can install.** Nothing could start then, and nothing could be installed. `package.sh` and `verify.sh` take the manifest of the newest image package as `--newest-release` and refuse numbers above it. They also refuse if it is for another Android key or needs a newer app. Both scripts require it for a Developer ID build. It isn't the facts file, because that has no `sequence`. Both scripts check the local manifest signature. Step 6 of the [checklist](#release-checklist) also verifies the chunks and images on the published copy.

Never lower either number.

### What raising the rollback index does

The engine takes the index as the lowest that may run, for all images and whatever the instance says. It holds for a first install, a start, an update and going back. An update checks only the new images. So an instance below the index can't start, but it can still update, and its data is untouched. It must be **updated first**.

- Leaving it alone would undo the limit. The app can't tell an honest old instance from one that a program made look old.
- Refusing it without a way on would lock people out of their data.
- The images an instance could go back to may fall below the index too. Then it can't go back.

Raise the index only if all of these hold.

1. A published image package has the new index or a higher one.
2. Its `minimumReplaceableSequence` reaches back to the oldest release that anyone may still run. An instance from before that can never start again.
3. The app updates images in place. When the engine ends with exit code 78 and the word `rollback` for an instance it could otherwise start, the app offers the update and not a fresh start.
4. People have had time to update. Someone who is offline can't use Android until they have downloaded the new images.

The app can update compatible signed releases in place. Keep the first release's index until all four checks pass, including recovery after a rollback refusal.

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

**The app supplies a signed Vulkan layer.** The engine also writes an ad hoc copy to a temporary folder. A Developer ID engine should refuse that copy, which would cost games native ASTC textures and multisampled render to texture. [package.sh](package.sh) extracts the same library from the engine and signs it with your identity. The app puts the bundled copy first in `VK_ADD_LAYER_PATH`. The engine appends its temporary folder, and the loader takes the first match.

[verify.sh](verify.sh) checks both Vulkan manifests and follows all four renderer links to their named libraries in `Frameworks`. Rust builds the layer manifest from three literal strings and two names. [extract-layer.py](extract-layer.py) looks for all five in the engine. When updating Avo, compare [the layer manifest](VkLayer_avo_native_astc.json) with the JSON the engine writes at startup. The string check alone cannot tell how the engine assembles them.

**Not needed.** `allow-jit`, `allow-unsigned-executable-memory` and `disable-executable-page-protection` are for a process that runs code it wrote into its own memory. Guest code runs under the hypervisor. A hardened test program with only the hypervisor entitlement mapped a page as executable for a guest and ran it. MoltenVK hands shader compilation to Metal. The ad hoc helper rendered Android Settings on an M3 Pro with the hardened runtime enabled. Developer ID library validation still needs testing. `allow-dyld-environment-variables` isn't needed because nothing sets `DYLD_` variables. `get-task-allow` would fail notarisation.

**Launchers have no entitlements.** They show windows and send input. Only the app captures the camera, reads the location and starts the engine. The app also rejects a launcher that carries an entitlement.

## How the app finds them

`Shared/PlayerCore/BundledRuntime.swift` looks for `Contents/Helpers/avo-vmm`, `Contents/Resources/Renderer` and the Android public key in the running app at each launch, and uses them without asking. It never saves the paths, because the app can move. It follows the renderer's links and refuses one that leads out of the bundle. It names `Contents/Resources/Renderer/avo-layer` first in `VK_ADD_LAYER_PATH`. If the program doesn't mention that variable, `verify.sh` warns on an ad hoc build and fails a Developer ID build.

Launchers copy the app's own program, which breaks once Sparkle is linked into it. Read [launchers.md](launchers.md) before adding Sparkle.

## What `verify.sh` checks

- `codesign --verify --deep --strict` on the bundle, and each Mach-O on its own.
- The exact entitlements in the table above, the hardened runtime, and with Developer ID a timestamp and one team.
- No unexpected Mach-O, arm64 code in each, and no newer minimum macOS than the app's.
- The engine calls itself a release one when run with `--version`. `package.sh` checks this first and refuses a developer engine, whatever its file name.
- The engine lists `verified-boot`, `min-rollback` and `local-network-guard` when run with `--features`. A release engine without the first starts any image, and one without the second starts older ones. The third blocks local network access by default.
- The engine also lists `instance-state` so the app can start Android and `updates-in-place` so it can update existing instances.
- The Android public key is there, is well formed and is on the list of files that the app's signature covers. Its SHA-256 is the one in `--avb-digest`. A Developer ID build fails without that option. An ad hoc build only warns.
- `Info.plist` has the oldest image sequence and rollback index, as whole numbers that aren't swapped, and equal to `--min-image-sequence` and `--min-rollback-index`. A Developer ID build fails without those options. An ad hoc build without the two keys only warns.
- The app version is text. An ad hoc app without a download address or keys gets a warning when no manifest was supplied.
- With `--newest-release`, the app has an HTTPS manifest address and a trusted key that verifies the manifest signature. Its sequence, rollback index, Android key and app version all fit. The check prints the URL and every download key digest and compares them with the release record.
- No `avo-vmm-dev` and no second engine under another name, also inside Sparkle.
- `Info.plist` has the usage texts for the microphone, camera, location and local network.
- Libraries and search paths stay inside the bundle or the system. Links are relative and stay inside.
- No path into the builder's home folder in any file, and no `LSFileQuarantineEnabled`.
- If there is an update feed, it uses HTTPS and comes with the update key and Sparkle's two signature settings.
- The app's `LICENSE`, `NOTICE` and three `AvoPackages` files match the checkout. If the app includes Sparkle, the framework version and its licence must match a [reviewed release](updates.md#licence-check).
- The engine notices include the Rust compiler record in `rust/rustc.txt`. Each crate and source in the two licence indexes has its licence texts, as does the third-party code inside gfxstream and cereal. The renderer's pins match [renderer.sources](../Engine/renderer.sources).
- The engine's `LICENSE`, `NOTICE`, `LICENSE-BSD-3-Clause` and `README.md` match [ThirdParty/AvoEngine](../../ThirdParty/AvoEngine) byte for byte. Rebuild the engine if its notices have changed.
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
- A hardened host with the engine's hypervisor and library validation entitlements loaded the packaged renderer through its links, and the loader inserted the signed layer. A [separate command-line test](../Engine/README.md#test-status) booted Android twice with the bundled engine and renderer.
- Sparkle 2.11.1 inside the bundle, both copied in by `--sparkle` and linked through SwiftPM in a scratch copy of the source.
- An unsigned disk image keeps the app's signature. `appcast.sh` signed a feed with a throwaway key and caught a wrong one.
- The refusals in `notarize.sh` and `dmg.sh` that happen before the keychain or network.

The Android tests also run these scripts on Linux and in CI, with stand-ins for the macOS tools. `package.sh` runs from start to finish that way. They show the checks, the order of the steps and the messages. They don't show what `codesign`, `plutil`, `otool` or `spctl` really answer.

An ad hoc test bundle passed verification with a signed Android public key, image sequence floor 1 and rollback floor 1796428801. A command-line probe in place of the app executable installed a signed test package from local files, found the bundled engine and renderer, prepared a software boot and released both locks. It stopped before starting a VM.

On 26 December 2026 a test run [started Android through the packaged app's windows](../../Docs/FirstRun.md#results-from-26-december-2026). It selected the developer engine, renderer and development image folder in file panels and created a 64 GiB instance.

On 27 December the [Mac library started the bundled release engine](../../Docs/FirstRun.md#verified-starts-on-27-december-2026) with the GPU renderer. A test entry point supplied a local image folder on the first start and just the saved instance on the second. Both boots passed verification. A [second test](../../Docs/FirstRun.md#install-and-update-from-signed-packages) installed two signed local packages, went back before booting the update, applied it again and restarted.

On 28 December the [mounted app](../../Docs/FirstRun.md#first-setup-from-the-disk-image) offered a local folder when the download check failed. It kept the 128 GB choice across a relaunch without creating any Android disks. In a separate run with `https_setup` enabled, the app installed a signed test package over HTTPS and selected the same instance after relaunch. Both tests ran the executable directly. The test package cannot boot. A first launch from the Finder with a real Android download remains untested.

Waiting for the certificate.

- Developer ID signing, timestamps and the same-team loading of the renderer.
- Notarisation, stapling, a signed disk image and Gatekeeper on a clean Mac.
- A launcher created by the notarised app and opened by macOS.
- An update from one notarised version to the next.

The packaged app's `--inspect` and `--probe` commands ran without opening windows. That bundle had no Developer ID signature. A build that has one refuses both commands with exit status 69. The [engine tests](../Engine/README.md#test-status) describe the signed images and the display checks.

## Decisions before the first release

1. **Apple team.** Which account holds the Developer ID certificate. The team identifier is visible in every signature.
2. **Bundle identifier.** `org.local.emulatte` is a placeholder. Changing it after release loses settings, breaks pinned launchers and stops updates, so choose first. It appears in `Info.plist`, `PlayerPaths.identifier`, `LauncherIdentity` and these scripts.
3. **Update feed host.** It needs HTTPS and a stable address, since the app carries the URL.
4. **Image host.** A static file host that takes many files and Range requests. The image holds GPL code, so publish the matching source or a written offer beside it.
5. **Signing keys.** Who holds the Sparkle key and the image key, and where the backups are. Neither belongs on the web host. The same goes for the Android key, which nobody can replace without [a plan](#if-the-android-key-changes).
6. **Licences.** [The engine notes](../Engine/README.md#before-sharing-anything) still say binaries are not cleared for distribution. Settle the engine's BSD attribution and review the notices.
7. **Android key change.** Whether to accept [the recommendation](#if-the-android-key-changes), and who keeps the two backups.
