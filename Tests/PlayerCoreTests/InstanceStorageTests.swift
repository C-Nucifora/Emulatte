#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@Suite("Space used on this Mac")
struct InstanceStorageTests {
  private var pending: InstanceState {
    get throws {
      try InstanceState(line: "state=pending current=7 previous=2 attempts=0 boot=orange")
    }
  }

  private func withInstance(_ body: (InstanceEntry, URL, URL) throws -> Void) throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    _ = try store.create(release: nil)
    let entry = try #require(store.entries().first)
    let current = entry.folder.appending(path: "disks-7")
    let previous = entry.folder.appending(path: "disks-2")
    try PlayerPaths.privateDirectory(current)
    try PlayerPaths.privateDirectory(previous)
    try body(entry, current, previous)
  }

  @Test @MainActor func refreshesOnlyWhileVisibleAndRunning() {
    for running in [true, false] {
      for visible in [true, false] {
        let interval = InstanceStorageReader.refreshInterval(running: running, visible: visible)
        #expect(interval == (running && visible ? .seconds(60) : nil))
      }
    }
  }

  @Test @MainActor func aScanThatNeverReturnsLeavesThePickerAndOtherInstancesUsable() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    let stuck = try store.create(release: nil).id
    let other = try store.create(release: nil).id
    var listed: Set<UUID> = []
    var attempts = 0
    let reader = InstanceStorageReader(store: store) { entry, state, done in
      #expect(listed == [stuck, other])
      if entry.instance == stuck {
        attempts += 1
        // Simulate a blocked file system call without leaking a test thread.
        return
      }
      // Only the stuck scan should wait for the deadline. A busy global
      // queue can delay even a healthy scan past it.
      done(InstanceStorage.measure(entry, state: state))
    }
    func read(_ id: UUID) async throws -> InstanceStorageReader.Snapshot {
      try await bounded { @MainActor in
        await withCheckedContinuation { continuation in
          reader.refresh(selected: id, state: nil, list: { listed = Set($0.compactMap(\.instance)) }) {
            continuation.resume(returning: $0)
          }
        }
      }
    }
    let failed = try await read(stuck)
    #expect(failed.selected == stuck && failed.usage == nil)
    let measured = try await read(other)
    #expect(measured.selected == other && measured.usage != nil)
    let again = try await read(stuck)
    #expect(again.usage == nil)
    #expect(attempts == 1)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func theRowAndRemovalReadersCanMeasureTheSameFolderTogether() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    _ = try store.create(release: nil)
    let entry = try #require(store.entries().first)
    let record = try Data(contentsOf: entry.folder.appending(path: InstanceRecord.fileName))
    while true {
      // Queue the row on the main actor before the removal scan can post its
      // completion there. A shared reader would turn the second request away.
      let (row, removal) = try await bounded { @MainActor in
        let row = Task { await InstanceStorageReader.usageForRow(entry) }
        let removal = await InstanceStorageReader.usageForRemoval(entry, state: nil)
        return await (row.value, removal)
      }
      if let row, let removal {
        #expect(row.total.apparent == Int64(record.count))
        #expect(removal.total.apparent == Int64(record.count))
        return
      }
      // A late scan keeps its slot until the file system call finishes.
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func aBusyReaderDeclinesAnotherRequestWithoutReplacingTheFirst() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    let first = try store.create(release: nil)
    _ = try store.create(release: nil)
    let entries = store.entries()
    let entry = try #require(entries.first { $0.instance == first.id })
    let other = try #require(entries.first { $0.instance != first.id })
    let (scans, signal) = AsyncStream.makeStream(of: (@Sendable (InstanceStorage?) -> Void).self)
    let reader = InstanceStorageReader(store: store) { item, state, done in
      if item == entry {
        signal.yield(done)
      } else {
        done(InstanceStorage.measure(item, state: state))
      }
    }
    let (deadline, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    reader.waitForDeadline = {
      for await _ in deadline {}
      try Task.checkCancellation()
    }
    let usage = try #require(InstanceStorage.measure(entry, state: nil))
    let request = Task { await reader.usage(entry, state: nil) }
    let result = try await bounded { @MainActor in
      var iterator = scans.makeAsyncIterator()
      let finish = try #require(await iterator.next(isolation: MainActor.shared))
      let declined = await reader.usage(other, state: nil)
      finish(usage)
      release.finish()
      try #require(declined == nil)
      return await request.value
    }
    #expect(result == usage)
  }

  // Keep the real measurements and the reader's deadline. A queued fixture
  // scan can otherwise time out before it gets a worker.
  @MainActor private func readerForFixtures(_ store: InstanceStore) -> InstanceStorageReader {
    InstanceStorageReader(store: store) { entry, state, done in
      done(InstanceStorage.measure(entry, state: state))
    }
  }

  @Test @MainActor func refreshSkipsOverlappingScansAndFollowsTheLastSelection() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    let first = try store.create(release: nil).id
    let second = try store.create(release: nil).id
    let folder = store.directory(second)
    let current = folder.appending(path: "disks-7")
    let previous = folder.appending(path: "disks-2")
    try PlayerPaths.privateDirectory(current)
    try PlayerPaths.privateDirectory(previous)
    let disk = current.appending(path: "userdata.img")
    try Data(repeating: 4, count: 4096).write(to: disk)
    let reader = readerForFixtures(store)
    let state = try pending
    let result = try await bounded { @MainActor in
      await withCheckedContinuation { continuation in // test-wait-ok The enclosing bounded call ends this.
        let started = reader.refresh(selected: first, state: nil) { _ in Issue.record("Stale selection") }
        let repeated = reader.refresh(selected: first, state: nil) { _ in Issue.record("Duplicate scan") }
        let switched = reader.refresh(selected: second, state: state) { continuation.resume(returning: $0) }
        #expect(started && !repeated && !switched)
      }
    }
    #expect(result.selected == second)
    #expect(result.canShowBreakdown)
    #expect(result.usage?.data.apparent == 4096)
    try FileManager.default.removeItem(at: previous)
    try Data(repeating: 5, count: 8192).write(to: disk)
    let unknown = try await bounded { @MainActor in
      await withCheckedContinuation { continuation in // test-wait-ok The enclosing bounded call ends this.
        reader.refresh(selected: second, state: nil) { continuation.resume(returning: $0) }
      }
    }
    #expect(unknown.usage != nil)
    #expect(!unknown.canShowBreakdown)
    let confirmed = try InstanceState(line: "state=confirmed current=7 boot=orange")
    let latest = try await bounded { @MainActor in
      await withCheckedContinuation { continuation in // test-wait-ok The enclosing bounded call ends this.
        reader.refresh(selected: second, state: confirmed) { continuation.resume(returning: $0) }
      }
    }
    #expect(latest.canShowBreakdown)
    #expect(latest.usage?.data.apparent == 8192)
    #expect(latest.usage?.kept.allocated == 0)
  }

  @Test @MainActor func removalMeasuresTheFolderFromTheQuestion() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    _ = try store.create(release: nil)
    let entry = try #require(store.entries().first)
    let state = InstanceState(kind: .none)
    // Only Instance.json exists before first boot. Its allocated blocks can change
    // between scans even when the file's contents stay the same.
    let record = try Data(contentsOf: entry.folder.appending(path: InstanceRecord.fileName))
    let reader = readerForFixtures(store)
    let measured = try #require(try await bounded { @MainActor in await reader.usage(entry, state: state) })
    #expect(measured.total.apparent == Int64(record.count))
    #expect(measured.other == measured.total)
    #expect(measured.outsideDisks == measured.total)
    #expect(measured.disks.isEmpty)
    _ = try store.setAside(entry.folder)
    let missing = try await bounded { @MainActor in await reader.usage(entry, state: state) }
    #expect(missing == nil)
    let question = InstanceText.removal(state: state, usage: missing)
    #expect(question.contains("Emulatte couldn't measure the space"))
    #expect(question.contains("Trash"))
    #expect(!question.contains("Uses "))
  }

  @Test @MainActor func aDatedCopyHasItsOwnSizeWithoutBecomingTheSelection() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    let record = try store.create(release: nil)
    let live = store.directory(record.id)
    try Data(repeating: 1, count: 65536).write(to: live.appending(path: "userdata.img"))
    let dated = try #require(try store.setAside(live))
    try PlayerPaths.privateDirectory(live)
    try record.write(in: live)
    var entries: [InstanceEntry] = []
    let reader = readerForFixtures(store)
    let selected = try await bounded { @MainActor in
      await withCheckedContinuation { continuation in // test-wait-ok The enclosing bounded call ends this.
        reader.refresh(selected: record.id, state: nil, list: { entries = $0 }) {
          continuation.resume(returning: $0)
        }
      }
    }
    #expect(entries.count == 2 && selected.selected == record.id)
    let entry = try #require(entries.first { $0.folder == dated })
    #expect(entry.instance == nil)
    let row = try #require(try await bounded { @MainActor in await reader.usage(entry, state: nil) })
    let question = try #require(try await bounded { @MainActor in
      await reader.usage(entry, state: .init(kind: .oldLayout))
    })
    let recordBytes = Int64(try Data(contentsOf: dated.appending(path: InstanceRecord.fileName)).count)
    // Both scans must describe the dated copy.
    for usage in [row, question] {
      #expect(usage.data.apparent == 65536)
      #expect(usage.other.apparent == recordBytes)
      #expect(usage.system == .init() && usage.kept == .init())
      #expect(usage.disks.isEmpty && usage.outsideDisks == usage.total)
      #expect(usage.total.apparent == 65536 + recordBytes)
      #expect(usage.total.allocated == usage.data.allocated + usage.other.allocated)
      #expect(!usage.countedSharedSpace)
    }
    #if canImport(Darwin)
      #expect(row == question)
    #else
      // On ZFS the files' block counts can settle between the two scans.
      #expect(row.mayOverlap == question.mayOverlap)
    #endif
    let active = try #require(selected.usage?.total.apparent)
    #expect(active < 65536)
  }

  @Test @MainActor func anotherRowsSizeAndActionsBelongToItsOwnFolder() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let store = InstanceStore(support: support)
    let selected = try store.create(release: nil)
    let other = try store.create(release: nil)
    let folder = store.directory(other.id)
    try Data("damaged".utf8).write(to: folder.appending(path: InstanceRecord.fileName))
    try Data(repeating: 4, count: 65536).write(to: folder.appending(path: "userdata.img"))
    let entry = try #require(store.entries().first { $0.instance == other.id })
    let reader = readerForFixtures(store)
    let measured = try await bounded { @MainActor in await reader.usage(entry, state: nil) }
    let usage = try #require(measured)
    #expect(usage.total.apparent >= 65536)
    let old = PlayerError(InstanceText.oldFolder, offersRemoval: true)
    let explanation = InstanceText.selectionFailure(old, usage: usage)
    #expect(explanation.contains(usage.summary) && explanation.contains("Manage Instances"))
    #expect(explanation.contains("Finder") && explanation.contains("Trash"))
    for reason in [InstanceText.engineTooOld, InstanceText.cannotStart(.newLayout),
                   InstanceText.cannotStart(.damaged(reason: "disks")), "The engine is not configured."] {
      let message = try #require(reason)
      let text = InstanceText.selectionFailure(PlayerError(message), usage: usage)
      #expect(text.contains(message) && text.contains("Show in Finder"))
      #expect(!text.contains("Trash"))
    }
    let question = InstanceText.removal(state: .init(kind: .oldLayout), usage: usage, entry: entry)
    #expect(question.contains(usage.summary) && question.contains("older layout"))
    #expect(question.contains(InstanceRecord.setAsideName))
    #expect(try store.record(of: selected.id).record == selected)
  }

  @Test func theRemovalQuestionExplainsHowToRecoverAnInstance() throws {
    try withInstance { entry, _, _ in
      let usage = try #require(InstanceStorage.measure(entry, state: nil))
      for kind in [InstanceState.Kind.damaged(reason: "disks"), .newLayout] {
        let advice = try #require(InstanceText.cannotStart(kind))
        let measured = InstanceText.removal(state: .init(kind: kind), usage: usage)
        #expect(measured.contains(advice) && measured.contains(usage.summary))
        let unknown = InstanceText.removal(state: .init(kind: kind), usage: nil)
        #expect(unknown.contains(advice) && unknown.contains("couldn't measure"))
      }
    }
  }

  @Test(arguments: [Int64(64) << 30, 64_000_000_000, Int64(57) << 30])
  func capacityAndUsageUseTheSameDecimalUnits(bytes: Int64) {
    let size = InstanceStorage.Size(allocated: bytes, apparent: bytes)
    #expect(size.onDisk == InstanceStorage.formatted(size.apparent))
    #expect(size.onDisk == bytes.formatted(.byteCount(style: .file)))
    #expect(size.onDisk != bytes.formatted(.byteCount(style: .binary)))
  }

  @Test func aFullDiskWhileStoppingHasItsOwnMessage() {
    let running = InstanceStorage.diskFullMessage(stopping: false)
    #expect(running.contains("continue on its own"))
    #expect(running.contains("Don't force quit"))
    #expect(running.contains("You could lose"))
    #expect(InstanceStorage.diskFullMessage(stopping: true)
      == "Free up space on the Mac disk that holds this Android instance so Android can finish stopping.")
  }

  // A file system can update st_blocks between reads, even for two links to
  // the same file. Use the previous folder's own charge for the shared disk.
  private func checkAllocation(_ usage: InstanceStorage, shared: Bool) throws {
    let current = try #require(usage.disks[7])
    let previous = try #require(usage.disks[2])
    let duplicate = shared ? previous.dataDisk.allocated : 0
    #expect(usage.data == current.dataDisk)
    #expect(usage.kept.allocated == previous.total.allocated - duplicate)
    #expect(usage.total.allocated == current.total.allocated + previous.total.allocated
      + usage.outsideDisks.allocated - duplicate)
  }

  @Test func measuresSparseDisksAndEverythingBesideThemWhileLocked() throws {
    try withInstance { entry, current, previous in
      let lock = try InstanceLock(folder: entry.folder)
      defer { lock.unlock() }
      let disk = current.appending(path: "userdata.img")
      try Data(repeating: 4, count: 1 << 20).write(to: disk)
      let handle = try FileHandle(forWritingTo: disk)
      try handle.truncate(atOffset: 64 << 30)
      try handle.close()
      let system = current.appending(path: "super.img")
      try Data(repeating: 2, count: 16384).write(to: system)
      let old = previous.appending(path: "userdata.img")
      try Data(repeating: 3, count: 8192).write(to: old)
      let partial = entry.folder.appending(path: "disks-8.partial")
      try PlayerPaths.privateDirectory(partial)
      try Data(repeating: 5, count: 4096).write(to: partial.appending(path: "super.img"))
      // These images have distinct lengths. Keep the block counts the scanner
      // actually saw, including zero for files with no allocated blocks.
      var allocated: [Int64: Int64] = [:]
      let scan = try InstanceStorage.scan(entry, state: pending) { fd, name, info in
        allocated[Int64(info.st_size)] = Int64(info.st_blocks) * 512
        return .read(fd, name, info)
      }
      let result = try #require(scan)
      try checkAllocation(result, shared: false)
      // This fixture has no hard links. Count each entry, including directories
      // and Instance.json.
      var apparent: Int64 = 0
      var directoriesUseSpace = false
      for path in try FileManager.default.subpathsOfDirectory(atPath: entry.folder.path) {
        var info = stat()
        try #require(lstat(entry.folder.appending(path: path).path, &info) == 0)
        apparent += Int64(info.st_size)
        if info.st_mode & S_IFMT == S_IFDIR && info.st_blocks > 0 { directoriesUseSpace = true }
      }
      #expect(result.total.apparent == apparent)
      // APFS usually reports zero blocks for directories. On Linux this
      // catches a scan that charges only the files inside them.
      if directoriesUseSpace {
        #expect(result.total.allocated > allocated.values.reduce(0, +))
      }
      #expect(result.data.apparent == 64 << 30)
      #expect(result.data.allocated == allocated[64 << 30, default: 0])
      #expect(result.data.allocated < 8 << 20)
      #expect(result.system.allocated == allocated[16384, default: 0])
      #expect(result.system.apparent == 16384)
      #expect(result.disks[2]?.dataDisk.apparent == 8192)
      #expect(result.disks[2]?.dataDisk.allocated == allocated[8192, default: 0])
      #expect(result.kept == result.disks[2]?.total)
      #expect(result.disks.count == 2)
      #expect(result.outsideDisks.apparent >= 4096)
      #expect(result.outsideDisks.allocated >= allocated[4096, default: 0])
      #expect(result.total.allocated == result.data.allocated + result.system.allocated
        + result.kept.allocated + result.other.allocated)
      #expect(throws: PlayerError.self) { try InstanceLock(folder: entry.folder) }
    }
  }

  @Test func stagedDisksAndTicketsCountTowardsStorage() throws {
    try withInstance { entry, current, previous in
      let names = [".instance.manifest", ".ticket", "instance.manifest.partial", "ticket.partial"]
      for name in names {
        for suffix in ["", ".1"] {
          try Data(repeating: 6, count: 4096).write(to: entry.folder.appending(path: name + suffix))
        }
      }
      for folder in [current, previous] {
        try Data("ticket".utf8).write(to: folder.appending(path: "ticket"))
      }
      let staged = entry.folder.appending(path: ".disks-8.new")
      try PlayerPaths.privateDirectory(staged)
      try Data(repeating: 5, count: 4096).write(to: staged.appending(path: "super.img"))
      let result = try #require(InstanceStorage.measure(entry, state: try pending))
      #expect(result.disks.keys.sorted() == [2, 7])
      #expect(result.outsideDisks.apparent >= Int64((names.count * 2 + 1) * 4096))
      #expect(result.other.apparent >= result.outsideDisks.apparent + 6)
      #expect(result.kept == result.disks[2]?.total)
    }
  }

  @Test func countsHardLinksOnceAndDoesNotFollowSymlinks() throws {
    try withInstance { entry, current, previous in
      let disk = current.appending(path: "userdata.img")
      try Data(repeating: 1, count: 16384).write(to: disk)
      try FileManager.default.linkItem(at: disk, to: previous.appending(path: "userdata.img"))
      try FileManager.default.createSymbolicLink(
        at: entry.folder.appending(path: "cycle"), withDestinationURL: entry.folder)
      let result = try #require(InstanceStorage.measure(entry, state: try pending))
      #expect(result.countedSharedSpace)
      try checkAllocation(result, shared: true)
      #expect(result.disks[2]?.dataDisk.apparent == result.data.apparent)
      #expect(result.kept.apparent == (result.disks[2]?.total.apparent ?? 0) - 16384)
    }
  }

  @Test func imagesClonedFromTheStoreDoNotOverlapEachOther() throws {
    try withInstance { entry, current, previous in
      try FileManager.default.removeItem(at: previous)
      for name in InstanceEngine.systemImages {
        try Data(repeating: 4, count: 8192).write(to: current.appending(path: name))
      }
      let state = try InstanceState(line: "state=confirmed current=7 boot=orange")
      let result = try InstanceStorage.scan(entry, state: state) { _, _, info in
        .init(cloneID: UInt64(info.st_ino), mayShare: true)
      }
      let usage = try #require(result)
      #expect(usage.summary == "Uses \(usage.total.onDisk) on this Mac")
      #expect(usage.sharingNote == nil)
    }
  }

  @Test func noCloneVolumeNeedsNoSharingEstimate() throws {
    try withInstance { entry, current, previous in
      for folder in [current, previous] {
        try Data(repeating: 1, count: 65536).write(to: folder.appending(path: "userdata.img"))
      }
      let state = try InstanceState(line: "state=pending current=7 previous=2 attempts=0 boot=orange clone=no")
      let usage = try #require(InstanceStorage.measure(entry, state: state))
      #expect(!usage.mayOverlap && !usage.countedSharedSpace)
      #expect(usage.kept == usage.disks[2]?.total)
    }
  }

  @Test func distinguishesSharedStreamsFromPossiblePartialSharing() throws {
    try withInstance { entry, current, previous in
      for folder in [current, previous] {
        try Data(repeating: 1, count: 65536).write(to: folder.appending(path: "userdata.img"))
      }
      func scan(sameStream: Bool, mayShare: Bool) throws -> InstanceStorage {
        let result = try InstanceStorage.scan(entry, state: pending) { _, name, info in
          guard name == "userdata.img" else { return .init(mayShare: false) }
          return .init(cloneID: sameStream ? 31 : UInt64(info.st_ino), mayShare: mayShare)
        }
        return try #require(result)
      }
      let complete = try scan(sameStream: true, mayShare: true)
      let partial = try scan(sameStream: false, mayShare: true)
      let separate = try scan(sameStream: false, mayShare: false)
      #expect(complete.countedSharedSpace && !complete.mayOverlap)
      #expect(!partial.countedSharedSpace && partial.mayOverlap)
      #expect(!separate.countedSharedSpace && !separate.mayOverlap)
      #expect(partial.total.apparent == separate.total.apparent)
      #expect(partial.summary == "Uses up to \(partial.total.onDisk) on this Mac")
      #expect(partial.sharingNote?.contains("may be lower") == true)
      #expect(complete.summary == "Uses \(complete.total.onDisk) on this Mac")
      #expect(complete.sharingNote?.contains("once") == true)
      #expect(separate.sharingNote == nil)
      #expect(complete.data.apparent == separate.data.apparent)
      #expect(complete.total.apparent == separate.total.apparent)
      try checkAllocation(complete, shared: true)
      try checkAllocation(partial, shared: false)
      try checkAllocation(separate, shared: false)
    }
  }

  @Test func oldLayoutRemovalCountsTheClonedDataDiskOnce() throws {
    try withInstance { entry, current, previous in
      let disk = current.appending(path: "userdata.img")
      let copy = previous.appending(path: "userdata.img")
      try Data("old layout".utf8).write(to: entry.folder.appending(path: "disks.manifest"))
      try Data(repeating: 4, count: 1 << 20).write(to: disk)
      let state = InstanceState(kind: .oldLayout)
      #if canImport(Darwin)
        try #require(clonefile(disk.path, copy.path, 0) == 0)
        let usage = try #require(InstanceStorage.measure(entry, state: state))
      #else
        // Separate inodes with the same stream ID, as reported for a fresh APFS clone.
        try FileManager.default.copyItem(at: disk, to: copy)
        let measured = try InstanceStorage.scan(entry, state: state) { _, name, _ in
          name == "userdata.img" ? .init(cloneID: 31) : .init(mayShare: false)
        }
        let usage = try #require(measured)
      #endif
      // An old layout has no current version. Whichever copy the walk sees
      // first is charged, and the other saves its own (possibly different) allocation.
      let separate = usage.disks.values.reduce(usage.outsideDisks.allocated) { $0 + $1.total.allocated }
      let original = try #require(usage.disks[7]?.dataDisk.allocated)
      let clone = try #require(usage.disks[2]?.dataDisk.allocated)
      let saved = separate - usage.total.allocated
      #expect(saved > 0 && usage.data.allocated > 0 && usage.countedSharedSpace)
      #expect([usage.data.allocated, saved].sorted() == [original, clone].sorted())
      #expect(usage.data.apparent == 2 << 20)
      print("Old layout: \(separate) bytes separately, \(usage.total.allocated) bytes together")
      let contents = InstanceStore.summary(of: entry.folder)
      let question = InstanceText.removal(state: state, usage: usage, contents: contents)
      #expect(question.contains("disks-7 (") && question.contains("disks-2 ("))
      // No second, inflated sum before or after the sharing note.
      let note = try #require(usage.sharingNote)
      #expect(question.contains("Uses \(usage.total.onDisk) on this Mac. \(note) The folder"))
    }
  }

  @Test func oldDataDiskAndNumberedCopyMayStillShareBlocks() throws {
    try withInstance { entry, current, _ in
      for folder in [entry.folder, current] {
        try Data(repeating: 4, count: 65536).write(to: folder.appending(path: "userdata.img"))
      }
      // Manage Instances measures without state. Removal has the engine's reply.
      for state in [nil, InstanceState(kind: .oldLayout)] {
        let measured = try InstanceStorage.scan(entry, state: state) { _, _, _ in .init() }
        let usage = try #require(measured)
        #expect(usage.summary == "Uses up to \(usage.total.onDisk) on this Mac")
      }
    }
  }

  @Test(arguments: ["backup/userdata.img", "disks-7/copy.img", "backup/older/data"])
  func copiesAnywhereInTheInstanceCanShareBlocks(path: String) throws {
    try withInstance { entry, current, _ in
      let disk = current.appending(path: "userdata.img")
      let copy = entry.folder.appending(path: path)
      try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(repeating: 1, count: 65536).write(to: disk)
      func scan(_ sharing: (stat) -> InstanceStorage.Sharing) throws -> InstanceStorage {
        let result = try InstanceStorage.scan(entry, state: nil) { _, name, info in
          name == InstanceRecord.fileName ? .init(mayShare: false) : sharing(info)
        }
        return try #require(result)
      }

      try FileManager.default.linkItem(at: disk, to: copy)
      let linked = try scan { _ in .init() }
      try FileManager.default.removeItem(at: copy)
      try FileManager.default.copyItem(at: disk, to: copy)
      let whole = try scan { _ in .init(cloneID: 31) }
      let changed = try scan { .init(cloneID: UInt64($0.st_ino)) }
      let unknown = try scan { _ in .init() }
      let separate = try scan { _ in .init(mayShare: false) }

      for usage in [linked, whole] {
        #expect(usage.countedSharedSpace)
        #expect(usage.summary == "Uses \(usage.total.onDisk) on this Mac")
      }
      for usage in [changed, unknown] {
        #expect(!usage.countedSharedSpace)
        #expect(usage.summary == "Uses up to \(usage.total.onDisk) on this Mac")
      }
      #expect(!separate.countedSharedSpace)
      #expect(separate.summary == "Uses \(separate.total.onDisk) on this Mac")
    }
  }

  @Test func ignoresVanishedFilesAndRejectsAReplacedInstance() throws {
    try withInstance { entry, current, _ in
      let file = current.appending(path: "super.img")
      try Data(repeating: 2, count: 16384).write(to: file)
      let result = try InstanceStorage.scan(entry, state: nil) { _, name, _ in
        if name == "super.img" { _ = unlink(file.path) }
        return .init()
      }
      #expect(result != nil)
      #expect(InstanceStorage.measure(entry, state: nil)?.system.apparent == 0)
      try FileManager.default.moveItem(at: entry.folder, to: entry.folder.appendingPathExtension("old"))
      try PlayerPaths.privateDirectory(entry.folder)
      #expect(InstanceStorage.measure(entry, state: nil) == nil)
    }
  }

  #if canImport(Darwin)
    @Test func countsAnAPFSCloneOnce() throws {
      try withInstance { entry, current, previous in
        let disk = current.appending(path: "userdata.img")
        let copy = previous.appending(path: "userdata.img")
        try Data(repeating: 4, count: 1 << 20).write(to: disk)
        try #require(clonefile(disk.path, copy.path, 0) == 0)
        print("APFS cloned userdata.img")
        let result = try #require(InstanceStorage.measure(entry, state: try pending))
        #expect(result.countedSharedSpace)
        try checkAllocation(result, shared: true)

        let handle = try FileHandle(forWritingTo: disk)
        try handle.write(contentsOf: Data(repeating: 7, count: 4096))
        try handle.synchronize()
        try handle.close()
        let changed = try #require(InstanceStorage.measure(entry, state: try pending))
        #expect(changed.mayOverlap)
        #expect(changed.summary.hasPrefix("Uses up to "))
        #expect(changed.sharingNote?.contains("Emulatte can’t tell") == true)

        let backup = entry.folder.appending(path: "backup")
        try PlayerPaths.privateDirectory(backup)
        try FileManager.default.moveItem(at: copy, to: backup.appending(path: "old-data"))
        let moved = try #require(InstanceStorage.measure(entry, state: nil))
        #expect(moved.summary == "Uses up to \(moved.total.onDisk) on this Mac")
      }
    }
  #endif
}
