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

  /// The app decides that an instance is gone, and only later gets to its launchers.
  @Test func automaticCleanupStopsWhenTheInstanceIsBack() throws {
    try withFolder { folder in
      let files = FileManager.default
      let instance = folder.appending(path: "Work"), launcher = folder.appending(path: "key")
      try files.createDirectory(at: launcher, withIntermediateDirectories: false)
      func isGone(_ path: String) -> Bool { !files.fileExists(atPath: path) }
      var ledger = LauncherLedger()
      _ = ledger.record(["com.example/Main"], instance: instance.path, confirming: nil)
      let deleted = ledger.deleted(where: isGone)
      #expect(deleted == [instance.path])
      try files.createDirectory(at: instance, withIntermediateDirectories: false)
      func clean() -> Bool {
        ledger.forget(instance: instance.path) { _ in
          try FolderCleanup.trash([launcher], isCurrent: { isGone(instance.path) }) {
            try files.removeItem(at: $0)
          }
        }
      }
      let early = clean()
      #expect(!early && files.fileExists(atPath: launcher.path))
      #expect(ledger.deleted(where: { _ in true }) == [instance.path])
      try files.removeItem(at: instance)
      let late = clean()
      #expect(late && !files.fileExists(atPath: launcher.path))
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
