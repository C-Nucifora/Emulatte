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

  @Test func aDuplicateBesideItStays() throws {
    try withBundle { bundle in
      let opened = try #require(OpenedBundle(bundle))
      func removal(_ owned: [String], _ all: [String]) -> OpenedBundle.Removal? {
        opened.removal(owned: owned, all: all)
      }
      let alone = ["Notes.app", ".DS_Store"]
      #expect(removal(alone, alone) == .folder)
      #expect(removal(alone, alone + ["Keep.txt"]) == .items(alone))
      let two = alone + ["Notes copy.app"]
      #expect(removal(two, two) == .items(["Notes.app"]))
      // Somebody else's app with that ending needs the folder too.
      #expect(removal(alone, two) == .items(["Notes.app"]))
      #expect(removal(["Notes copy.app"], two) == nil)
    }
  }
}
