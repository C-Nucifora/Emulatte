# Release keys

## Ten minute checklist

Allow extra time for Apple enrolment, key generation, builds and the rehearsal.

1. Rehearse with disposable keys before making the real ones.
2. Choose the Apple team and decide how to support old Android instances if the boot key changes.
3. On your Mac, mount a private encrypted volume and make the Android and download keys once.
4. Request Developer ID Application from Apple and export the identity with a password.
5. When adding Sparkle, make its update key and save the public value.
6. Back up all private keys offline and test that you can restore them.
7. Give the Linux signer the Android folder and download key over encrypted storage.
8. Record the Android public key digest and put only public values in the app.
9. Verify the signed download and app, then check for stray copies and eject the volume.

A private key lets you sign. Anyone with its public half can check the signature. Keep each private key for as long as anyone depends on it. Making another one cannot recover a lost key.

## Make the keys once

Run these commands yourself from the checkout on a Mac you control. Use a separate volume for Mac signing exports so the Android private keys stay off the packaging Mac. Use Python 3.10 or later and OpenSSL. Mount a fresh encrypted volume named EmulatteKeys outside any synced folder. Stop if any command fails.

### Android and its download

```sh
umask 077
vault=/Volumes/EmulatteKeys
keys="$vault/release"
(
  set -e
  mount | grep -F " on $vault ("
  mkdir "$keys"
  python3 Android/Image/release/keys.py "$keys/android"
  python3 Tools/Release/image-package.py keygen \
    --private "$keys/image-key.pem" --public "$keys/image-key.pub.pem"
)
```

- **Android Verified Boot (AVB).** `android/avb.pem` signs the boot metadata that authenticates the images with RSA-4096 and SHA-256. Keep the whole folder. [keys.py](../../Android/Image/release/keys.py) also creates 60 RSA-4096 certificate pairs for APKs and APEX containers and 42 RSA-4096 APEX payload keys. Android checks those inside the guest.
- **Download.** `image-key.pem` signs the exact bytes of `manifest.json` with ECDSA P-256 (256 bits) and SHA-256. The manifest names the hashes of the chunks and images. Put the full public PEM from `image-key.pub.pem` in one string in the `EmulatteImagePublicKeys` array in `macOS/Bundle/Info.plist`. Set `EmulatteImageManifestURL` to the HTTPS URL ending in `/manifest.json` before building.

