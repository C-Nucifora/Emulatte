import Foundation
import Testing

@testable import AppLaunchers

@Suite("Empty launcher folders")
struct FolderCleanupTests {
  private func withFolder(_ test: (URL) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "cleanup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    try test(folder)
  }

  @Test func theFindersOwnFileDoesNotKeepTheFolder() throws {
    try withFolder { folder in
      try Data().write(to: folder.appending(path: ".DS_Store"))
      FolderCleanup.removeIfEmpty(folder)
      #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
  }

  @Test func aFolderWithTheFindersNameKeepsItsContents() throws {
    try withFolder { folder in
      let inside = folder.appending(path: ".DS_Store/mine.txt")
      try FileManager.default.createDirectory(
        at: inside.deletingLastPathComponent(), withIntermediateDirectories: false)
      try Data("mine".utf8).write(to: inside)
      FolderCleanup.removeIfEmpty(folder)
      #expect((try? Data(contentsOf: inside)) == Data("mine".utf8))
    }
  }

  /// One launcher's folder, with what the app remembers about it. The clean-up
  /// goes through the same steps as the app's, up to the saved window position.
  private struct Cleanup {
    let folder: URL
    var ledger = LauncherLedger()
    var isPlacementKept = true
    var isGone = true

    init(_ folder: URL, bundles: [String] = ["Notes.app", "Notes copy.app"]) throws {
      self.folder = folder
      for name in bundles { try add(name) }
      _ = ledger.record(["com.example/Main"], instance: "/Work", confirming: nil)
    }

    func add(_ name: String) throws {
      try FileManager.default.createDirectory(
        at: folder.appending(path: name), withIntermediateDirectories: false)
    }

    var names: [String] {
      ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }
    var isClaimKept: Bool { !ledger.deleted(where: { _ in true }).isEmpty }

    /// `change` runs right before the final check of each move, and `after` once
    /// that item has moved. Both get the number of items moved so far.
    mutating func run(
      change: (inout Self, Int) throws -> Void = { _, _ in },
      after: (inout Self, Int) throws -> Void = { _, _ in }
    ) -> Bool {
      var state = self
      var moved = 0
      var updated = ledger
      let done = updated.forget(instance: "/Work") { _ in
        try FolderCleanup.trash(
          in: folder, owns: { $0.pathExtension == "app" },
          isCurrent: {
            try? change(&state, moved)
            return state.isGone
          },
          move: {
            try FileManager.default.removeItem(at: $0)
            moved += 1
            try after(&state, moved)
          })
        guard state.isGone else { throw CancellationError() }
        state.isPlacementKept = false
      }
      self = state
      ledger = updated
      return done
    }
  }

  @Test func automaticCleanupTakesEveryBundleAndItsFolder() throws {
    try withFolder { folder in
      var cleanup = try Cleanup(folder)
      try Data().write(to: folder.appending(path: ".DS_Store"))
      let done = cleanup.run()
      #expect(done && !cleanup.isClaimKept && !cleanup.isPlacementKept)
      #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
  }

  @Test(arguments: [false, true])
  func aFileAddedDuringCleanupStays(afterTheLastCheck: Bool) throws {
    try withFolder { folder in
      func add() throws { try Data("mine".utf8).write(to: folder.appending(path: "Keep.txt")) }
      var cleanup = try Cleanup(folder, bundles: ["Notes.app"])
      let done =
        afterTheLastCheck
        ? cleanup.run(after: { _, _ in try add() }) : cleanup.run(change: { _, _ in try add() })
      #expect(done && cleanup.names == ["Keep.txt"])
      #expect(try Data(contentsOf: folder.appending(path: "Keep.txt")) == Data("mine".utf8))
    }
  }

  @Test func aDuplicateAddedDuringCleanupIsNotForgotten() throws {
    try withFolder { folder in
      var cleanup = try Cleanup(folder, bundles: ["Notes.app"])
      try Data().write(to: folder.appending(path: "Keep.txt"))
      let early = cleanup.run(change: { state, _ in try state.add("Notes copy.app") })
      #expect(!early && cleanup.names == ["Keep.txt", "Notes copy.app"])
      #expect(cleanup.isClaimKept && cleanup.isPlacementKept)
      let late = cleanup.run()
      #expect(late && cleanup.names == ["Keep.txt"])
      #expect(!cleanup.isClaimKept && !cleanup.isPlacementKept)
    }
  }

  @Test func anInstanceThatReturnsBetweenTwoMovesKeepsTheRest() throws {
    try withFolder { folder in
      var cleanup = try Cleanup(folder)
      let done = cleanup.run(after: { state, _ in state.isGone = false })
      #expect(!done && cleanup.names == ["Notes.app"])
      #expect(cleanup.isClaimKept && cleanup.isPlacementKept)
    }
  }

  @Test func anInstanceThatIsBackKeepsEverything() throws {
    try withFolder { folder in
      var cleanup = try Cleanup(folder)
      let done = cleanup.run(change: { state, _ in state.isGone = false })
      #expect(!done && cleanup.names == ["Notes copy.app", "Notes.app"])
      #expect(cleanup.isClaimKept && cleanup.isPlacementKept)
    }
  }

  @Test func anythingElseKeepsTheFolder() throws {
    try withFolder { folder in
      for name in [".DS_Store", "Keep.txt"] { try Data().write(to: folder.appending(path: name)) }
      FolderCleanup.removeIfEmpty(folder)
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == [".DS_Store", "Keep.txt"])
    }
  }
}
