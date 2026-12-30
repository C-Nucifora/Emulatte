import Foundation
import Testing

@testable import AppLaunchers

@Suite("The launcher that was opened")
struct OpenedBundleTests {
  private func withBundle(_ test: (URL) throws -> Void) throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: "opened-\(UUID().uuidString)")
    let bundle = folder.appending(path: "Notes.app")
    try files.createDirectory(at: bundle, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    try test(bundle)
  }

  @Test func aNewBundleAtTheSamePathIsAnotherOne() throws {
    try withBundle { bundle in
      let files = FileManager.default
      let opened = try #require(OpenedBundle(bundle))
      try Data().write(to: bundle.appending(path: "Changed"))
      #expect(opened.isStillThere)
      try files.moveItem(
        at: bundle, to: bundle.deletingLastPathComponent().appending(path: "Moved.app"))
      #expect(!opened.isStillThere)
      try files.createDirectory(at: bundle, withIntermediateDirectories: false)
      #expect(!opened.isStillThere)
    }
  }

  @Test func aLinkIsNoBundle() throws {
    try withBundle { bundle in
      let link = bundle.deletingLastPathComponent().appending(path: "Link.app")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: bundle)
      #expect(OpenedBundle(link) == nil)
      #expect(OpenedBundle(bundle.appending(path: "missing")) == nil)
    }
  }

  /// The Finder can change the folder after our first look at it. `change` runs
  /// at the last moment before the final checks.
  private func move(
    _ bundle: URL, isCurrent: () -> Bool = { true }, change: () throws -> Void
  ) throws -> (moved: [URL], done: Bool) {
    let opened = try #require(OpenedBundle(bundle))
    var moved: [URL] = []
    let done = try opened.move(
      belongs: {
        try change()
        return true
      }, isCurrent: isCurrent,
      trash: {
        moved.append($0)
        try FileManager.default.removeItem(at: $0)
      })
    return (moved, done)
  }

  @Test func anInstanceThatComesBackKeepsItsLauncher() throws {
    try withBundle { bundle in
      var isGone = true
      let (moved, done) = try move(bundle, isCurrent: { isGone }) { isGone = false }
      #expect(!done && moved.isEmpty)
      #expect(OpenedBundle(bundle) != nil)
    }
  }

  @Test func aReplacementStays() throws {
    try withBundle { bundle in
      let files = FileManager.default
      let (moved, done) = try move(bundle) {
        try files.moveItem(
          at: bundle, to: bundle.deletingLastPathComponent().appending(path: "Moved"))
        try files.createDirectory(at: bundle, withIntermediateDirectories: false)
      }
      #expect(!done && moved.isEmpty)
      #expect(OpenedBundle(bundle) != nil)
    }
  }

  @Test(arguments: [false, true])
  func aRemovalQuestionOnlyCoversTheOriginalContents(rebuilt: Bool) throws {
    try withBundle { bundle in
      let files = FileManager.default
      let contents = bundle.appending(path: "Contents")
      try files.createDirectory(at: contents, withIntermediateDirectories: false)
      let opened = try #require(OpenedBundle(bundle))
      if rebuilt {
        // Publishing replaces Contents but keeps the .app folder for Dock pins.
        let old = bundle.deletingLastPathComponent().appending(path: "Old")
        try files.moveItem(at: contents, to: old)
        try files.createDirectory(at: contents, withIntermediateDirectories: false)
      }
      var moved: [URL] = []
      let done = try opened.move(
        belongs: { true }, isCurrent: { true }, trash: { moved.append($0) })
      #expect(done == !rebuilt)
      #expect(moved == (rebuilt ? [] : [bundle]))
    }
  }

  @Test func aDuplicateMadeMeanwhileStays() throws {
    try withBundle { bundle in
      let folder = bundle.deletingLastPathComponent()
      let copy = folder.appending(path: "Notes copy.app")
      let (moved, done) = try move(bundle) {
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
      }
      #expect(done && moved == [bundle])
      FolderCleanup.removeIfEmpty(folder)
      #expect(OpenedBundle(copy) != nil && OpenedBundle(bundle) == nil)
    }
  }

  @Test func somebodyElsesBundleStays() throws {
    try withBundle { bundle in
      let opened = try #require(OpenedBundle(bundle))
      let done = try opened.move(
        belongs: { false }, isCurrent: { true }, trash: { _ in Issue.record("Moved") })
      #expect(!done)
    }
  }
}
