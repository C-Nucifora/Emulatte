import Foundation
import Testing

@testable import PlayerCore

struct DataRemovalTests {
  private let files = FileManager.default

  private func home(_ run: (PlayerData, InstanceStore, URL) throws -> Void) throws {
    let root = files.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let data = PlayerData(home: root, temporary: root.appending(component: "tmp"))
    try PlayerPaths.privateDirectory(data.support)
    try PlayerPaths.privateDirectory(data.temporary)
    try run(data, InstanceStore(support: data.support), root.appending(component: "Trash"))
  }

  private func write(_ file: URL, data: Data = Data("keep".utf8)) throws {
    try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file)
  }

  @Test func onlyListedDataGoes() throws {
    try home { paths, store, trash in
      let first = try store.create(release: nil)
      let second = try store.create(release: nil)
      let aside = try #require(try store.setAside(store.directory(second.id)))
      let key = String(repeating: "b", count: 32)
      let id = try #require(PlayerData.launcherID(key))
      let folder = paths.launchers.appending(component: key)
      let app = folder.appending(component: "Notes.app")
      try write(app.appending(path: "Contents/Info.plist"), data: PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": id], format: .binary, options: 0))
      let shared = paths.support.appending(path: "My files/photo.png")
      let untouched = [shared, folder.appending(component: "mine.txt"),
        paths.temporary.appending(path: "ap.123456/my.socket"),
        paths.controls.appending(component: "my movie.mov"),
        paths.library.appending(path: "Preferences/org.local.emulatte.other.plist")]
      for file in untouched { try write(file) }
      let runtime = paths.temporary.appending(component: "ap.Abc123")
      let removed = [paths.placement(id), paths.controls.appending(component: "com.app.json"),
        paths.drafts.appending(component: "com.app.json"), PlayerData.runtimeMarker(runtime),
        paths.gpu.appending(component: "cache"), paths.installers.appending(component: "app.apk")]
        + PlayerData.Domain.allCases.map { $0.url(id, in: paths.library) }
        + PlayerData.Scratch.allCases.map { $0.makeURL(in: paths.temporary).appending(component: "test") }
      for file in removed { try write(file) }
      for kind in PlayerData.Support.allCases where kind != .manager && kind != .launchers {
        let url = kind.inFolder(paths.support)
        try write(kind == .session ? url : url.appending(component: "data"))
      }
      try files.createSymbolicLink(at: paths.cache.appending(component: "link"),
        withDestinationURL: shared.deletingLastPathComponent())
      let plan = try paths.preview()
      try files.createDirectory(at: trash, withIntermediateDirectories: true)
      func move(_ url: URL) throws {
        try files.moveItem(at: url, to: trash.appending(component: url.lastPathComponent))
      }
      let suite = UUID().uuidString
      let defaults = try #require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      var cleared = Set<String>()
      let left = try plan.remove(android: true) { entry in
        try store.remove(entry, state: { InstanceState(kind: .none) }, defaults: defaults) {
          try move($0)
          return nil
        }
      } trash: { try move($0) } clear: { cleared.insert($0) }
      #expect(left.isEmpty)
      #expect(cleared == [PlayerPaths.identifier, id])
      for url in [app, store.directory(first.id), aside] {
        #expect(files.fileExists(atPath: trash.appending(component: url.lastPathComponent).path))
      }
      for file in untouched { #expect(try Data(contentsOf: file) == Data("keep".utf8)) }
      for file in removed { #expect(!files.fileExists(atPath: file.path)) }
      for kind in PlayerData.Support.allCases { #expect(!files.fileExists(atPath: kind.inFolder(paths.support).path)) }
    }
  }

  @Test func exportsInsideAppStorageAreExcluded() throws {
    try home { paths, _, _ in
      let export = paths.controls.appending(component: "com.example.json")
      let working = paths.controls.appending(component: "com.other.json")
      let photo = paths.cache.appending(path: "Saved/screenshot.png")
      for url in [export, working, photo] { try write(url) }
      let plan = try paths.preview { $0.path == export.path || $0.path == paths.cache.path }
      let left = try plan.remove(android: true, removeInstance: { _ in }, trash: { _ in }, clear: { _ in })
      #expect(left.count == 2)
      #expect(try Data(contentsOf: export) == Data("keep".utf8))
      #expect(try Data(contentsOf: photo) == Data("keep".utf8))
      #expect(!files.fileExists(atPath: working.path))
    }
  }

  @Test func keepInstancesAndTheDownloadedRelease() throws {
    try home { paths, store, _ in
      let record = try store.create(release: TestRelease.make(1))
      let image = PlayerData.Support.images.inFolder(paths.support).appending(component: "installed.json")
      try write(image)
      try write(paths.placement(PlayerPaths.identifier))
      let left = try paths.preview().remove(android: false, removeInstance: { _ in Issue.record("removed") },
        trash: { _ in Issue.record("trashed") }, clear: { _ in })
      #expect(left.isEmpty)
      #expect(store.entries().first?.record == record)
      #expect(files.fileExists(atPath: image.path))
      #expect(!files.fileExists(atPath: paths.placement(PlayerPaths.identifier).path))
    }
  }

  @Test func aRunningEngineBlocksEverythingEvenWhenKeepingInstances() throws {
    try home { paths, store, _ in
      _ = try store.create(release: nil)
      _ = try store.create(release: nil)
      let plan = try paths.preview()
      let folder = try #require(plan.entries.last?.folder)
      let file = folder.appending(component: "vm.lock")
      let engine = Process()
      let ready = Pipe(), stop = Pipe()
      engine.executableURL = URL(filePath: "/usr/bin/env")
      engine.arguments = ["python3", "-B", "-c", """
        import fcntl, sys
        with open(sys.argv[1], "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            print("1", flush=True)
            sys.stdin.read()
        """, file.path]
      engine.standardOutput = ready
      engine.standardInput = stop
      try launchProcess(engine)
      defer {
        stop.fileHandleForWriting.closeFile()
        engine.waitUntilExit()
      }
      try #require(ready.fileHandleForReading.readData(ofLength: 1) == Data("1".utf8))
      for android in [true, false] {
        #expect(throws: PlayerError.self) {
          try plan.remove(android: android, removeInstance: { _ in Issue.record("removed") },
            trash: { _ in Issue.record("trashed") }, clear: { _ in Issue.record("cleared") })
        }
      }
      #expect(store.entries().count == 2)
    }
  }

  @Test func aFailedMoveAndLinkedParentLeaveOtherWorkIntact() throws {
    try home { paths, store, _ in
      let record = try store.create(release: nil)
      let file = paths.controls.appending(component: "test.json")
      try write(file)
      try write(paths.placement(PlayerPaths.identifier))
      let plan = try paths.preview()
      let outside = paths.library.appending(component: "Shared")
      try files.moveItem(at: paths.controls, to: outside)
      try files.createSymbolicLink(at: paths.controls, withDestinationURL: outside)
      let left = try plan.remove(android: true, removeInstance: { _ in throw PlayerError("busy") },
        trash: { _ in }, clear: { _ in })
      #expect(left.contains { $0.contains(store.directory(record.id).path) })
      #expect(left.contains { $0.contains(file.path) })
      #expect(files.fileExists(atPath: outside.appending(component: "test.json").path))
      #expect(!files.fileExists(atPath: paths.placement(PlayerPaths.identifier).path))
    }
  }
}
