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
        #expect(summary.label == split)
      }
    }

    @Test func fallbackIsNeededOnlyForUncoveredLanguages() throws {
      let data = try bundle(languages: ["fr", "iw"], fallback: true)
      try withFiles([("player.apks", data)]) { urls in
        let covered = try PackageArchive(url: urls[0], languages: ["fr-CA", "he-IL"]).summary
        #expect(covered.parts.map(\.splitName) == [nil, "config.fr", "config.iw"])
        #expect(covered.skippedSplits == ["config.other_lang"])

        let mixed = try PackageArchive(url: urls[0], languages: ["fr-CA", "de-DE"]).summary
        #expect(mixed.parts.map(\.splitName) == [nil, "config.fr", "config.other_lang"])
        #expect(mixed.skippedSplits == ["config.iw"])

        let unknown = try PackageArchive(url: urls[0], languages: []).summary
        #expect(unknown.parts.map(\.splitName) == [nil, "config.other_lang"])
      }
    }
  }

  /// Field numbers are from commands.proto and targeting.proto in bundletool 1.18.3.
  private func bundle(languages: [String], fallback: Bool = false) throws -> Data {
    let base = try makeAPK(
      children: [Node("application", [("label", .reference(labelID))])],
      files: [ZipFile("resources.arsc", resourceTable(label: "Default"))])
    var files = [ZipFile("splits/base-master.apk", base)]
    var descriptions = field(2, field(2, Data("splits/base-master.apk".utf8)))
    func add(_ name: String, targeting: Data, file: ZipFile) throws {
      let path = "splits/base-\(name).apk"
      files.append(ZipFile(path, try makeAPK(split: "config.\(name)", files: [file])))
      let metadata = field(3, field(1, Data("config.\(name)".utf8)))
      descriptions.append(
        field(2, field(1, field(3, targeting)) + field(2, Data(path.utf8)) + metadata))
    }
    for language in languages {
      let table = resourceTable(label: language, language: language)
      try add(
        language, targeting: field(1, Data(language.utf8)), file: ZipFile("resources.arsc", table))
    }
    if fallback {
      let alternatives = languages.reduce(into: Data()) { $0.append(field(2, Data($1.utf8))) }
      try add("other_lang", targeting: alternatives, file: ZipFile("assets/i18n/text", Data()))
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
