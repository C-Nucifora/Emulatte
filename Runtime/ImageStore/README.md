# Install Android images

The app uses ImageStore for first-run setup and updates on the Android Runtime
page. `PlayerCore` depends on it. [ImageSource](../../Shared/PlayerCore/ImageSource.swift)
creates the store in the app's support folder, with the app version and the
address and public keys from Info.plist. A development build can take a test
address and key from its environment, which get a store of their own.
[ImageSourceModel](../../Shared/PlayerCore/ImageSourceModel.swift) runs the steps
and explains each error.

Any other caller passes a dedicated private folder on the destination volume, the
app version and the public keys shipped with the app. Never download the keys
with the package. `androidKey` is the SHA-256 of the Android public key in the
app. A release signed for another one throws `otherAndroidKey` before any chunk.
Pass nil only in a development build without a key. `minimumSequence` and
`minimumRollbackIndex` are the oldest release the app takes. They also hold with
`allowDowngrade`. Both have to come from the signed app, because any program can
edit or delete the record here.

```swift
import CryptoKit
import ImageStore

let key = try P256.Signing.PublicKey(pemRepresentation: bundledPEM)
let store = ImageStore(
  root: folder, keys: [key], appVersion: appVersion, androidKey: digest,
  minimumSequence: sequence, minimumRollbackIndex: index)
let (events, sink) = AsyncStream.makeStream(
  of: ImageProgress.self, bufferingPolicy: .bufferingNewest(1))
let install = Task { try await store.install(from: packageURL, progress: sink) }
for await event in events { show(event.step, event.bytesDone, event.bytesTotal) }
let release = try await install.value
let source = store.images
```

Use the HTTPS package folder as `packageURL`. Call `install.cancel()` to stop.
The stream finishes on success or failure. Counts apply to the current step.
A restart can move download progress back. The sample keeps the latest update
so a slow display does not queue every write. Show `ImageStoreError.localizedDescription`.
The space error includes required and available bytes. It comes from an estimate
before the download. A write can still find the disk full, which throws `diskFull`.
If the free space can't be read, the install stops with `freeSpaceUnknown`.

`try store.installed()` returns the installed release or nil before the first
install. It checks the stored manifest against the pinned keys each time. A
damaged or edited record, or one signed by a key the app no longer has, throws
`untrustedRecord`. Installing repairs it and keeps the image files that still
match. Until then the client has no installed sequence to compare with. The app
treats such a record as missing. An existing instance starts from its own disks.
A signed manifest can still offer an update or identify a pending release.
An instance that has yet to start may need another download. The minimum sequence
and rollback index in the signed app still apply.

An older app can still identify an installed release. Before a first start,
`installed(verifyingSystemImages: true)` checks the signed `minimumAppVersion`
and throws `updateRequired` if the app is too old. It then checks the size and
hash of all eight system images against the record. A missing or changed file
requires another download. The engine creates its own data disks. The package's
`userdata.img` is not one of the eight.

The engine copies the system images from the store and saves the release's
`identity` as its label. A folder the user chose has no signed identity and gets
no label. For an update, `withInstalledImages(for:)` locks the store, checks
that the package still matches the selected release, verifies its system images
and keeps the folder in place while the engine copies them. The store keeps one
package. Going back uses the old images in the instance, even after the package
has changed. See [Instances and updates in the app](../../Docs/Instances.md).

`try await store.release(at: packageURL)` checks the signed manifest, app
version and installed sequence without fetching chunks. Installation repeats
the checks under the folder lock. Both calls refuse a lower sequence unless
the caller passes `allowDowngrade: true`. The display version has no effect
on this decision. Consent covers one release, so pass the one the user saw.

```swift
let offer = try await store.release(at: packageURL, allowDowngrade: true)
// Show offer.version and ask.
try await store.install(from: packageURL, expecting: offer, allowDowngrade: true)
```

Without `expecting`, a server could swap in any older signed release after the
user agreed. A different release throws `releaseChanged`. The sequence runs from 1 to 2^53.
For the same sequence, the image identity must match the installed set.
Even an explicit downgrade cannot replace a sequence with different images.

Compare the identity with the active instance to skip an update. Call
`install` to record a newer sequence even when the image files are unchanged.

The app calls `preview(at:)` to check the same signed manifest and estimate the
download. On APFS it compares the two signed records and checks the saved files’
type, size and link count. It neither reads image contents nor creates the store.
The app shows the full download size for repairs. The installer verifies each
clone before it skips a download and can reuse completed or partial downloads
that the preview did not count.

