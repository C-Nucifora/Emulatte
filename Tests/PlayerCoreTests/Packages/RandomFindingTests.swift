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

    @Test func aMarkedManifestOpens() throws {
      let manifest = Data([0xef, 0xbb, 0xbf]) + Data(#"{"expansions":[]}"#.utf8)
      let xapk = try zip([ZipFile("manifest.json", manifest), ZipFile("base.apk", try makeAPK())])
      try withFiles([("player.xapk", xapk)]) { urls in
        _ = try PackageArchive(url: urls[0])
      }
    }

    @Test func aDeeplyNestedObjectIsRejected() throws {
      try reject(Data(String(repeating: #"{"a":"#, count: 513).utf8))
    }

    @Test func nestingAfterAnEarlierValueIsRejected() throws {
      try reject(Data(#"["x","#.utf8) + Data(repeating: 91, count: 512))
    }

    private func reject(_ manifest: Data) throws {
      let xapk = try zip([ZipFile("manifest.json", manifest)])
      try withFiles([("player.xapk", xapk)]) { urls in
        #expect(throws: PackageError.malformed("Invalid XAPK manifest.")) {
          try PackageArchive(url: urls[0])
        }
      }
    }
  }
#endif