Run [release.py](../../Android/Image/release/README.md#build) and [build and verify the download](image-package.md#make-and-check-one) on your own x86-64 Linux signer. Give it a private copy on encrypted storage that preserves Unix permissions. Keep the Android folder at 0700 and files at 0600.

Bring back the public `player-*.avbpubkey` and manifest on separate media. Record the SHA-256 printed by the signer separately. On the Mac, compare it with `python3 Tools/Release/avb-key.py /path/to/player-BUILD.avbpubkey` using the file you brought back. Pass that file to `package.sh --avb-key`. The app carries it in `Contents/Resources/Emulatte.avbpubkey`. Pass the recorded digest to `verify.sh --avb-digest`.

### Apple

[Join the Apple Developer Program](https://developer.apple.com/programs/enroll/) for USD 99 per year or the local price. The Account Holder should [request Developer ID Application](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/). Developer ID Installer signs installer packages. We ship a disk image.

In Keychain Access, choose Certificate Assistant > Request a Certificate From a Certificate Authority. Save the request to disk and select RSA, 2048 bits under key pair information. Upload only the request in Certificates, Identifiers & Profiles. Download and open the certificate on the same Mac. Check that the identity appears in this list.

```sh
security find-identity -v -p codesigning
```

Use the full Developer ID Application name as `--identity` for the app and disk image. The code signature carries the public certificate. macOS checks Apple's chain of trust. In Keychain Access > My Certificates, export the certificate **with its private key** as a password-protected `.p12` to a separate encrypted volume named MacSigning. The downloaded certificate alone cannot sign.

### Mac updates

Once [Sparkle](updates.md) is integrated, use Sparkle 2.11.1 and the Mac signing volume. Use the same account name every time.

```sh
keys=/Volumes/MacSigning
bin="$HOME/Sparkle-2.11.1/bin"
"$bin/generate_keys" --account Emulatte
"$bin/generate_keys" --account Emulatte -p
"$bin/generate_keys" --account Emulatte -x "$keys/sparkle-key"
chmod 600 "$keys/sparkle-key"
```

The first command stores the key in the login keychain. Pass the public value from `-p` to `package.sh --update-public-key` for `SUPublicEDKey` in the app's Info.plist. [appcast.sh](appcast.sh) takes the export via `--key-file` to sign the feed and downloads with Ed25519 (32-byte public key).

## Keep and check the copies

Keep the files in an encrypted password manager that accepts attachments and a separate encrypted offline backup. Store the unlock password separately. Test a restore on encrypted storage and compare the files with the originals. Keep the Apple and Sparkle keychain entries on the signing Mac. Never put real private keys in CI, an agent's scratch folder, the repository, a web server or unencrypted cloud storage.

Eject each mounted volume on the Mac where you used it. Check the checkout and your home folder for unexpected exports, including ignored files.

```sh
diskutil eject /Volumes/EmulatteKeys
diskutil eject /Volumes/MacSigning
git status --short --ignored
find "$HOME" "$PWD" -type f \( -name '*.pk8' -o -name '*.pem' -o -name '*.p12' -o -name 'sparkle-key' \) -print
```

Review matches before removing anything. Check Trash, backups and sync history too. A filename search misses renamed files, inaccessible folders and snapshots. It cannot prove erasure.

## Rehearse without release keys

Use a disposable [Linux build machine](../../Android/Image/remix/README.md#build-on-linux) with at least 40 GB free plus space for the download package. From the checkout, run this in Bash. It deletes its private work directory on exit. Never point it at real keys.

```bash
(
  set -eu
  umask 077
  lab=$(mktemp -d "$HOME/emulatte-rehearsal.XXXXXXXX")
  trap 'rm -rf "$lab"' EXIT
  python3 Android/Image/release/keys.py "$lab/android"
  python3 Android/Image/release/release.py "$lab/work" --keys "$lab/android" --version 1
  tool=Tools/Release/image-package.py
  python3 "$tool" keygen --private "$lab/test.pem" --public "$lab/test.pub.pem"
  set -- "$lab"/work/player-*.avbpubkey
  test "$#" -eq 1
  images=${1%.avbpubkey}
  python3 "$tool" build "$images" "$lab/package" --facts "$images.facts.json" \
    --avb-key "$1" --key "$lab/test.pem" --version rehearsal --sequence 1 --replaces-from 1
  python3 "$tool" verify "$lab/package" --public-key "$lab/test.pub.pem" --avb-key "$1"
)
```

The image builder signs and audits the nine images. The last step checks the manifest signature and image contents. Destroy the disposable machine afterwards. This does not boot Android.

The Package workflow checks the Mac half with a synthetic public key and manifest, an ad hoc app and an unsigned disk image. It never signs Android. A second x86-64 Linux job could run the rehearsal with disposable keys on a runner with enough disk space. To test both halves together, pass only the public key, digest and manifest to the Mac job.

## If a key is lost or exposed

Stop signing. Restore a lost key from a trusted backup. If someone else may have a copy, treat signatures from it as suspect even after restoring it.

| Key | What users see and what you can change |
| --- | --- |
| Android | Losing the key stops new releases for existing instances. Old instances still work with the old app and images. A different boot key blocks startup and cannot unlock their data. The app takes one AVB key. Before publishing, [decide whether to keep the old app available or build support for separate old instances](README.md#if-the-android-key-changes). A second key would still require fresh instances for new images. Changing individual APK or APEX signers can also prevent updates. |
| Download | An unknown signature stops the download. Ship an app with both public PEMs before switching signers. [The verifier](../../Runtime/ImageStore/Manifest.swift) accepts either. Once the old key is removed, old signed installation records may need a fresh download. For exposure, remove the compromised key promptly and tell users to update the app. |
| Sparkle | No automatic updates today. The planned app has one update key. A different signature can block the feed. [Sparkle rotation](https://sparkle-project.org/documentation/#rotating-signing-keys) lets you change either the update key or the Apple identity in one release. Keep the other unchanged. With our settings, changing the update key needs a Developer ID signed, notarised and stapled disk image. Signed feed recovery can be delayed. Offer a verified manual download. |
| Apple | Request another Developer ID Application certificate under the same team. The app has no list of pinned Apple certificates. Losing the private key alone leaves existing copies signed. For exposure, contact Apple about revocation immediately. Revocation can stop already installed apps launching. Supply a newly signed and notarised build. |

## Gaps

- Android signing needs Linux. The Android tools need unencrypted files and have no hardware key option. The download signer accepts an encrypted PEM with `--passphrase-file`, but `keygen` writes plaintext.
- [ImageSource](../../Shared/PlayerCore/ImageSource.swift) accepts multiple download keys. The command-line verifier takes one per run. `package.sh` neither fills the download settings nor verifies the manifest signature. Run the [release checklist](README.md#release-checklist).
- There is no AVB migration for existing data. Sparkle still needs the launcher split, app integration and a rotation test. Its feed script requires a file export.
