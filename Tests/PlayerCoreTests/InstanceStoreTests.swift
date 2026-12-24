#if os(macOS)
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Android instance storage")
  struct InstanceStoreTests {
    @Test func newConfigurationsStartWithoutAnInstance() {
      let settings = RuntimeConfiguration()
      #expect(settings.mode == .managed)
      #expect(settings.images == nil)
      #expect(settings.selection == nil)
      #expect(settings.dataSizeGiB == 64)
      #expect(!settings.isConfigured)
    }

    @Test func availableSpaceDoesNotCreateAnInstance() throws {
      try withImages { images in
        let free = try #require(images.store.availableSpaceGiB)
        #expect(free >= 0)
        #expect(!files.fileExists(atPath: images.support.path))
      }
    }

    @Test func publishedDiskMustExistAndMatchItsOriginalCapacity() throws {
      try withImages { images in
        let selection = try images.resolve(size: 1)
        let instance = images.store.directory(for: selection)
        let disk = instance.appending(path: "userdata.img")
        try Data("published".utf8).write(to: instance.appending(path: "disks.manifest"))
        #expect(throws: PlayerError.self) { try images.resolve(selection) }
        try userdata.write(to: disk)
        #expect(throws: PlayerError.self) { try images.resolve(size: 2) }
        #expect(try Data(contentsOf: disk) == userdata)

        let file = try FileHandle(forWritingTo: disk)
        try file.truncate(atOffset: 1 << 30)
        try file.close()
        #expect(try images.resolve(selection) == selection)
        #expect(try images.resolve(size: 2) == selection)
        let moved = instance.appending(path: "moved.img")
        try files.moveItem(at: disk, to: moved)
        try files.createSymbolicLink(at: disk, withDestinationURL: moved)
        #expect(throws: PlayerError.self) { try images.resolve(selection) }
      }
    }

    @Test func choosingImagesAgainRestoresTheRequestedSizeForANewDisk() throws {
      try withImages { images in
        let existing = try images.resolve(size: 32)
        var settings = RuntimeConfiguration()
        settings.images = images.source
        settings.dataSizeGiB = 96
        settings.selection = existing
        settings.dataSizeGiB = 128
        #expect(settings.dataSizeGiB == 32)

        let saved = try JSONEncoder().encode(settings)
        var restored = try JSONDecoder().decode(RuntimeConfiguration.self, from: saved)
        #expect(restored.selection == existing)
        #expect(restored.dataSizeGiB == 32)

        restored.images = images.source
        #expect(restored.selection == nil)
        #expect(restored.dataSizeGiB == 96)
      }
    }

    @Test func selectedSnapshotSurvivesSourceEditsAndRemoval() throws {
      try withImages { images in
        let system = images.source.appending(path: "super.img")
        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: system.path)
        let selection = try images.resolve(size: 48)
        let snapshot = images.snapshot(selection)
        let copy = snapshot.appending(path: "super.img")
        #expect(try Data(contentsOf: copy) == superImage)
        #expect(try permissions(system) == 0o444)
        #expect(try permissions(copy) == 0o600)

        try changedUserdata.write(to: images.source.appending(path: "userdata.img"))
        #expect(try images.resolve(selection, size: 128) == selection)
        try files.removeItem(at: images.source)
        #expect(try images.resolve(selection) == selection)
        #expect(try Data(contentsOf: snapshot.appending(path: "userdata.img")) == userdata)
      }
    }

    @Test func movedImagesReuseTheOriginalDiskAndCapacity() throws {
      try withImages { images in
        let first = try images.resolve(size: 32)
        let instance = images.store.directory(for: first)
        let disk = instance.appending(path: "userdata.img")
        try changedUserdata.write(to: disk)
        let moved = images.root.appending(path: "Moved build", directoryHint: .isDirectory)
        try files.copyItem(at: images.source, to: moved)
        try files.removeItem(at: images.source)

        let reused = try images.store.resolve(
          source: moved, names: ["userdata.img", "super.img"], selection: nil, dataSizeGiB: 128)
        #expect(reused == first)
        #expect(reused.dataSizeGiB == 32)
        #expect(try Data(contentsOf: disk) == changedUserdata)
        #expect(
          try files.contentsOfDirectory(atPath: images.instances.path) == [first.id.uuidString])
      }
    }

    @Test func changedBytesWithTheSameSizeAndDateGetANewInstance() throws {
      try withImages { images in
        let source = images.source.appending(path: "userdata.img")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        let original = try images.resolve(size: 32)
        try changedUserdata.write(to: source)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: source.path)

        let updated = try images.resolve(size: 96)
        #expect(updated.id != original.id)
        #expect(updated.digest != original.digest)
        #expect(updated.dataSizeGiB == 96)
        #expect(try images.resolve(original) == original)
        let oldCopy = images.snapshot(original).appending(path: "userdata.img")
        let newCopy = images.snapshot(updated).appending(path: "userdata.img")
        #expect(try Data(contentsOf: oldCopy) == userdata)
        #expect(try Data(contentsOf: newCopy) == changedUserdata)
      }
    }

    @Test func savedSelectionMustMatchBothContentAndCapacity() throws {
      try withImages { images in
        let first = try images.resolve(size: 32)
        let wrongSize = InstanceSelection(id: first.id, dataSizeGiB: 64, digest: first.digest)
        let wrongBuild = InstanceSelection(
          id: first.id, dataSizeGiB: 32, digest: String(repeating: "0", count: 64))

        #expect(throws: PlayerError.self) { try images.resolve(wrongSize) }
        #expect(throws: PlayerError.self) { try images.resolve(wrongBuild) }
        #expect(try images.resolve(first) == first)
      }
    }

    @Test(arguments: [0, -1, (Int.max >> 30) + 1])
    func rejectsInvalidNewDiskSizes(size: Int) throws {
      try withImages { images in
        #expect(throws: PlayerError.self) { try images.resolve(size: size) }
        let contents = try Data(contentsOf: images.source.appending(path: "userdata.img"))
        #expect(contents == userdata)
      }
    }

    @Test(arguments: [0, (Int.max >> 30) + 1])
    func reimportRejectsAnInvalidSavedCapacityWithoutReplacingTheInstance(size: Int) throws {
      try withImages { images in
        let first = try images.resolve(size: 32)
        let instance = images.store.directory(for: first)
        let disk = instance.appending(path: "userdata.img")
        try changedUserdata.write(to: disk)
        let snapshot = images.snapshot(first).appending(path: "userdata.img")
        let original = try files.attributesOfItem(atPath: snapshot.path)
        let inode = try #require(original[.systemFileNumber] as? UInt64)
        let manifest = instance.appending(path: "Manifest.json")
        let saved = try Data(contentsOf: manifest)
        let object = try JSONSerialization.jsonObject(with: saved)
        var fields = try #require(object as? [String: Any])
        fields["dataSizeGiB"] = size
        let damaged = try JSONSerialization.data(withJSONObject: fields)
        try damaged.write(to: manifest)

        #expect(throws: PlayerError.self) { try images.resolve(size: 96) }
        let remaining = try files.contentsOfDirectory(atPath: images.instances.path)
        #expect(remaining == [first.id.uuidString])
        let current = try files.attributesOfItem(atPath: snapshot.path)
        #expect(current[.systemFileNumber] as? UInt64 == inode)
        #expect(try Data(contentsOf: snapshot) == userdata)
        #expect(try Data(contentsOf: disk) == changedUserdata)
        #expect(try Data(contentsOf: manifest) == damaged)

        try saved.write(to: manifest)
        #expect(try images.resolve(size: 96) == first)
      }
    }

    @Test func settingAsideKeepsEveryFileAndLetsTheSameImagesStartFresh() throws {
      try withImages { images in
        let first = try images.resolve(size: 32)
        let folder = images.store.directory(for: first)
        let disk = folder.appending(path: "userdata.img")
        try changedUserdata.write(to: disk)
        try files.removeItem(at: folder.appending(path: "Images/super.img"))
        let error = #expect(throws: PlayerError.self) { try images.resolve(size: 96) }
        #expect(error?.damagedInstance?.lastPathComponent == first.id.uuidString)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let kept = try #require(try images.store.setAside(folder, now: now))
        #expect(kept.lastPathComponent.hasPrefix("\(first.id.uuidString) set aside 20"))
        #expect(!files.fileExists(atPath: folder.path))
        #expect(try Data(contentsOf: kept.appending(path: "userdata.img")) == changedUserdata)
        #expect(files.fileExists(atPath: kept.appending(path: "Manifest.json").path))

        let fresh = try images.resolve(size: 96)
        #expect(fresh.id != first.id)
        #expect(fresh.dataSizeGiB == 96)
        #expect(try images.resolve(fresh) == fresh)
        #expect(try Data(contentsOf: kept.appending(path: "userdata.img")) == changedUserdata)
      }
    }

    @Test func settingAsideNeverReplacesAFolderOrTouchesOthers() throws {
      try withImages { images in
        let first = try images.resolve()
        let folder = images.store.directory(for: first)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let kept = try #require(try images.store.setAside(folder, now: now))
        #expect(try images.store.setAside(folder, now: now) == nil)

        try PlayerPaths.privateDirectory(folder)
        #expect(throws: PlayerError.self) { try images.store.setAside(folder, now: now) }
        #expect(files.fileExists(atPath: folder.path))
        #expect(files.fileExists(atPath: kept.path))
        for other in [images.source, kept, images.root.appending(path: UUID().uuidString)] {
          #expect(throws: PlayerError.self) { try images.store.setAside(other) }
        }
        #expect(files.fileExists(atPath: images.source.path))
      }
    }

    enum InvalidImage: CaseIterable { case missing, empty, directory, symbolicLink }

    @Test(arguments: InvalidImage.allCases)
    func failedImportLeavesNoPartialInstanceAndCanBeRetried(problem: InvalidImage) throws {
      try withImages { images in
        let system = images.source.appending(path: "super.img")
        let invalid = images.source.appending(path: "userdata.img")
        try files.removeItem(at: invalid)
        switch problem {
        case .missing: break
        case .empty: try Data().write(to: invalid)
        case .directory: try files.createDirectory(at: invalid, withIntermediateDirectories: false)
        case .symbolicLink: try files.createSymbolicLink(at: invalid, withDestinationURL: system)
        }

        #expect(throws: PlayerError.self) { try images.resolve() }
        #expect(try files.contentsOfDirectory(atPath: images.instances.path).isEmpty)
        #expect(try Data(contentsOf: system) == superImage)

        if problem != .missing { try files.removeItem(at: invalid) }
        try userdata.write(to: invalid)
        let recovered = try images.resolve()
        #expect(try images.resolve(recovered) == recovered)
      }
    }

    @Test func cleanupOnlyRemovesMarkedImportDirectories() throws {
      try withImages { images in
        let first = try images.resolve()
        let abandoned = images.instances.appending(path: ".Import-\(UUID().uuidString)")
        let folder = images.instances.appending(path: ".Import-\(UUID().uuidString)")
        let link = images.instances.appending(path: ".Import-\(UUID().uuidString)")
        let target = images.root.appending(path: "Other import")
        for directory in [abandoned, target] {
          try PlayerPaths.privateDirectory(directory)
          let marker = directory.appending(path: ".emulatte-import")
          try Data().write(to: marker)
          try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
          let partial = directory.appending(path: "Images")
          try PlayerPaths.privateDirectory(partial)
          try superImage.write(to: partial.appending(path: "super.img"))
        }
        try PlayerPaths.privateDirectory(folder)
        let saved = folder.appending(path: "userdata.img")
        try changedUserdata.write(to: saved)
        try files.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(try images.resolve() == first)
        #expect(!files.fileExists(atPath: abandoned.path))
        #expect(try Data(contentsOf: saved) == changedUserdata)
        #expect(try Data(contentsOf: link.appending(path: "Images/super.img")) == superImage)
      }
    }

    @Test func restampingIdenticalBytesPreservesAnExistingPartialFileLink() throws {
      try withImages { images in
        let first = try images.resolve()
        let instance = images.store.directory(for: first)
        let manifest = instance.appending(path: "Manifest.json")
        let oldManifest = try Data(contentsOf: manifest)
        let partial = instance.appending(path: "Manifest.json.partial")
        let original = images.source.appending(path: "userdata.img")
        try files.createSymbolicLink(at: partial, withDestinationURL: original)
        let before = try files.contentsOfDirectory(atPath: instance.path).sorted()
        let copy = images.snapshot(first).appending(path: "userdata.img")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: copy.path)

        #expect(try images.resolve(first) == first)
        #expect(try Data(contentsOf: manifest) != oldManifest)
        #expect(try images.resolve(first) == first)
        #expect(try Data(contentsOf: original) == userdata)
        #expect(try Data(contentsOf: partial) == userdata)
        #expect(try files.contentsOfDirectory(atPath: instance.path).sorted() == before)
      }
    }

    enum Damage: CaseIterable { case missingImage, changedImage, missingManifest, invalidManifest }

    @Test(arguments: Damage.allCases)
    func damagedSelectionNeverReimportsOverGuestData(damage: Damage) throws {
      try withImages { images in
        let first = try images.resolve()
        let instance = images.store.directory(for: first)
        let disk = instance.appending(path: "userdata.img")
        try changedUserdata.write(to: disk)
        let manifest = instance.appending(path: "Manifest.json")
        let snapshot = images.snapshot(first).appending(path: "userdata.img")
        switch damage {
        case .missingImage: try files.removeItem(at: snapshot)
        case .changedImage:
          try changedUserdata.write(to: snapshot)
          let date = Date(timeIntervalSince1970: 1_700_000_000)
          try files.setAttributes([.modificationDate: date], ofItemAtPath: snapshot.path)
        case .missingManifest: try files.removeItem(at: manifest)
        case .invalidManifest: try Data("{".utf8).write(to: manifest)
        }

        #expect(throws: PlayerError.self) { try images.resolve(first) }
        #expect(try Data(contentsOf: disk) == changedUserdata)
        let contents = try Data(contentsOf: images.source.appending(path: "userdata.img"))
        #expect(contents == userdata)
        #expect(
          try files.contentsOfDirectory(atPath: images.instances.path) == [first.id.uuidString])
      }
    }
  }

  private var files: FileManager { .default }

  // Only the liblp geometry and F2FS superblock signatures are needed to mark the two images.
  private let superImage: Data = {
    var bytes = Data(repeating: 0, count: 8192)
    bytes.replaceSubrange(4096..<4100, with: "gDla".utf8)
    return bytes
  }()

  private let userdata: Data = {
    var bytes = Data(repeating: 0, count: 4096)
    bytes.replaceSubrange(1024..<1028, with: [0x10, 0x20, 0xf5, 0xf2])
    return bytes
  }()

  private let changedUserdata: Data = {
    var bytes = userdata
    bytes[2048] = 1
    return bytes
  }()

  private func permissions(_ url: URL) throws -> Int {
    let attributes = try files.attributesOfItem(atPath: url.path)
    return try #require(attributes[.posixPermissions] as? Int)
  }

  private struct DiskImages {
    let root: URL
    var source: URL { root.appending(path: "Build", directoryHint: .isDirectory) }
    var support: URL { root.appending(path: "Support", directoryHint: .isDirectory) }
    var instances: URL { support.appending(path: "Instances", directoryHint: .isDirectory) }
    var store: InstanceStore { InstanceStore(support: support) }

    func resolve(_ selection: InstanceSelection? = nil, size: Int = 64) throws -> InstanceSelection
    {
      try store.resolve(
        source: source, names: ["super.img", "userdata.img"], selection: selection,
        dataSizeGiB: size)
    }

    func snapshot(_ selection: InstanceSelection) -> URL {
      store.directory(for: selection).appending(path: "Images", directoryHint: .isDirectory)
    }
  }

  private func withImages(_ test: (DiskImages) throws -> Void) throws {
    let root = files.temporaryDirectory.appending(
      path: "Emulatte-\(UUID().uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
      do { try files.removeItem(at: root) } catch { Issue.record(error) }
    }
    let images = DiskImages(root: root)
    try files.createDirectory(at: images.source, withIntermediateDirectories: false)
    try superImage.write(to: images.source.appending(path: "super.img"))
    try userdata.write(to: images.source.appending(path: "userdata.img"))
    try test(images)
  }
#endif
