#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  /// Failures found by the random campaign and the probes around it. They fail until fixed.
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

    /// The part is sent as `split_<name>.apk`. Android writes it under that name, and a file
    /// name holds at most 255 bytes, so a split name over 245 bytes cannot be installed.
    @Test(arguments: [245, 246])
    func aSplitWhoseFileNameIsTooLongIsNotInstallable(length: Int) throws {
      let base = try makeAPK()
      let split = try makeAPK(split: String(repeating: "s", count: length))
      let bundle = try zip([ZipFile("base.apk", base), ZipFile("feature.apk", split)])
      try withFiles([("player.apks", bundle)]) { urls in
        let installable: Bool
        do { installable = try PackageArchive(url: urls[0]).summary.isInstallable } catch
          is PackageError
        { installable = false }
        #expect(installable == (length == 245))
      }
    }
  }
#endif
