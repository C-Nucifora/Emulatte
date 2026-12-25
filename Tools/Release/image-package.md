# Android image package, format 1

The Android image is a separate download of about 1.3 GB. A package is a folder of static files that [image-package.py](image-package.py) builds and checks. The app's downloader can be written from this page.

```text
manifest.json
manifest.json.sig
chunks/<sha256 of the file>.xz
```

## Make and check one

Python 3.9 or later does everything except the signature, which uses `openssl`. The `/usr/bin/openssl` in macOS works, and so does Homebrew's OpenSSL 4.

```sh
Tools/Release/image-package.py keygen --private image-key.pem --public image-key.pub.pem
Tools/Release/image-package.py build player-images package --key image-key.pem \
    --avb-key player-images.avbpubkey --version 2026.12.1 --sequence 1
Tools/Release/image-package.py verify package --public-key image-key.pub.pem --extract unpacked
```

Run [the image verifier](../../Android/Image/verify-images.md) on the folder first. This tool proves who packed the files and that they arrived whole, not that they boot.

Run `build` where the images were signed, not on the Mac that packages the app. Keep the private key off the web host and out of the repository. It is an ECDSA P-256 key, unrelated to the Developer ID and Sparkle keys. To encrypt it, run `openssl ec -aes256 -in image-key.pem -out encrypted.pem` and pass `--passphrase-file` when building.

## Manifest

UTF-8 JSON without a byte order mark, at most 16 MiB. An object must not repeat a field name, at any level, whether or not you know the field. Compare names after decoding escapes, so `s\u0065quence` is `sequence`. JSON parsers disagree on which of two equal names counts, so two readers could see different values under one signature.

| Field | Meaning |
| --- | --- |
| `format` | `1`. Refuse any other. |
| `kind` | `emulatte-android-image`. |
| `version` | Name of this image build, for display. 1 to 64 printable characters. |
| `sequence` | Whole number from 1 to 2^53 that goes up with each release. |
| `architecture` | `arm64`. |
| `minimumAppVersion` | Oldest app that may use these images, such as `0.1.0`. |
| `identity` | Identity of the image set, below. |
| `avbKeySha256` | Optional. SHA-256 of the Android public key that signed the images. See [below](#android-key). |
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

## Android key

Two keys are at work. The package key above says who published the download. The Android key signs the images themselves, and the release engine starts nothing else. Its public half is in the app as `Contents/Resources/Emulatte.avbpubkey`.

`avbKeySha256` is the SHA-256 of that file, as 64 lower-case hex digits. The engine logs the same digest at each start. An app compares it with its own key before it fetches a chunk.

| App | `avbKeySha256` | Do |
| --- | --- | --- |
| Has an Android key | equal | Go on. |
| Has an Android key | different | Refuse. Say that the app and the images are from different releases, and to update Emulatte. |
| Has an Android key | missing | Refuse. The engine might not start the images. |
| Has none, a development build | any | Go on. The developer engine checks nothing. |

The field states a fact about the images. It grants nothing. Never take a key from it or from an image. The engine still checks every signature.

`build --avb-key FILE` writes the field, and stops if `vbmeta.img` names another key. It doesn't check the signatures. `release.py` did. `verify --avb-key FILE` makes the comparison above.

The field needs no new `format`. A reader from before it ignores it, and a package without it stays valid for readers that don't ask. No package had been published when it was added, so a release app can insist on it. **The app doesn't check it yet.** `Runtime/ImageStore` needs the digest of the bundled key and an error of its own for this.

## Downloader

1. Fetch `manifest.json` and `manifest.json.sig` over HTTPS from the address built into the app. Stop reading at 16 MiB and 1 KiB.
2. Check the signature before parsing. If it fails, fetch both once more, since a release may have replaced one of them, then give up.
3. Check every rule on this page before using a field. Take file names only from your own list. A chunk's path is made from 64 hex digits and nothing else. `compressedSize` is at most `size + size / 64 + 4096`.
4. Refuse if `minimumAppVersion` is newer than the app, and say that an app update is needed. Compare `avbKeySha256` with the app's [Android key](#android-key). Compare `sequence` with the installed one, as [below](#old-packages).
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

**What this doesn't stop.** A server can go on offering the installed version and hide a newer one. A Mac with no images yet has no record, so it accepts any validly signed package. The format has no expiry date, because a date nobody renews would stop downloads for everyone.

**Plan.** Two later changes close these gaps, and neither changes this format. First, the app ships with a minimum image `sequence`, raised in each app release. It refuses a package below it, so a server can't give a new install an image older than the app expects. The minimum always wins, also over a user who asks for an older image, because an app release raises it on purpose. Later, the signed [update feed](updates.md) also carries the newest image `sequence`. The app can then tell when an image server offers less than that. The feed has its own key and its own host, or a server that hides one could hide both.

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
| Image | 1 TiB each | Rejects nonsense sizes. |
| Fresh downloads of a bad chunk | 1 | A second failure means the server's copy is bad, so trying again won't help. Resuming after a dropped connection doesn't count. |
| Decoder memory | 128 MiB, in this tool only | Enough for the xz preset used here. Apple's decoder has no such setting. |
