# Release keys

## Ten minute checklist

Allow extra time for Apple enrolment, key generation, builds and the rehearsal.

1. Rehearse with disposable keys before making the real ones.
2. Choose the Apple team and decide how to support old Android instances if the boot key changes.
3. On your Mac, mount a private encrypted volume and make the Android keys and encrypted download key once.
4. Request Developer ID Application from Apple and export the identity with a password.
5. When adding Sparkle, make its update key and save the public value.
6. Back up all private keys offline and test that you can restore them.
7. Give the Linux signer the Android folder and download key on encrypted storage. Bring the passphrase separately.
8. Record the Android digest, manifest URL and every download key digest. Check them when packaging.
9. Check the app on the mounted disk image, remove stray copies and eject the private volumes.
10. From another machine, fetch and verify the published download with the recorded keys and both minimums.

A private key lets you sign. Anyone with its public half can check the signature. Keep each private key for as long as anyone depends on it. Making another one cannot recover a lost key.

## Make the keys once

Run these commands yourself from the checkout on a Mac you control. Use a separate volume for Mac signing exports so the Android private keys stay off the packaging Mac. Use Python 3.10 or later and OpenSSL. Mount a fresh encrypted volume named EmulatteKeys outside any synced folder. Stop if any command fails.

### Android and its download

The rehearsal used OpenSSL 3.0.2 on Linux. Check with `openssl version`. The Mac's built-in LibreSSL is untested. For encrypted keys use OpenSSL 3 with `pkcs8 -iter`. If needed, run `brew install openssl@3`, then `export PATH="$(brew --prefix openssl@3)/bin:$PATH"` and check again.

Mount a separate encrypted volume named EmulattePass. Use a new file so an existing passphrase cannot be overwritten.

```sh
umask 077
pass=/Volumes/EmulattePass/download-pass
(
  set -eC
  mount | grep -F ' on /Volumes/EmulattePass ('
  openssl rand -base64 32 > "$pass"
)
```

Save that one line in your password manager using its secure import or paste feature. Never type it into a shell command. Keep it separate from the key and its backup. Use the file for key generation and signing. Use one UTF-8 line without a byte order mark, with at least 20 characters and at most 1,022 bytes. A final Unix newline is optional. This leaves room for the newline and a terminator in OpenSSL's 1,024-byte input buffer. A longer line can be truncated, so the saved text may fail to unlock the key.

The generator encrypts the key in memory with AES-256-CBC and 600,000 PBKDF2 iterations. It reads the file back and removes it if it cannot confirm the iteration count.

```sh
umask 077
vault=/Volumes/EmulatteKeys
keys="$vault/release"
(
  set -e
  test -s "${pass:?Set pass to the passphrase file}"
  mount | grep -F " on $vault ("
  mkdir "$keys"
  python3 Android/Image/release/keys.py "$keys/android"
  python3 Tools/Release/image-package.py keygen \
    --private "$keys/image-key.pem" --public "$keys/image-key.pub.pem" --passphrase-file "$pass"
)
```

