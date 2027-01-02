import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
import TestSupport

@testable import ImageStore

// One test at a time, so no test spends its own time queued behind its neighbours. The limit is
// for each test. A healthy hosted run took 55 s for a whole suite, so 3 minutes leaves load room
// and still ends a wait that would never return.
@Suite("Signed image packages", .serialized, .timeLimit(.minutes(3)))
struct InstallTests {
  @Test func defaultPackagesKeepKeysFilesAndRequestsSeparate() async throws {
    let first = try Fixture()
    let second = try Fixture()
    var original = try first.make()
    let copy = try second.make()
    let release = try await first.store(original).release(at: base)
    #expect(await copy.requests.all.isEmpty)
    #expect(try await second.store(copy).release(at: base) == release)
    await #expect(throws: ImageStoreError.badSignature) {
      try await first.store(copy).release(at: base)
    }

    let chunk = original.firstChunk
    let packed = try #require(original.files[chunk])
    original.files[chunk]!.append(0)
    #expect(copy.files[chunk] == packed)
    for path in ["source-1/boot.img", "source-1.facts.json", "package-1/chunks/\(chunk)"] {
      let file = first.root.appending(path: path)
      let bytes = try Data(contentsOf: file)
      try Data().write(to: file)
      #expect(try Data(contentsOf: second.root.appending(path: path)) == bytes)
    }
  }

  @Test func roundTrip() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let store = fixture.store(server)
    let (stream, continuation) = AsyncStream.makeStream(of: ImageProgress.self)
    let release = try await store.install(from: base, progress: continuation)
    #expect(try store.installed() == release)
    try fixture.check(store, sequence: 1)
    var last: ImageProgress?
    for await event in stream {
      #expect((0...event.bytesTotal).contains(event.bytesDone))
      last = event
    }
    #expect(last?.step == .complete)
    let chunks = await server.requests.chunks
    #expect(chunks.count == server.files.count - 2)
    let zero = store.images.appending(path: "userdata.img")
    let values = try zero.resourceValues(forKeys: [.fileAllocatedSizeKey])
    let allocated = try #require(values.fileAllocatedSize)
    #expect(allocated < 2 << 20)
    let again = try fixture.canCloneImages() ? 0 : chunks.count
    _ = try await store.install(from: base)
    #expect(await server.requests.chunks.count == chunks.count + again)
    for name in ["Chunks", "Staging"] {
      #expect(!FileManager.default.fileExists(atPath: fixture.storeRoot.appending(path: name).path))
    }
  }

  @Test func reinstallReusesIntactImagesWhenCloningWorks() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let store = fixture.store(server)
    _ = try await store.install(from: base)
    let requests = await server.requests.chunks.count
    let repair = try fixture.canCloneImages() ? 2 : requests
    let boot = store.images.appending(path: "boot.img")
    try Data(count: Data(contentsOf: boot).count).write(to: boot)
    try FileManager.default.removeItem(at: store.images.appending(path: "init_boot.img"))
    _ = try await store.install(from: base)
    #expect(await server.requests.chunks.count == requests + repair)
    try fixture.check(store, sequence: 1)
  }

  @Test func sequenceAdvancesWhenAllImagesAreUnchanged() async throws {
    let fixture = try Fixture()
    let original = try fixture.make()
    let first = try await fixture.store(original).install(from: base)
    let latest = try fixture.renumber(original, to: 1 << 53)
    let downloads = try fixture.canCloneImages() ? 0 : latest.files.count - 2
    let update = try await fixture.store(latest).install(from: base)
    #expect(update.identity == first.identity)
    #expect(update.version == first.version)
    #expect(update.sequence == 1 << 53)
    #expect(await latest.requests.chunks.count == downloads)

    let reopened = fixture.store(original)
    #expect(try reopened.installed() == update)
    await #expect(throws: ImageStoreError.downgrade) { try await reopened.release(at: base) }
    await #expect(throws: ImageStoreError.downgrade) { try await reopened.install(from: base) }
    #expect(try await reopened.release(at: base, allowDowngrade: true) == first)
    #expect(try reopened.installed() == update)
    #expect(try await reopened.install(from: base, allowDowngrade: true) == first)
    #expect(try reopened.installed() == first)
  }

  @Test func downgradeInstallsOnlyTheReleaseTheUserSaw() async throws {
    let fixture = try Fixture()
    let oldest = try fixture.make()
    let middle = try fixture.renumber(oldest, to: 2)
    _ = try await fixture.store(try fixture.make(3)).install(from: base)
    let offer = try await fixture.store(middle).release(at: base, allowDowngrade: true)

    let swapped = fixture.store(oldest)
    await #expect(throws: ImageStoreError.releaseChanged) {
      try await swapped.install(from: base, expecting: offer, allowDowngrade: true)
    }
    #expect(await oldest.requests.chunks.isEmpty)
    try fixture.check(swapped, sequence: 3)
    let store = fixture.store(middle)
    await #expect(throws: ImageStoreError.downgrade) {
      try await store.install(from: base, expecting: offer)
    }
    #expect(try await store.install(from: base, expecting: offer, allowDowngrade: true) == offer)
  }

  @Test func sameSequenceCannotDescribeDifferentImages() async throws {
    let fixture = try Fixture()
    let original = fixture.store(try fixture.make())
    _ = try await original.install(from: base)
    let changed = try fixture.renumber(fixture.make(2), to: 1)
    let store = fixture.store(changed)
    for allowDowngrade in [false, true] {
      await #expect(throws: ImageStoreError.sequenceConflict(1)) {
        try await store.release(at: base, allowDowngrade: allowDowngrade)
      }
      await #expect(throws: ImageStoreError.sequenceConflict(1)) {
        try await store.install(from: base, allowDowngrade: allowDowngrade)
      }
    }
    #expect(await changed.requests.chunks.isEmpty)
    try fixture.check(store, sequence: 1)
  }

  @Test func badSignatureAndEditedManifest() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let other = ImageStore(
      root: fixture.storeRoot, keys: [P256.Signing.PrivateKey().publicKey], appVersion: "1.2",
      transport: server)
    await #expect(throws: ImageStoreError.badSignature) { try await other.install(from: base) }
    #expect(await server.requests.all.count == 4)
    server.files["manifest.json"]!.append(0xff)
    await #expect(throws: ImageStoreError.badSignature) {
      try await fixture.store(server).install(from: base)
    }
    #expect(await server.requests.all.count == 8)
    #expect(await server.requests.chunks.isEmpty)
  }

  @Test func signedImageMismatchLeavesTheOldSet() async throws {
    let fixture = try Fixture()
    let old = fixture.store(try fixture.make())
    _ = try await old.install(from: base)
    var server = try fixture.make(2)
    typealias Object = [String: Any]
    var json = try #require(
      try JSONSerialization.jsonObject(with: server.files["manifest.json"]!) as? Object)
    var files = try #require(json["files"] as? [Object])
    var chunks = try #require(files[0]["chunks"] as? [Object])
    chunks[0]["zero"] = true
    files[0]["chunks"] = chunks
    json["files"] = files
    let data = try JSONSerialization.data(withJSONObject: json)
    server.files["manifest.json"] = data
    server.files["manifest.json.sig"] = try fixture.signature(data)
    let store = fixture.store(server)
    await #expect(throws: ImageStoreError.imageMismatch("boot.img")) {
      try await store.install(from: base)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.storeRoot.appending(path: "Staging").path))
    try fixture.check(store, sequence: 1)
  }

  @Test func badHashAndShortBody() async throws {
    let fixture = try Fixture()
    let original = try fixture.make()
    for truncate in [false, true] {
      var server = original
      server.requests = Requests()
      server.truncate = truncate
      let name = original.firstChunk
      if !truncate { server.files[name]![0] ^= 1 }
      let store = fixture.store(server)
      await #expect(throws: ImageStoreError.damagedChunk) { try await store.install(from: base) }
      let calls = await server.requests.chunks
      #expect(calls.count == 2)
      #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "Range") == nil })
      let part = fixture.storeRoot.appending(path: "Chunks/" + name + ".part")
      #expect(!FileManager.default.fileExists(atPath: part.path))
      #expect(try store.installed() == nil)
    }
  }

  @Test func otherDownloadFailuresStillGetTwoRetries() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    server.disconnect = true
    let store = fixture.store(server)
    await #expect(throws: ImageStoreError.download) { try await store.install(from: base) }
    #expect(await server.requests.chunks.count == 3)
  }

  @Test func ignoredRangeAndDisconnectKeepTheSavedPrefix() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let name = server.firstChunk
    let part = fixture.storeRoot.appending(path: "Chunks/" + name + ".part")
    let prefix = try #require(server.files[name]).prefix(20)
    try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
    try prefix.write(to: part)

    server.ignoreRange = true
    server.disconnect = true
    let store = fixture.store(server)
    await #expect(throws: ImageStoreError.download) { try await store.install(from: base) }
    #expect(try Data(contentsOf: part) == prefix)

    server.ignoreRange = false
    server.disconnect = false
    server.requests = Requests()
    let reopened = fixture.store(server)
    _ = try await reopened.install(from: base)
    let first = await server.requests.chunks.first
    #expect(first?.url?.lastPathComponent == name)
    #expect(first?.value(forHTTPHeaderField: "Range") == "bytes=20-")
    try fixture.check(reopened, sequence: 1)
  }

  @Test(arguments: [5, 80, 128])
  func resumeReportsBytesOnDiskWhenRangeIsIgnored(saved: Int) async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let url = fixture.root.appending(path: "chunk.xz")
    let data = Data(0..<128)
    let chunk = Manifest.Chunk(size: 128, compressedSize: data.count, digest: SHA256.hash(data: data).hex)
    let part = url.appendingPathExtension("part")
    try data.prefix(saved).write(to: part)
    // The first retry writes ten bytes from the start. The others send only headers.
    let server = Server(files: ["chunk.xz": data], ignoreRange: true, interruptFirstDownload: true)
    let downloader = Downloader(base: base, transport: server, backoff: { _ in })
    var counts = [Int]()
    if saved == data.count {
      try await downloader.download(chunk, to: url) { counts.append($0) }
      #expect(await server.requests.chunks.isEmpty)
      #expect(try Data(contentsOf: url) == data)
    } else {
      await #expect(throws: ImageStoreError.download) {
        try await downloader.download(chunk, to: url) { counts.append($0) }
      }
      #expect(try Data(contentsOf: part) == data.prefix(max(saved, 10)))
    }
    #expect(counts.first == saved)
    #expect(counts == counts.sorted())
    #expect(counts.last == max(saved, 10))
  }

  @Test(arguments: [
    (408, 6), (429, 6), (500, 6), (503, 6), (599, 6),
    (302, 3), (403, 3), (404, 3), (410, 3),
  ])
  func onlyAnswersThatCanChangeGetSixTries(status: Int, tries: Int) async throws {
    try await check(Refusing(status: status), tries: tries)
  }

  @Test(arguments: [
    (URLError.Code.timedOut, 6), (.networkConnectionLost, 6), (.notConnectedToInternet, 6),
    (.cannotFindHost, 6), (.serverCertificateUntrusted, 3), (.unsupportedURL, 3),
  ])
  func onlyConnectionFailuresThatCanPassGetSixTries(code: URLError.Code, tries: Int) async throws {
    try await check(Refusing(code: code), tries: tries)
  }

  @Test(arguments: [
    Refusing(status: 503), Refusing(code: .notConnectedToInternet), Refusing(code: .timedOut),
    Refusing(status: 404),
  ])
  func theManifestKeepsThreeTries(server: Refusing) async throws {
    let waits = Mutex<[Duration]>([])
    let downloader = Downloader(base: base, transport: server) { wait in
      waits.withLock { $0.append(wait) }
    }
    await #expect(throws: ImageStoreError.download) {
      _ = try await downloader.manifest(keys: [], appVersion: "1.0.0")
    }
    #expect(await server.requests.all.count == 3)
    #expect(waits.withLock { $0 } == [.seconds(1), .seconds(2)])
  }

  /// The waits are recorded and not slept.
  private func check(_ server: Refusing, tries: Int) async throws {
    let waits = Mutex<[Duration]>([])
    let downloader = Downloader(base: base, transport: server) { wait in
      waits.withLock { $0.append(wait) }
    }
    let chunk = Manifest.Chunk(size: 1, compressedSize: 1, digest: String(repeating: "0", count: 64))
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    await #expect(throws: ImageStoreError.download) {
      try await downloader.download(chunk, to: fixture.root.appending(path: "chunk.xz")) { _ in }
    }
    #expect(await server.requests.all.count == tries)
    #expect(waits.withLock { $0 } == [1, 2, 4, 8, 16].prefix(tries - 1).map { .seconds($0) })
  }

  @Test func replacementAfterFailedResumeStartsFromZero() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let cache = fixture.storeRoot.appending(path: "Chunks")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let name = server.firstChunk
    try Data([0]).write(to: cache.appending(path: name + ".part"))
    let store = fixture.store(server)
    _ = try await store.install(from: base)
    let calls = await server.requests.chunks.filter { $0.url?.lastPathComponent == name }
    #expect(calls.map { $0.value(forHTTPHeaderField: "Range") } == ["bytes=1-", nil])
    try fixture.check(store, sequence: 1)
  }

  @Test(arguments: [false, true])
  func xzAndCacheChecksShareOneReplacement(damagedCache: Bool) async throws {
    let fixture = try Fixture()
    let storage = Storage(root: fixture.storeRoot)
    let fd = try storage.lock()
    defer { storage.unlock(fd) }
    let folders = try InstallFolders(storage, rootFD: fd)
    let incomplete = Data([0xfd, 0x37, 0x7a])
    let chunk = Manifest.Chunk(
      size: 1, compressedSize: incomplete.count, digest: SHA256.hash(data: incomplete).hex)
    let image = Manifest.Image(name: "boot.img", size: 1, digest: "", extents: [.data(chunk)])
    let url = storage.chunkURL(chunk)
    if damagedCache {
      try Data([0]).write(to: url)
      try Data([0]).write(to: url.appendingPathExtension("part"))
    }
    let server = Server(files: [url.lastPathComponent: incomplete])
    let downloader = Downloader(base: base, transport: server, backoff: { _ in })
    var replacements = ChunkReplacements()
    let missing = try folders.missing(for: [image], replacements: &replacements)
    #expect(missing == [chunk])
    try await folders.download(chunk, using: downloader, replacements: &replacements) { _ in }
    await #expect(throws: ImageStoreError.invalidXZ) {
      try await folders.assemble(image, downloader: downloader, replacements: &replacements) { _ in }
    }
    let calls = await server.requests.chunks
    #expect(calls.count == (damagedCache ? 1 : 2))
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "Range") == nil })
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  @Test(arguments: [true, false])
  func cancelAndResume(ignoreRange: Bool) async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let (started, signal) = AsyncStream.makeStream(of: Void.self)
    server.pause = signal
    let store = fixture.store(server)
    let task = Task {
      defer { signal.finish() }
      return try await store.install(from: base)
    }
    defer { task.cancel() }
    let result = try await bounded {
      try #require(await started.first { _ in true } != nil)
      task.cancel()
      return await task.result
    }
    #expect(throws: ImageStoreError.cancelled) { try result.get() }
    #expect(try store.installed() == nil)
    #expect(!FileManager.default.fileExists(atPath: fixture.storeRoot.appending(path: "Staging").path))
    server.pause = nil
    server.ignoreRange = ignoreRange
    let reopened = fixture.store(server)
    _ = try await reopened.install(from: base)
    let calls = await server.requests.chunks
    #expect(calls[1].value(forHTTPHeaderField: "Range") == "bytes=10-")
    try fixture.check(reopened, sequence: 1)
  }

  @Test func immediateRetryWithAnotherReferenceToTheLock() throws {
    let fixture = try Fixture()
    let storage = Storage(root: fixture.storeRoot)
    let first = try storage.lock()
    let duplicate = dup(first)
    storage.unlock(first)
    try #require(duplicate >= 0)
    defer { close(duplicate) }

    let second = try storage.lock()
    defer { storage.unlock(second) }
    #expect(throws: ImageStoreError.busy) {
      let unexpected = try storage.lock()
      storage.unlock(unexpected)
    }
  }

  enum CurrentEntry: CaseIterable { case absent, directory, file }

  @Test(arguments: CurrentEntry.allCases)
  func cancellingBeforeTheRenamePreservesTheCurrentEntry(_ entry: CurrentEntry) async throws {
    let fixture = try Fixture()
    let storage = Storage(root: fixture.storeRoot)
    let fd = try storage.lock()
    defer { storage.unlock(fd) }
    switch entry {
    case .absent: break
    case .directory:
      try FileManager.default.createDirectory(at: storage.current, withIntermediateDirectories: false)
      try Data([1]).write(to: storage.current.appending(path: "old"))
    case .file:
      try Data([1]).write(to: storage.current)
    }
    let folders = try InstallFolders(storage, rootFD: fd)
    try Data([2]).write(to: storage.stage.appending(path: "new"))

    // Cancel after assembly, at the point where an install publishes the staged images.
    let publication = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try folders.publish()
    }
    await #expect(throws: CancellationError.self) { try await publication.value }
    #expect(try Data(contentsOf: storage.stage.appending(path: "new")) == Data([2]))
    switch entry {
    case .absent:
      #expect(!FileManager.default.fileExists(atPath: storage.current.path))
    case .directory:
      #expect(try Data(contentsOf: storage.current.appending(path: "old")) == Data([1]))
    case .file:
      #expect(try Data(contentsOf: storage.current) == Data([1]))
    }
  }

  @Test func failedDirectorySyncReportsTheCompletedSwap() throws {
    let fixture = try Fixture()
    let storage = Storage(root: fixture.storeRoot)
    let fd = try storage.lock()
    defer { storage.unlock(fd) }
    try FileManager.default.createDirectory(at: storage.current, withIntermediateDirectories: false)
    try Data([1]).write(to: storage.current.appending(path: "boot.img"))
    let folders = try InstallFolders(storage, rootFD: fd)
    try Data([2]).write(to: storage.stage.appending(path: "boot.img"))
    #expect(throws: ImageStoreError.publicationUnconfirmed) {
      try folders.publish { _ in throw POSIXError(.EIO) }
    }
    #expect(try Data(contentsOf: storage.current.appending(path: "boot.img")) == Data([2]))
    #expect(try Data(contentsOf: storage.stage.appending(path: "boot.img")) == Data([1]))
  }

  @Test func crashRecoveryAndRollback() async throws {
    let fixture = try Fixture()
    let first = try fixture.make()
    let next = try fixture.make(2)
    for step in ImageStore.Checkpoint.allCases {
      let old = fixture.store(first)
      _ = try await old.install(from: base, allowDowngrade: true)
      var update = fixture.store(next)
      update.checkpoint = { if $0 == step { throw CancellationError() } }
      let interrupted = update
      await #expect(throws: ImageStoreError.cancelled) { try await interrupted.install(from: base) }
      let stage = fixture.storeRoot.appending(path: "Staging")
      #expect(FileManager.default.fileExists(atPath: stage.path) == (step == .published))
      let reopened = fixture.store(next)
      try fixture.check(reopened, sequence: step == .published ? 2 : 1)
      _ = try await reopened.install(from: base)
      try fixture.check(reopened, sequence: 2)
      await #expect(throws: ImageStoreError.downgrade) { try await old.install(from: base) }
    }
  }

  /// The space check passes, and then a write fails.
  @Test func aFullDiskDuringTheInstallHasItsOwnError() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let causes: [(any Error, ImageStoreError)] = [
      (CocoaError(.fileWriteOutOfSpace), .diskFull), (POSIXError(.ENOSPC), .diskFull),
      (POSIXError(.EDQUOT), .diskFull), (POSIXError(.EACCES), .storage),
    ]
    for (cause, expected) in causes {
      var store = fixture.store(server)
      store.checkpoint = { if $0 == .downloaded { throw cause } }
      await #expect(throws: expected) { try await store.install(from: base) }
      #expect(try store.installed() == nil)
    }
    _ = try await fixture.store(server).install(from: base)
    try fixture.check(fixture.store(server), sequence: 1)
  }

  @Test(arguments: [false, true])
  func aFullDiskDuringDownloadResumesAfterRelaunch(update: Bool) async throws {
    let fixture = try Fixture()
    let previous = update ? try await fixture.store(fixture.make()).install(from: base) : nil
    var server = try fixture.make(update ? 2 : 1)
    server.errorAfterPrefix = URLError(
      .cannotWriteToFile, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError])
    let interrupted = fixture.store(server)
    await #expect(throws: ImageStoreError.diskFull) { try await interrupted.install(from: base) }
    #expect(await server.requests.chunks.count == 1)
    #expect(!FileManager.default.fileExists(atPath: fixture.storeRoot.appending(path: "Staging").path))

    server.errorAfterPrefix = nil
    let reopened = fixture.store(server)
    #expect(try reopened.installed(verifyingSystemImages: true) == previous)
    _ = try await reopened.install(from: base)
    let resumed = try #require(await server.requests.chunks.dropFirst().first)
    #expect(resumed.url?.lastPathComponent == server.firstChunk)
    #expect(resumed.value(forHTTPHeaderField: "Range") == "bytes=10-")
    try fixture.check(reopened, sequence: update ? 2 : 1)
  }

  @Test func retryDoesNotUseAReplacementDownloadFolder() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    server.interruptFirstDownload = true
    let root = fixture.storeRoot
    let moved = fixture.root.appending(path: "Moved")
    let marker = root.appending(path: "Staging/keep")
    var store = fixture.store(server)
    store.backoff = { delay in
      guard delay == .seconds(1) else { return }
      let files = FileManager.default
      try files.moveItem(at: root, to: moved)
      try files.createDirectory(at: root.appending(path: "Chunks"), withIntermediateDirectories: true)
      try files.createDirectory(at: root.appending(path: "Staging"), withIntermediateDirectories: false)
      try Data([1]).write(to: marker)
    }
    await #expect(throws: ImageStoreError.destinationChanged) { try await store.install(from: base) }
    #expect(await server.requests.chunks.count == 1)
    #expect(try Data(contentsOf: marker) == Data([1]))

    try FileManager.default.moveItem(at: root, to: fixture.root.appending(path: "Other"))
    try FileManager.default.moveItem(at: moved, to: root)
    server.interruptFirstDownload = false
    server.requests = Requests()
    let reopened = fixture.store(server)
    _ = try await reopened.install(from: base)
    let first = try #require(await server.requests.chunks.first)
    #expect(first.value(forHTTPHeaderField: "Range") == "bytes=10-")
    try fixture.check(reopened, sequence: 1)
  }

  @Test(arguments: [ImageStore.Checkpoint.recorded, .published], [false, true])
  func movingTheDestinationNeverReportsSuccess(step: ImageStore.Checkpoint, wholeStore: Bool) async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let root = fixture.storeRoot
    let name = step == .recorded ? "Staging" : "Images"
    let folder = wholeStore ? root : root.appending(path: name)
    let moved = fixture.root.appending(path: "Moved")
    let marker = root.appending(path: name + "/keep")
    var store = fixture.store(server)
    store.checkpoint = { point in
      guard point == step else { return }
      try FileManager.default.moveItem(at: folder, to: moved)
      try FileManager.default.createDirectory(
        at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1]).write(to: marker)
    }
    let (events, sink) = AsyncStream.makeStream(of: ImageProgress.self)
    await #expect(throws: ImageStoreError.destinationChanged) { try await store.install(from: base, progress: sink) }
    for await event in events { #expect(event.step != .complete) }
    #expect(try Data(contentsOf: marker) == Data([1]))

    try FileManager.default.moveItem(at: folder, to: fixture.root.appending(path: "Other"))
    try FileManager.default.moveItem(at: moved, to: folder)
    let reopened = fixture.store(server)
    if step == .recorded {
      #expect(try reopened.installed() == nil)
      let requests = await server.requests.chunks.count
      _ = try await reopened.install(from: base)
      #expect(await server.requests.chunks.count == requests)
    }
    try fixture.check(reopened, sequence: 1)
  }

  @Test(arguments: [ImageStore.Checkpoint.recorded, .published])
  func aSwapLeavesOtherFoldersAlone(_ step: ImageStore.Checkpoint) async throws {
    let fixture = try Fixture()
    _ = try await fixture.store(fixture.make()).install(from: base)
    var update = fixture.store(try fixture.make(2))
    // The old images are in Images before the swap and Staging afterwards.
    let folder = fixture.storeRoot.appending(path: step == .recorded ? "Images" : "Staging")
    let moved = fixture.root.appending(path: "Moved")
    let marker = folder.appending(path: "keep")
    update.checkpoint = { point in
      guard point == step else { return }
      try FileManager.default.moveItem(at: folder, to: moved)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try Data([1]).write(to: marker)
    }
    if step == .recorded {
      await #expect(throws: ImageStoreError.destinationChanged) { try await update.install(from: base) }
    } else {
      _ = try await update.install(from: base)
      try fixture.check(update, sequence: 2)
    }
    #expect(try Data(contentsOf: marker) == Data([1]))
  }

  @Test(arguments: [false, true])
  func anUnexpectedFileAtPublicationSurvives(_ repairing: Bool) async throws {
    let fixture = try Fixture()
    var store = fixture.store(try fixture.make())
    let current = store.images
    if repairing {
      try FileManager.default.createDirectory(at: fixture.storeRoot, withIntermediateDirectories: true)
      try Data([1]).write(to: current)
    }
    store.checkpoint = { step in
      if step == .recorded { try Data([2]).write(to: current, options: .atomic) }
    }
    await #expect(throws: ImageStoreError.destinationChanged) { try await store.install(from: base) }
    #expect(try Data(contentsOf: current) == Data([2]))
  }

  @Test(arguments: ["Staging", "Staging/boot.img", "Chunks", "Images"])
  func retryPreservesUnrelatedFiles(_ path: String) async throws {
    let fixture = try Fixture()
    let store = fixture.store(try fixture.make())
    let folder = fixture.storeRoot.appending(path: path)
    let marker = folder.appending(path: "keep")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data([1]).write(to: marker)
    await #expect(throws: ImageStoreError.destinationChanged) { try await store.install(from: base) }
    #expect(try Data(contentsOf: marker) == Data([1]))
    try FileManager.default.moveItem(at: folder, to: fixture.root.appending(path: "Moved"))
    _ = try await store.install(from: base)
    try fixture.check(store, sequence: 1)
  }

  @Test(arguments: ImageFiles.Folder.allCases)
  func retryKeepsAFileThatReplacedAFolder(_ kind: ImageFiles.Folder) async throws {
    let fixture = try Fixture()
    let store = fixture.store(try fixture.make())
    try FileManager.default.createDirectory(at: fixture.storeRoot, withIntermediateDirectories: true)
    let file = kind.url(in: fixture.storeRoot)
    try Data([1]).write(to: file)
    await #expect(throws: ImageStoreError.destinationChanged) { try await store.install(from: base) }
    #expect(try Data(contentsOf: file) == Data([1]))
  }

  @Test func unknownFreeSpaceStopsBeforeTheDownload() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let read = fixture.store(server).freeSpace
    #expect(throws: ImageStoreError.freeSpaceUnknown) {
      try read(fixture.storeRoot.appending(path: "missing"))
    }
    var store = fixture.store(server)
    store.freeSpace = { _ in throw ImageStoreError.freeSpaceUnknown }
    await #expect(throws: ImageStoreError.freeSpaceUnknown) { try await store.install(from: base) }
    #expect(await server.requests.chunks.isEmpty)
  }

  @Test func spaceAndAppVersion() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    var store = fixture.store(server)
    store.freeSpace = { _ in 0 }
    do {
      _ = try await store.install(from: base)
      Issue.record("The download started without disk space.")
    } catch ImageStoreError.insufficientSpace(let required, let available) {
      #expect(required >= 3 << 20)
      #expect(available == 0)
    }
    let older = ImageStore(
      root: fixture.storeRoot, keys: [fixture.key.publicKey], appVersion: "1.1.99", transport: server)
    await #expect(throws: ImageStoreError.updateRequired("1.2")) { try await older.install(from: base) }
    #expect(await server.requests.chunks.isEmpty)
  }
}
