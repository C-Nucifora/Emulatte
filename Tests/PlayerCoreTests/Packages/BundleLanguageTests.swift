#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  @Suite("Bundle languages")
  struct BundleLanguageTests {
    /// macOS uses the current code of each pair. Android's build tools write the older one.
    @Test(
      arguments: [
        ("he-IL", "iw"), ("id_ID", "in"), ("yi", "ji"),
        ("iw", "he"), ("in", "id"), ("ji", "yi"), ("fr-CA", "fr"),
      ])
    func splitsMatchEitherCodeForALanguage(preferred: String, split: String) throws {
      try withFiles([("player.apks", try bundle(languages: [split, "de"]))]) { urls in
        let summary = try PackageArchive(url: urls[0], languages: [preferred]).summary
        #expect(summary.parts.map(\.splitName) == [nil, "config.\(split)"])
        #expect(summary.skippedSplits == ["config.de"])
      }
    }
  }

  /// Field numbers are from commands.proto and targeting.proto in bundletool 1.18.3.
  private func bundle(languages: [String]) throws -> Data {
    var files = [ZipFile("splits/base-master.apk", try makeAPK())]
    var descriptions = field(2, field(2, Data("splits/base-master.apk".utf8)))
    for language in languages {
      let path = "splits/base-\(language).apk"
      files.append(ZipFile(path, try makeAPK(split: "config.\(language)")))
      let targeting = field(1, field(3, field(1, Data(language.utf8))))
      let metadata = field(3, field(1, Data("config.\(language)".utf8)))
      descriptions.append(field(2, targeting + field(2, Data(path.utf8)) + metadata))
    }
    // variant.targeting.sdk_version_targeting.value.min = 21
    let sdk = field(1, field(1, field(1, field(1, Data([1 << 3, 21])))))
    files.append(ZipFile("toc.pb", field(1, sdk + field(2, descriptions))))
    return try zip(files)
  }

  private func field(_ number: UInt8, _ bytes: Data) -> Data {
    var result = Data([number << 3 | 2])
    var length = bytes.count
    while length >= 128 {
      result.append(UInt8(length & 127) | 128)
      length >>= 7
    }
    result.append(UInt8(length))
    return result + bytes
  }
#endif
