import Darwin
import Foundation
import Testing

@testable import ImageStore

@Suite("Reusing chunks from a signed image")
struct ChunkReuseTests {
  let fixture: Fixture
  let first: Server
  let image: URL
  let update: Data

  init() async throws {
    fixture = try Fixture()
    first = try fixture.make()
    let store = fixture.store(first)
    _ = try await store.install(from: base)
    image = store.images.appending(path: "super.img")
    // Keep both copies of the same 1 MiB chunk and the hole between them.
    var bytes = try Data(contentsOf: image)
    bytes[bytes.count - 1] ^= 1
    update = bytes
  }

  @Test func changingTheTailReusesBothMatchingChunksWhenCloningWorks() async throws {
    let server = try fixture.make(2, superImage: update)
    let canClone = try fixture.canCloneImages()
    let shared = server.files.keys.filter { $0.hasSuffix(".xz") && first.files[$0] != nil }
    try #require(shared.count == 1)
    try await checkInstall(server, skipping: canClone ? shared[0] : nil)
  }

  @Test func previewEstimatesReuseWithoutReadingImageContents() async throws {
    let server = try fixture.make(2, superImage: update)
    let store = fixture.store(server)
    let clean = try await fixture.store(server, at: fixture.root.appending(path: "Empty"))
      .preview(at: base)
    let chunks = server.files.filter { $0.key.hasSuffix(".xz") }
    let full = chunks.values.reduce(0) { $0 + $1.count }
    let changed = chunks.filter { first.files[$0.key] == nil }.values.reduce(0) { $0 + $1.count }
    try #require(changed < full)
    var volume = statfs()
    try #require(statfs(image.path, &volume) == 0)
    let apfs = withUnsafeBytes(of: volume.f_fstypename) { $0.starts(with: "apfs\0".utf8) }
    let unchanged = try await fixture.store(first).preview(at: base)
    #expect(unchanged.downloadBytes == (apfs ? 0 : unchanged.fullDownloadBytes))

    // The preview cannot see same-size damage. Installation verifies the clone.
    var damaged = update
    damaged[0] ^= 1
    try damaged.write(to: image)
    let preview = try await store.preview(at: base)
    #expect(preview.release == clean.release)
    #expect(preview.fullDownloadBytes == full)
    #expect(preview.downloadBytes == (apfs ? changed : full))
    #expect(preview.cleanInstallBytes == clean.cleanInstallBytes)
    #expect(try Data(contentsOf: image) == damaged)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.storeRoot.path) == ["Images"])
    #expect(await server.requests.chunks.isEmpty)
    try await checkInstall(server)
  }

  private func checkInstall(_ server: Server, skipping reused: String? = nil) async throws {
    let store = fixture.store(server)
    let expected = server.files.filter { $0.key.hasSuffix(".xz") && $0.key != reused }
    let compressed = expected.values.reduce(0) { $0 + $1.count }

    let (events, sink) = AsyncStream.makeStream(of: ImageProgress.self)
    _ = try await store.install(from: base, progress: sink)
    let requests = await server.requests.chunks.compactMap { $0.url?.lastPathComponent }
    #expect(requests.sorted() == expected.keys.sorted())
    var downloaded = [Int]()
    for await event in events where event.step == .downloading {
      #expect(event.bytesTotal == compressed)
      downloaded.append(event.bytesDone)
    }
    #expect(downloaded.first == 0)
    #expect(downloaded == downloaded.sorted())
    #expect(downloaded.last == compressed)
    try fixture.check(store, sequence: 2)
    for name in ["Chunks", "Staging"] {
      #expect(!FileManager.default.fileExists(atPath: fixture.storeRoot.appending(path: name).path))
    }
  }

  enum Change: CaseIterable {
    case corruptTail, untrustedRecord, hardLink, symlink, newHole, longerTail, noMatchingData
    case repeatedAtNewOffset
  }

  @Test(arguments: Change.allCases)
  func downloadsEveryRequiredChunkOnce(_ change: Change) async throws {
    let outside = fixture.root.appending(path: "outside.img")
    let original = try Data(contentsOf: image)
    var target = update
    switch change {
    case .corruptTail:
      // Even corruption in bytes about to be overwritten invalidates the whole source.
      var damaged = original
      damaged[damaged.count - 1] ^= 2
      try damaged.write(to: image)
    case .untrustedRecord:
      let record = image.deletingLastPathComponent().appending(path: "installed.json")
      try Data("{}".utf8).write(to: record)
    case .hardLink, .symlink:
      try FileManager.default.moveItem(at: image, to: outside)
      let plant: Plant = change == .hardLink ? .hardLink : .link
      _ = try plant.put(at: image, target: outside)
    case .newHole: target.resetBytes(in: (2 << 20)..<(3 << 20))
    case .longerTail: target.append(1)
    case .noMatchingData:
      target[0] ^= 1
      target[2 << 20] ^= 1
    case .repeatedAtNewOffset:
      target.replaceSubrange((1 << 20)..<(2 << 20), with: original.prefix(1 << 20))
    }
    let server = try fixture.make(2, superImage: target)
    if change != .corruptTail {
      let preview = try await fixture.store(server).preview(at: base)
      let chunks = server.files.filter { $0.key.hasSuffix(".xz") }
      #expect(preview.downloadBytes == chunks.values.reduce(0) { $0 + $1.count })
      #expect(await server.requests.chunks.isEmpty)
    }
    try await checkInstall(server)
    if change == .hardLink || change == .symlink {
      #expect(try Data(contentsOf: outside) == original)
    }
  }