- **Android Verified Boot (AVB).** `android/avb.pem` signs the boot metadata that authenticates the images with RSA-4096 and SHA-256. Keep the whole folder. [keys.py](../../Android/Image/release/keys.py) also creates 60 RSA-4096 certificate pairs for APKs and APEX containers and 42 RSA-4096 APEX payload keys. Android checks those inside the guest.
- **Download.** `image-key.pem` signs the exact bytes of `manifest.json` with ECDSA P-256 (256 bits) and SHA-256. The manifest names the hashes of the chunks and images. Use [the packaging command](README.md#from-a-clean-checkout-to-a-disk-image) with `--manifest-url` and `--public-key`. It writes the HTTPS URL and trusted public keys into the app after checking the manifest signature. Repeat `--public-key` on `package.sh` and `image-package.py verify` during rotation. `verify.sh --newest-release` reads the keys from the signed app.

Record the intended HTTPS manifest URL and the SHA-256 of each public key in DER SubjectPublicKeyInfo form. Do this when you create the key, independently of the packaging inputs.

```sh
(set -o pipefail && openssl ec -pubin -in "$keys/image-key.pub.pem" -pubout -outform DER | shasum -a 256)
```

Pass the recorded URL as `--expected-manifest-url` and each digest as `--public-key-digest` to both packaging and final verification. Both scripts print the address and key digests. A Developer ID build must match the whole list, including during rotation.

Run [release.py](../../Android/Image/release/README.md#build) and [build and verify the download](image-package.md#make-and-check-one) on your own x86-64 Linux signer. Give it a private copy on encrypted storage that preserves Unix permissions. Keep the Android folder at 0700 and files at 0600.

After transferring the keys, unmount their transport volume. Bring the EmulattePass volume to the Linux signer separately. Mount it privately, set `pass` to the mounted path of `download-pass` and pass `--passphrase-file "$pass"` to `image-package.py build`. Unmount it as soon as signing finishes. Never copy the passphrase into the key folder, command line or environment.

Bring back the public `player-*.avbpubkey`, `manifest.json` and `manifest.json.sig` on separate media. Use your own copy of `image-key.pub.pem`. Record the SHA-256 printed by the signer separately. On the Mac, compare it with `python3 Tools/Release/avb-key.py /path/to/player-BUILD.avbpubkey` using the file you brought back. Pass that file to `package.sh --avb-key`. The app carries it in `Contents/Resources/Emulatte.avbpubkey`. Pass the recorded digest to `verify.sh --avb-digest`.

### Check the published download

Local checks pass if the record and the app contain the same wrong address or keys. Take the address from the independently maintained publishing plan and the digests from key creation. Never make the record from build output.

As the last step, use another machine to fetch the published `manifest.json` from the recorded URL, its adjacent `.sig` file and the referenced `chunks/` files. Preserve the directory layout. Compare the trusted public keys with the independent record and run [the download verifier](image-package.md#make-and-check-one) on that copy with `--public-key` for each trusted key, `--avb-key`, `--app-version`, `--minimum-sequence` and `--minimum-rollback-index` for the release.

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

Keep the files in an encrypted password manager that accepts attachments and a separate encrypted offline backup. Store the unlock password separately. Test a restore on encrypted storage and compare the files with the originals. Keep the Apple and Sparkle keychain entries on the signing Mac. Never put real private keys in CI, a scratch folder, the repository, a web server or unencrypted cloud storage.

Unlock the restored download key at the OpenSSL prompt with the line retrieved from the password manager. Compare its public half with your original. Stop if either command fails.

```sh
restored=/Volumes/Restore/image-key.pem
openssl pkey -in "$restored" -pubout -out /Volumes/Restore/check.pub.pem
cmp /Volumes/Restore/check.pub.pem /Volumes/EmulatteKeys/release/image-key.pub.pem
```

Eject each mounted volume on the Mac where you used it. Check the checkout and your home folder for unexpected exports, including ignored files.

```sh
diskutil eject /Volumes/Restore
diskutil eject /Volumes/EmulattePass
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
  openssl rand -base64 32 > "$lab/pass"
  python3 "$tool" keygen --private "$lab/test.pem" --public "$lab/test.pub.pem" --passphrase-file "$lab/pass"
  set -- "$lab"/work/player-*.avbpubkey
  test "$#" -eq 1
  images=${1%.avbpubkey}
  Android/Image/verify-images.sh "$images"
  python3 "$tool" build "$images" "$lab/package" --facts "$images.facts.json" \
    --avb-key "$1" --key "$lab/test.pem" --passphrase-file "$lab/pass" \
    --version rehearsal --sequence 1 --replaces-from 1
  python3 "$tool" verify "$lab/package" --public-key "$lab/test.pub.pem" --avb-key "$1" \
    --app-version 0.1.0 --minimum-sequence 1 --minimum-rollback-index 1796428801 --extract "$lab/unpacked"
)
```

The image builder signs and audits the nine images. The last step checks the manifest signature and image contents. Destroy the disposable machine afterwards. This does not boot Android.

The Package workflow checks the Mac half with a synthetic Android public key and a manifest signed with a disposable P-256 key, an ad hoc app and an unsigned disk image. It checks the app again on the mounted image. It never signs Android. A second x86-64 Linux job could run the rehearsal with disposable keys on a runner with enough disk space. To test both halves together, send the Mac job only the two public keys, recorded digests and URL, manifest and signature.

<details>
<summary>Linux rehearsal results, 26 December 2026</summary>

The commands above used build 17174557.1 on x86-64 Linux with six CPUs, 12 GiB of memory and cached, hash-checked inputs. The Android audit counted 339 signatures from the disposable keys. The nine images totalled 8,734,814,516 bytes. The keys and passphrase were deleted after the checks.

| Step | Seconds | Result |
| --- | ---: | --- |
| `keys.py` | 126.96 | 163 files, 395,053 bytes |
| `release.py --version 1` | 604.36 | Includes 238.7 seconds signing. The AVB public key was 1,032 bytes |
| `verify-images.sh` with avbtool | 0.28 | Metadata passed. The build had already audited and removed the target-files archive |
| `image-package.py keygen --passphrase-file` | 0.25 and 0.24 | 399-byte encrypted private key and 178-byte public PEM |
| `image-package.py build` | 149.79 | 38 chunks, 1,093,201,716 bytes. Manifest 13,463 bytes, signature 70 bytes |
| `image-package.py fits` | 0.04 each | Set the URL and key in a staged plist, then checked both against the record |
| `package.sh` including `verify.sh` | 0.81 | Real manifest and keys with test stand-ins for macOS tools |
| `verify.sh --notarized` | 0.57 | Same test stand-ins with the recorded URL, digests and minimums |
| Engine `verify()` | 0.15 | Verified the raw images against the AVB key |
| Python `verify()` | 36.61 | One trusted key, all images checked |
| `image-package.py verify --extract` | 38.12 | Both public keys, signer second. All nine images matched |
| Swift checks | 5.00 | Verified the manifest, both floors, AVB digest, compressed chunks and extracted files |

A restored copy of the encrypted key unlocked with the saved passphrase and produced the original public key. The checks used app version 0.1.0, sequence 1 and rollback index 1796428801. A temporary Swift 6.4.4 program used [Manifest](../../Runtime/ImageStore/Manifest.swift), the app's release checks and [file hash check](../../Runtime/ImageStore/Storage.swift) with Swift Crypto 4.5.2 in place of CryptoKit. Python unpacked the images. The Linux package excludes the Mac downloader and Apple's Compression framework.

Both verifiers refused each change below. The messages omit file names and digests. The packaging check also refused the four manifest and key errors. It does not read chunks.

| Change | Python verifier | Swift verifier |
| --- | --- | --- |
| Sign with an untrusted key | The manifest signature does not match any public key. | The image signature could not be verified. |
| Flip one bit in a chunk | Chunk is damaged or incomplete. | A downloaded part is incomplete or damaged. |
| Remove its last byte | Chunk is damaged or incomplete. | A downloaded part is incomplete or damaged. |
| Lower the index to 1796428800 and sign again with the trusted key | The engine would start only 1796428801 or later. | This release is too old for the app, which needs rollback index 1796428801 or later. |
| Check the signed images against a different AVB key | The engine would refuse them. | These Android images are for another version of the app. Update the app and try again. |
| Give the same chunk two compressed sizes and sign again | The same chunk has different sizes. | This image package is invalid or unsupported. |

With the macOS test stand-ins, final verification refused a Developer ID app without `--newest-release` or without the download record. Packaging refused a different host and an extra trusted key. Both mismatches printed the actual URL and every key digest.

Swift Crypto rejected a public key with extra bytes inside its base64 (`CryptoKitASN1Error`). Packaging wrote the clean OpenSSL public key. Verification refused the malformed key when inserted directly into the plist. The Mac workflow also tests the bundled and malformed keys with CryptoKit.

The [engine checks](../../Android/Image/release/engine.py) also refused the raw images with the other key (`vbmeta: key: another key signed it`). No Android instance was started.

</details>

## If a key is lost or exposed

Stop signing. Restore a lost key from a trusted backup. If someone else may have a copy, treat signatures from it as suspect even after restoring it.

| Key | What users see and what you can change |
| --- | --- |
| Android | Losing the key stops new releases for existing instances. Old instances still work with the old app and images. A different boot key blocks startup and cannot unlock their data. The app takes one AVB key. Before publishing, [decide whether to keep the old app available or build support for separate old instances](README.md#if-the-android-key-changes). A second key would still require fresh instances for new images. Changing individual APK or APEX signers can also prevent updates. |
| Download | An unknown signature stops the download. Ship an app with both public PEMs before switching signers. [The verifier](../../Runtime/ImageStore/Manifest.swift) accepts either. When you remove a key, the app can no longer verify installation records it signed. It skips the installed-sequence comparison, leaving only the two minimums to prevent downgrades. Review the minimum sequence before removing a key. For exposure, remove the compromised key promptly and tell users to update the app. |
| Sparkle | No automatic updates today. The planned app has one update key. A different signature can block the feed. [Sparkle rotation](https://sparkle-project.org/documentation/#rotating-signing-keys) lets you change either the update key or the Apple identity in one release. Keep the other unchanged. With our settings, changing the update key needs a Developer ID signed, notarised and stapled disk image. Signed feed recovery can be delayed. Offer a verified manual download. |
| Apple | Request another Developer ID Application certificate under the same team. The app has no list of pinned Apple certificates. Losing the private key alone leaves existing copies signed. For exposure, contact Apple about revocation immediately. Revocation can stop already installed apps launching. Supply a newly signed and notarised build. |

## Decisions before release

- **Android hardware signing.** The Android tools read unencrypted files on Linux and have no hardware key option. Decide whether to use an isolated signer with encrypted storage or fund a hardware signing integration before making the keys.
- **Android data migration.** KeyMint binds existing data to one boot key, so trusting another key cannot unlock it. Decide whether to keep the old app available for those instances or support separate old and new instances in one app.
- **Mac updates.** Sparkle needs a launcher split and an update and rotation test on signed Macs. Decide whether to ship manual downloads first or wait for those tests.