## Update or new instance

```swift
switch offer.replacement(of: running, engineUpdatesInPlace: supported) {
case .same: break
case .inPlace: break  // Keep the data and replace the images.
case .newInstance(let reason): break  // Say why Android would start empty.
}
```

`running` is the release that the instance was made with or last updated to. It
can be older than `installed()`. The app checks the
[replacement rules](../../Tools/Release/image-package.md#updates-in-place)
when it [decides whether to offer an update](../../Shared/PlayerCore/UpdateDecision.swift).
It also checks the instance state, boot key, Android version and whether the
volume can clone files. It cannot update a developer instance or one whose
release it cannot identify.

## Files and recovery

- `Images/` holds the nine images and `installed.json`. The record holds
  the signed manifest and its signature as they arrived, up to 24 MiB.
- `Chunks/<sha256>.xz.part` holds a partial download. A verified file loses
  the `.part` suffix. The next install checks completed files and resumes
  partial files. If the server ignores a range request, the installer writes
  from the start as bytes arrive. A second disconnect leaves the previous
  length intact unless the new transfer got farther. The installer checks
  the size and hash of the whole chunk before using it. It removes a link,
  empty folder or pipe found under one of these names.
- `Staging/` holds the next set. A folder lock allows one writer. The installer
  flushes and verifies every image, flushes the record and directory, then
  renames the directory or swaps it with `Images/` in one operation. Use a
  volume that supports atomic swaps and sparse files, such as APFS. Cancellation
  stops at the rename. Before that, cancellation or failure removes the staged
  images and keeps the chunks for a retry. After a swap the old set occupies
  `Staging/`. The next install clears staged images left by a crash.
  Success removes the cache and old set when possible.

The installer holds the folders open and writes relative to them. If a folder
moves during a download, put the original folder back before retrying. The
installer checks the destination again before publishing. It refuses to clear
unrelated files or nonempty subfolders on a retry. Move those items out of
the installation folder first. Finder metadata can stay.

If the rename fails, the current set stays in place. If the rename succeeds
but flushing the parent folder fails, `publicationUnconfirmed` means the new
set is visible and may not survive a power loss. Check the volume and retry.

When a whole image stays the same, the installer checks the hash of an
independent clone in staging. Each file keeps a single name, as the engine
requires, even if a crash leaves both folders in place. The installer rebuilds
missing, unreadable or damaged images and files with another hard link.

On APFS an update can also reuse parts of an image. The installer clones the
old image into staging and checks its entire hash against the old signed
manifest. It keeps chunks with matching sizes, offsets and compressed hashes
in both signed manifests, downloads the rest and checks the complete new
image before publishing. Writes to the clone leave the installed image intact.
If cloning fails, the old hash differs, or a new hole would leave old data in
place, the installer rebuilds that image from the package.

The preview estimates space for a fresh install. The installer checks again
after cloning. Both count disk blocks for compressed chunks, the image data
that needs writing and the signed record. The installer credits saved chunks
and partial files. Neither estimate includes filesystem metadata.

## Transfer and decoding

Requests run in order. For a chunk, a timeout, a lost or refused connection,
being offline, a failed name lookup, a failed TLS handshake, a 408, a 429 or a
5xx answer gets up to five retries after 1, 2, 4, 8 and 16 seconds. Other
download failures get two retries after 1 and 2 seconds, and so does every
download failure for the manifest or its signature. A file over its limit is not
tried again. A signature mismatch fetches both files once more.
If a cached or downloaded chunk fails its size, hash, range or xz check,
the installer discards both copies and downloads the chunk from the start.
It stops if the replacement fails any of those checks. Each distinct chunk
gets one replacement per install. The default adapter keeps no cookies, logins
or cached responses. It uses URLSession's timeouts, 60 seconds without data
and 7 days per request. Supply an ImageSession with your own session to change them.

The [format](../../Tools/Release/image-package.md) uses xz with LZMA2.
The maker uses preset 6, an 8 MiB dictionary and CRC64. Compression has no
memory limit parameter. Before decoding, the reader checks each block's
dictionary. The largest size below the 128 MiB decoder budget is 96 MiB.
The next size alone fills the budget. Verification and decoding read up to
64 KiB at a time. Each read drains its own autorelease pool so Foundation
can release the buffer before the next read. Keeping those buffers until the
worker returned once cost [over 16 GiB during an update](../../Docs/FirstRun.md#install-and-update-from-signed-packages).
The reader checks stream end, input consumption, output length and the
final file hashes.