  @Test(arguments: [ImageStore.Checkpoint.assembled, .recorded])
  func failedUpdatePreservesOldImages(_ step: ImageStore.Checkpoint) async throws {
    let server = try fixture.make(2, superImage: update)
    var store = fixture.store(server)
    let stage = fixture.storeRoot.appending(path: "Staging")
    store.checkpoint = { [update] point in
      guard point == step else { return }
      let staged = stage.appending(path: "super.img")
      var bytes = try Data(contentsOf: staged)
      if point == .recorded {
        #expect(bytes == update)
        throw CancellationError()
      }
      bytes[0] ^= 1
      try bytes.write(to: staged)
    }
    let interrupted = store
    let error: ImageStoreError = step == .recorded ? .cancelled : .imageMismatch("super.img")
    await #expect(throws: error) { try await interrupted.install(from: base) }
    #expect(!FileManager.default.fileExists(atPath: stage.path))
    try fixture.check(fixture.store(server), sequence: 1)
  }

  @Test(arguments: [false, true])
  func spaceCheckCountsOnlyTheWritesStillNeeded(damaged: Bool) async throws {
    let server = try fixture.make(2, superImage: update)
    let canClone = try fixture.canCloneImages()
    if damaged {
      let file = try FileHandle(forWritingTo: image)
      try file.write(contentsOf: Data([update[0] ^ 1]))
      try file.close()
    }
    var store = fixture.store(server)
    // Enough for a new tail, the small system images and their compressed chunks.
    store.freeSpace = { _ in 1 << 20 }
    if canClone && !damaged {
      _ = try await store.install(from: base)
      try fixture.check(store, sequence: 2)
    } else {
      do {
        _ = try await store.install(from: base)
        Issue.record("A full rebuild should need more space.")
      } catch ImageStoreError.insufficientSpace(let required, let available) {
        #expect(required >= 3 << 20)
        #expect(available == 1 << 20)
      }
      #expect(await server.requests.chunks.isEmpty)
      #expect(try store.installed()?.sequence == 1)
    }
  }

  @Test func unchangedSystemImageHasOneNameAcrossAnInterruptedSwap() async throws {
    let server = try fixture.make(2, superImage: Data(contentsOf: image))
    var store = fixture.store(server)
    let stage = fixture.storeRoot.appending(path: "Staging/super.img")
    store.checkpoint = { [image] point in
      guard point == .recorded || point == .published else { return }
      var current = stat()
      var other = stat()
      try #require(lstat(image.path, &current) == 0 && lstat(stage.path, &other) == 0)
      #expect(current.st_nlink == 1)
      #expect(other.st_nlink == 1)
      #expect(current.st_ino != other.st_ino)
      if point == .published { throw CancellationError() }
    }
    let interrupted = store
    await #expect(throws: ImageStoreError.cancelled) { try await interrupted.install(from: base) }
    // Reopen before another install has had a chance to clean up Staging.
    let reopened = fixture.store(server)
    let release = try #require(try reopened.installed(verifyingSystemImages: true))
    #expect(release.sequence == 2)
    #expect(try reopened.withInstalledImages(for: release) { $0 } == reopened.images)
  }

  @Test func unreadableUnchangedFileIsRebuilt() async throws {
    let server = try fixture.make(2)
    let store = fixture.store(server)
    let user = store.images.appending(path: "userdata.img")
    try #require(chmod(user.path, 0) == 0)
    _ = try await store.install(from: base)
    try fixture.check(store, sequence: 2)
  }

  @Test func anOldHardLinkRequiresRepairBeforeBoot() async throws {
    let store = fixture.store(first)
    let release = try #require(try store.installed())
    let link = fixture.root.appending(path: "prior-super.img")
    try FileManager.default.linkItem(at: image, to: link)
    #expect(throws: ImageStoreError.imageMismatch("super.img")) {
      try store.withInstalledImages(for: release) { _ in Issue.record("Used a linked image") }
    }
    _ = try await store.install(from: base)
    #expect(try store.installed(verifyingSystemImages: true) == release)
    let file = try FileHandle(forWritingTo: link)
    try file.write(contentsOf: Data([0, 1, 2, 3]))
    try file.close()
    try fixture.check(store, sequence: 1)
  }
}
