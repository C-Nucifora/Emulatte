#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  struct RandomFindingTests {
    /// Foundation's decoder stops at 512 levels, but on Linux it traps instead of throwing when
    /// the input ends exactly there. A manifest of 513 bytes, all `[`, then closes the app.
    /// An exit test keeps the trap out of the other tests.
    @Test func aDeeplyNestedXAPKManifestIsRejected() async {
      await #expect(processExitsWith: .success) {
        let manifest = Data(repeating: UInt8(ascii: "["), count: 513)
        let xapk = try zip([ZipFile("manifest.json", manifest)])
        try withFiles([("player.xapk", xapk)]) { urls in
          #expect(throws: PackageError.malformed("Invalid XAPK manifest.")) {
            try PackageArchive(url: urls[0])
          }
        }
      }
    }

    @Test func aDeeplyNestedObjectIsRejected() throws {
      let manifest = Data(String(repeating: #"{"a":"#, count: 513).utf8)
      let xapk = try zip([ZipFile("manifest.json", manifest)])
      try withFiles([("player.xapk", xapk)]) { urls in
        #expect(throws: PackageError.malformed("Invalid XAPK manifest.")) {
          try PackageArchive(url: urls[0])
        }
      }
    }
  }
#endif
