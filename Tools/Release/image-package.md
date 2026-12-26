# Android image package, format 1

The Android image is a separate download of about 1.3 GB. A package is a folder of static files that [image-package.py](image-package.py) builds and checks. The app's downloader, `Runtime/ImageStore`, follows this page. `Shared/PlayerCore/ImageSource.swift` connects it to the app.

```text
manifest.json
manifest.json.sig
chunks/<sha256 of the file>.xz
```

## Make and check one

Python 3.9 or later does everything except the signature, which uses `openssl`. Use OpenSSL with EC key generation and AES-256-CBC. Set `pass` to a private file containing a [random passphrase](keys.md#android-and-its-download) of at least 20 characters and at most 1,022 UTF-8 bytes. Use one line without a byte order mark, an optional Unix newline and OpenSSL 3 for encrypted key generation. Keep it apart from the key. Set `keys` to your private directory outside the checkout. Skip `keygen` if you already made the keys.

```sh
Tools/Release/image-package.py keygen --private "$keys/image-key.pem" --public "$keys/image-key.pub.pem" --passphrase-file "$pass"
Tools/Release/image-package.py build player-images package --key "$keys/image-key.pem" --passphrase-file "$pass" \
    --facts player-images.facts.json --avb-key player-images.avbpubkey \
    --version 2026.12.1 --sequence 1 --replaces-from 1
Tools/Release/image-package.py verify package --public-key "$keys/image-key.pub.pem" --avb-key player-images.avbpubkey --extract unpacked
```

Run [the image verifier](../../Android/Image/verify-images.md) on the folder first. This tool proves who packed the files and that they arrived whole, not that they boot.

Run `build` where the images were signed, not on the Mac that packages the app. Keep the private key off the web host and out of the repository. It is an ECDSA P-256 key, unrelated to the Developer ID and Sparkle keys. With `--passphrase-file`, OpenSSL encrypts the private key before writing it. Omitting the option creates an unencrypted key.

During rotation, repeat `--public-key` on `verify` and `package.sh`. Every file must contain one valid P-256 public key. One matching signature suffices. Use keys from your own records, never from the download.

## Manifest

UTF-8 JSON without a byte order mark, at most 16 MiB. An object must not repeat a field name, at any level, whether or not you know the field. Compare names after decoding escapes, so `s\u0065quence` is `sequence`. JSON parsers disagree on which of two equal names counts, so two readers could see different values under one signature.

| Field | Meaning |
| --- | --- |
| `format` | `1`. Refuse any other. |
| `kind` | `emulatte-android-image`. |
| `version` | Name of this image build, for display. 1 to 64 printable characters. |
| `sequence` | Whole number from 1 to 2^53 that goes up with each release. |
| `minimumReplaceableSequence` | Lowest installed `sequence` that this release can [replace in place](#updates-in-place). |
| `android` | What is in the images. See [Android facts](#android-facts). |
| `architecture` | `arm64`. |
| `minimumAppVersion` | Oldest app that may use these images, such as `0.1.0`. |
| `identity` | Identity of the image set, below. |
| `compression` | `xz`. |
| `chunkSize` | Raw bytes per chunk, at most 268435456. The default is 67108864. |
| `files` | The nine images, each with `name`, `size`, `sha256` and `chunks`. |

A file has `ceil(size / chunkSize)` chunks in order. Each covers `chunkSize` bytes, except that the last has what remains. A chunk is one of

```json
{ "size": 67108864, "zero": true }
{ "size": 67108864, "compressedSize": 1234, "compressedSha256": "<64 hex digits>" }
```

A zero chunk has no file. Any other is `chunks/<compressedSha256>.xz`, a complete xz stream of exactly `size` bytes. Equal chunks share one file, and an image release reuses the files of chunks that didn't change.

Ignore fields you don't know. A change that an old reader must not ignore gets a new `format`.

`identity` is the SHA-256 of the text `name`, a NUL byte, the file's `sha256` and a newline, for each file in name order. It is the digest `InstanceStore` records, so the app can tell that it already has an instance for these images.

The names must be exactly `boot.img`, `init_boot.img`, `super.img`, `userdata.img`, `vbmeta.img`, `vbmeta_system.img`, `vbmeta_system_dlkm.img`, `vbmeta_vendor_dlkm.img` and `vendor_boot.img`.

## Signature

`manifest.json.sig` is a DER encoded ECDSA signature over the exact bytes of `manifest.json`, with SHA-256. In CryptoKit

```swift
let key = try P256.Signing.PublicKey(pemRepresentation: embeddedPEM)
let signature = try P256.Signing.ECDSASignature(derRepresentation: signatureBytes)
guard key.isValidSignature(signature, for: manifestBytes) else { throw Failure.badSignature }
```

Embed the public key in the app. Accept a list, so a new key can be shipped in an app update before the old one is retired.

## Android facts

`android` says what is in the images, so the app can decide before it downloads 2 GB and before it touches an instance. The engine and Android still check everything themselves.

```json
"android": {
  "avbKeySha256": "<64 hex digits>",
  "fingerprint": "emulatte/aosp_player_cf_arm64/player_arm64:17/<id>/<build>:user/release-keys",
  "rollbackIndex": 1796428801,
  "securityPatch": { "system": "2026-12-05", "vendor": "2026-12-05", "boot": "2026-12-05" }
}
```

| Field | Form | Where the value comes from | What the app does with it |
| --- | --- | --- | --- |
| `avbKeySha256` | 64 lower-case hex digits | SHA-256 of the Android public key file, as `avbtool extract_public_key` writes it | Refuses the package if its own key has another digest |
| `fingerprint` | `brand/product/device:release/id/incremental:type/tags`, ASCII without spaces, at most 255 characters | `ro.build.fingerprint`, as Android reports it | Refuses to update in place if other images carry the same one, because Android then wouldn't notice the upgrade |
| `rollbackIndex` | Whole number from 1 to 2^53 | The index that every vbmeta in the release carries | Refuses to update in place to a lower one, because the engine would stop with exit code 78 |
| `securityPatch.system` | `YYYY-MM-DD` | `ro.build.version.security_patch` | Refuses to update in place if any of the three is lower, because KeyMint ties its keys to them |
| `securityPatch.vendor` | `YYYY-MM-DD` | `ro.vendor.build.security_patch` | The same |
| `securityPatch.boot` | `YYYY-MM-DD` | The `com.android.build.boot.security_patch` property in the vbmeta of `boot.img` | The same |

All are required. Dates compare as text.

The package key identifies the publisher of the download. The Android key signs the images. The release engine [verifies them](README.md#what-the-engine-checks-today) against the public key in `Contents/Resources/Emulatte.avbpubkey` before starting Android. Never take a key from a package or an image. A development build has no bundled key and skips that comparison.

### The facts file

The release image flow writes one file beside the image folder, `player-<build>.facts.json`. `build --facts` reads it.

```json
{ "kind": "emulatte-image-facts", "format": 1, "identity": "<64 hex digits>", "android": { } }
```

`android` is the object above, and goes into the manifest unchanged. `identity` is the [identity](#manifest) of the nine images, so the file can't be used with others. The JSON rules are those of the manifest, and the file is at most 64 KiB. `compare.py` may add fields of its own beside `android`, which `build` ignores. It refuses an unknown field inside `android`, which would otherwise get lost.

`build` checks what it can read without unpacking `super.img`. The identity must match, `vbmeta.img` must name the same Android key, and the four vbmeta images must carry the rollback index. It takes the fingerprint and the patch levels from the file.

## Updates in place

An update replaces the system images under an existing instance and keeps the person's apps and data. The app offers one only if all of these hold.

1. `sequence` and `rollbackIndex` are not below the [minimums](#old-packages) in the app. This comes before everything else.
2. `avbKeySha256` is the digest of the app's own key, and of the release that the instance runs.
3. `sequence` is higher than that of the release the instance runs.
4. That release's `sequence` is not below `minimumReplaceableSequence`.
5. The [facts](#android-facts) don't contradict it. The rollback index and the patch levels are not lower, and the fingerprint is another one.
6. `avo-vmm --features` lists `updates-in-place`.

The app also needs a confirmed instance with a known release and verified boot. It rejects a lower Android version when it can compare both versions. The volume must support file cloning. Finish a pending update or go back before starting another.

"The release the instance runs" is not always the newest one the app downloaded. So the app keeps the `sequence` and the facts of that release with each instance.

If a condition fails, say why. Some releases can start a new instance with empty data. The old instance stays. A release below either minimum or signed for another app key cannot start a new instance either.

| Failed | Tell the user |
| --- | --- |
| 1 | The release is too old for this app. There is no new instance either. |
| 2, the app's key | The images are for another version of the app. There is no new instance either. |
| 2, the instance's key | Another key signed this release. **A package for another key is never an update.** It can only be a fresh install on new data. |
| 3 | The instance is up to date. |
| 4 | This release can't take over the data. Updating means starting with an empty Android. |
| 5 | The release contradicts itself. Wait for a newer one. |
| 6 | Update the app first. |

`minimumReplaceableSequence` is a whole number from 1 to the package's own `sequence`. Its own `sequence` means that it replaces nothing in place. A release that breaks the chain on purpose, with a new key or a lower patch level, says so that way. Pass it as `--replaces-from`. There is no default, because a wrong value costs people their data. `compare.py OLD NEW` checks whether one release may replace another. Run it for every published release from that number on.

`ImageRelease.replacement(of:engineUpdatesInPlace:)` in `Runtime/ImageStore` applies 2 to 6, and `ImageStore` applies 1 and the first half of 2. The app calls it before any download, with the key, the patch levels and the rollback index that the engine reports for the instance. It keeps each instance's `sequence` and fingerprint in the instance's own record. [Instances and updates in the app](../../Docs/Instances.md) lists every outcome. The engine's feature word is `updates-in-place`.

An engine that lists `updates-in-place` has `update`, `update --revert` and `update-confirm`. It refuses another key, a lower rollback index and a lower Android version or patch level itself. It doesn't know `sequence` and doesn't compare fingerprints, so conditions 1, 3 and 4 and that part of 5 are up to the app. A pending update can go back only if `--avb-min-rollback` is not above the `rollbackIndex` of the release from before. [The release guide](../../Android/Image/release/README.md#with-the-engines-update-commands) has the steps.

## Downloader

1. Fetch `manifest.json` and `manifest.json.sig` over HTTPS from the address built into the app. Stop reading at 16 MiB and 1 KiB.
2. Check the signature before parsing. If it fails, fetch both once more, since a release may have replaced one of them, then give up.
3. Check every rule on this page before using a field. Take file names only from your own list. A chunk's path is made from 64 hex digits and nothing else. `compressedSize` is at most `size + size / 64 + 4096`.
4. Refuse if `minimumAppVersion` is newer than the app, and say that an app update is needed. Refuse if `android.avbKeySha256` is not the digest of the app's [Android key](#android-facts). Compare `sequence` with the installed one, as [below](#old-packages).
5. If an instance already has this `identity`, there is nothing to download.
6. Check free space for the chunks and the unpacked images.
7. For each distinct chunk, skip it if a finished file has the right size and hash. Otherwise download to a `.part` file, continuing with a `Range` request if the server answers 206 and starting over if not. Check the size and hash of the whole file, not only the new part, then rename it. A dropped connection costs at most one chunk. If the `.part` file is already `compressedSize` bytes long, check it without another request. If it is longer or the hash is wrong, delete it and download the whole chunk once more. If the fresh copy fails too, stop with an error that names the chunk.
8. Write each image into a new folder, putting chunk `i` at `i × chunkSize`. Seek past zero chunks so they take no space. Set the final length, flush the file with `F_FULLFSYNC`, then read it back and check its `sha256`.
9. Flush the folder and rename it into place only when all nine match, then make it the app's image folder. Save its `sequence` for step 4, also when step 5 found nothing to download. Delete the chunks.

Apple's Compression framework reads the chunks with `COMPRESSION_LZMA`. Give `compression_decode_buffer` room for `size + 1` bytes and require it to return `size`, because it stops silently when the output is full. A chunk with the right hash that doesn't unpack gets the same single fresh download, then an error.

## Old packages

An old package keeps its valid signature. A server, or anyone who controls it, can offer one again. The `sequence` in the app's record of the installed images is what stops a rollback.

| `sequence` in the package | `identity` | Do |
| --- | --- | --- |
| Higher than installed | any | Install it. |
| Same as installed | same | Nothing. It is the installed package. |
| Same as installed | different | Refuse. Two releases can't share a number, so one of them is wrong. |
| Lower than installed | any | Refuse, unless the user asks for the older image. |

`verify --installed-sequence` refuses a lower number. It doesn't compare identities.

**What this doesn't stop.** A server can go on offering the installed version and hide a newer one. A Mac with no images yet has no record, so only the app's own minimum stops an old package there. The format has no expiry date, because a date nobody renews would stop downloads for everyone.

The app carries two limits of its own, a minimum image `sequence` and a minimum `rollbackIndex`. It refuses a package below either one, also from a user who asks for an older image. They are in the app's signed `Info.plist`, because any program of the same Mac user can edit or delete the record of the installed images. `verify --minimum-sequence` and `--minimum-rollback-index` make the same checks. [The release guide](README.md#the-oldest-android-a-release-takes) says which numbers go in.

**Plan.** Later, the signed [update feed](updates.md) also carries the newest image `sequence`. The app can then tell when an image server offers less than that. The feed has its own key and its own host, or a server that hides one could hide both.

To add an expiry date later, put an optional `expires` field in the manifest, with a UTC time such as `2027-06-30T00:00:00Z`. It is covered by the signature. Readers written before then ignore it and keep working, so `format` stays `1`. Newer readers refuse a package whose time has passed. Re-sign the current manifest with a later time before it runs out. The chunks don't change. If old readers must obey the date too, raise `format` instead, which stops them from reading the package at all.

## Hosting

Chunk files never change under a given name, so they can be cached for good. Upload new chunks first, then `manifest.json` and its signature. Keep old chunks while any published manifest names them. A host that needs one flat list of files, such as GitHub release assets, doesn't fit the `chunks/` folder.

## Limits

| Limit | Value | Why |
| --- | --- | --- |
| Chunk size | 64 MiB by default, `--chunk-mib` up to 256 | How much one dropped connection costs, and memory per chunk. Nothing limits the number of chunks except the manifest's size. |
| Compressors at once | Every CPU, `--jobs` to change | Each holds one chunk and about 100 MiB of compressor state. |
| Manifest | 16 MiB | Read into memory before the signature is checked. |
| Signature | 1 KiB | The same. |
| Facts file | 64 KiB | A real one is under 1 KiB. |
| Fingerprint | 255 characters | Rejects nonsense. |
| Rollback index | 1 to 2^53 | Exact in every JSON reader. |
| Image | 1 TiB each | Rejects nonsense sizes. |
| Fresh downloads of a bad chunk | 1 | A second failure means the server's copy is bad, so trying again won't help. Resuming after a dropped connection doesn't count. |
| Decoder memory | 128 MiB, in this tool only | Enough for the xz preset used here. Apple's decoder has no such setting. |
