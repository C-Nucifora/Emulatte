#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  @Suite("Bundletool asset packs")
  struct AssetPackTests {
    @Test func streamsInstallTimeSliceAndIgnoresStandalone() throws {
      let slice = try makeAPK(
        split: "levels", attributes: [("isFeatureSplit", .bool(true))],
        files: [ZipFile("assets/level.dat", Data([0, 255, 42]))])
      try withBundle(toc(("levels", .installTime, [levels])), [
        ZipFile("standalones/standalone.apk", try makeAPK()),
        ZipFile(levels, slice, deflated: true),
      ]) { url in
        let archive = try PackageArchive(url: url)
        let summary = archive.summary
        #expect(summary.isInstallable)
        #expect(summary.parts.map(\.entryPath) == [base, levels])
        let part = try #require(summary.parts.last)
        #expect(part.splitName == "levels")
        var bytes = Data()
        try archive.stream(part) { bytes.append($0) }
        #expect(bytes == slice)
      }
    }

    @Test func onDemandPackBlocksInstallationAlongsideInstallTimePack() throws {
      let table = toc(("levels", .installTime, [levels]), ("voices", .onDemand, [voices]))
      try withBundle(table, [
        ZipFile(levels, try makeAPK(split: "levels")),
        ZipFile(voices, try makeAPK(split: "voices", version: nil)),
      ]) { url in
        let summary = try PackageArchive(url: url).summary
        #expect(summary.parts.map(\.entryPath) == [base, levels])
        try expectUnsupported(summary, names: ["voices"])
      }
    }

    @Test(arguments: [Delivery.unknown, .onDemand, .fastFollow], [nil, 7] as [Int?])
    func unsupportedDeliveryBlocksInstallation(delivery: Delivery, version: Int?) throws {
      let slice = try makeAPK(split: "voices", version: version)
      try withBundle(toc(("voices", delivery, [voices])), [ZipFile(voices, slice)]) { url in
        let summary = try PackageArchive(url: url).summary
        #expect(summary.parts.map(\.entryPath) == [base])
        try expectUnsupported(summary, names: ["voices"])
      }
    }

    @Test(arguments: [false, true])
    func configurationSlicesBlockTheWholePack(includeMaster: Bool) throws {
      let master = "asset-slices/textures-master.apk"
      let astc = "asset-slices/textures-astc.apk"
      let config = try makeAPK(
        split: "textures.config.astc", attributes: [("configForSplit", .string("textures"))])
      var files = [ZipFile(astc, config)]
      if includeMaster { files.append(ZipFile(master, try makeAPK(split: "textures"))) }
      let table = toc(
        ("textures", .installTime, files.map(\.path)), ("levels", .fastFollow, [levels]))
      files.append(ZipFile(levels, try makeAPK(split: "levels")))
      try withBundle(table, files) { url in
        let summary = try PackageArchive(url: url).summary
        #expect(summary.parts.map(\.entryPath) == [base])
        try expectUnsupported(summary, names: ["levels", "textures"])
      }
    }

    @Test func conditionalPackBlocksInstallation() throws {
      let table = toc(("levels", .installTime, [levels]), conditional: ["levels"])
      try withBundle(table, [ZipFile(levels, try makeAPK(split: "levels"))]) { url in
        let summary = try PackageArchive(url: url).summary
        #expect(summary.parts.map(\.entryPath) == [base])
        try expectUnsupported(summary, names: ["levels"])
      }
    }

    /// A device-specific build can leave out the slices holding a pack's textures.
    @Test func mainSliceWithoutItsRequiredSlicesBlocksInstallation() throws {
      let marker = Node(
        "meta-data",
        [("name", .string("com.android.vending.splits.required")), ("value", .bool(true))])
      let slice = try makeAPK(split: "levels", children: [Node("application", [], [marker])])
      try withBundle(toc(("levels", .installTime, [levels])), [ZipFile(levels, slice)]) { url in
        let summary = try PackageArchive(url: url).summary
        #expect(summary.parts.map(\.entryPath) == [base])
        try expectUnsupported(summary, names: ["levels"])
      }
    }

    @Test func assetPackDoesNotReplaceARequiredSplit() throws {
      let bundle = try zip([
        ZipFile(base, try makeAPK(attributes: [("isSplitRequired", .bool(true))])),
        ZipFile(levels, try makeAPK(split: "levels")),
        ZipFile("toc.pb", toc(("levels", .installTime, [levels]))),
      ])
      try withFiles([("player.apks", bundle)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.compatibility == [.missingRequiredSplits])
      }
    }

    @Test(arguments: ["universal.apk", "standalones/standalone.apk"])
    func assetPacksNeedTheSplitAPKs(path: String) throws {
      let bundle = try zip([
        ZipFile(path, try makeAPK()),
        ZipFile(levels, try makeAPK(split: "levels")),
        ZipFile("toc.pb", toc(("levels", .installTime, [levels]))),
      ])
      try withFiles([("player.apks", bundle)]) { expectMalformed($0[0]) }
    }

    @Test func splitsWithoutAssetPacksNeedNoTable() throws {
      let french = "splits/base-fr.apk"
      try withBundle(nil, [ZipFile(french, try makeAPK(split: "config.fr"))]) { url in
        let summary = try PackageArchive(url: url).summary
        #expect(summary.format == .apks)
        #expect(summary.isInstallable)
        #expect(summary.parts.map(\.entryPath) == [base, french])
      }
    }

    @Test func missingTableOrSliceReportsItsPath() throws {
      try withBundle(nil, [ZipFile(levels, try makeAPK(split: "levels"))]) { url in
        #expect(throws: PackageError.missingEntry("toc.pb")) { try PackageArchive(url: url) }
      }
      try withBundle(toc(("levels", .installTime, [levels])), []) { url in
        #expect(throws: PackageError.missingEntry(levels)) { try PackageArchive(url: url) }
      }
    }

    enum Damage: CaseIterable {
      case invalidTag, truncated, unlistedSlice, duplicateName, duplicatePath, sharedPath
      case secondBase
    }

    @Test(arguments: Damage.allCases)
    func rejectsMalformedBundles(damage: Damage) throws {
      var table = toc(("levels", .installTime, [levels]))
      var files = [ZipFile(levels, try makeAPK(split: "levels"))]
      switch damage {
      case .invalidTag:
        table.append(0)
      case .truncated:
        table.removeLast()
      case .unlistedSlice:
        files.append(ZipFile(voices, try makeAPK(split: "voices")))
      case .duplicateName:
        let other = "asset-slices/levels-other.apk"
        table = toc(("levels", .onDemand, [levels]), ("levels", .onDemand, [other]))
        files.append(ZipFile(other, try makeAPK(split: "levels")))
      case .duplicatePath:
        table = toc(("levels", .onDemand, [levels, levels]))
      case .sharedPath:
        table = toc(("levels", .onDemand, [levels]), ("voices", .onDemand, [levels]))
      case .secondBase:
        files.append(ZipFile("splits/base-other.apk", try makeAPK()))
      }
      try withBundle(table, files, expectMalformed)
    }

    @Test(
      arguments: [
        ("com.example.other", "levels", 7), (playerPackage, "levels", 8),
        (playerPackage, "levels", nil), (playerPackage, "other", 7), (playerPackage, nil, 7),
      ] as [(String, String?, Int?)])
    func rejectsMismatchedInstallTimeSlice(package: String, split: String?, version: Int?) throws {
      let slice = try makeAPK(package, split: split, version: version)
      let table = toc(("levels", .installTime, [levels]))
      try withBundle(table, [ZipFile(levels, slice)], expectMalformed)
    }
  }

  private let base = "splits/base-master.apk"
  private let levels = "asset-slices/levels-master.apk"
  private let voices = "asset-slices/voices-master.apk"

  private func withBundle(
    _ table: Data?, _ files: [ZipFile], _ test: (URL) throws -> Void
  ) throws {
    var entries = [ZipFile(base, try makeAPK())] + files
    if let table { entries.append(ZipFile("toc.pb", table)) }
    try withFiles([("player.apks", try zip(entries))]) { try test($0[0]) }
  }

  private func expectUnsupported(_ summary: PackageSummary, names: [String]) throws {
    #expect(!summary.isInstallable)
    #expect(summary.compatibility == [.unsupportedAssetPacks(names: names)])
    let issue = try #require(summary.compatibility.first)
    for name in names { #expect(issue.message.contains(name)) }
  }

  private func expectMalformed(_ url: URL) {
    do {
      _ = try PackageArchive(url: url)
      Issue.record("Expected a malformed package error.")
    } catch PackageError.malformed {
    } catch {
      Issue.record(error)
    }
  }

  enum Delivery: UInt8 {
    case unknown = 0, installTime = 1, onDemand = 2, fastFollow = 3
  }

  /// Encode only the BuildApksResult fields used by these fixtures.
  /// Field numbers are from commands.proto in bundletool 1.18.3.
  private func toc(
    _ packs: (String, Delivery, [String])..., conditional: Set<String> = []
  ) -> Data {
    func field(_ number: UInt8, _ bytes: Data) -> Data {
      var result = Data([number << 3 | 2])
      var length = bytes.count
      while length >= 128 {
        result.append(UInt8(length & 127) | 128)
        length >>= 7
      }
      result.append(UInt8(length))
      result.append(bytes)
      return result
    }

    var result = Data()
    for (name, delivery, paths) in packs {
      var metadata = field(1, Data(name.utf8))
      metadata.append(field(3, Data()))  // instant_metadata
      // Protocol buffers leave out zero values.
      if delivery != .unknown { metadata.append(contentsOf: [4 << 3, delivery.rawValue]) }
      // targeting.user_countries_targeting.country_codes, or bundletool's empty message
      let countries = field(1, field(1, Data("AU".utf8)))
      metadata.append(field(6, conditional.contains(name) ? countries : Data()))
      var set = field(1, metadata)
      for path in paths {
        let description = field(2, Data(path.utf8))
        set.append(field(2, description))
      }
      result.append(field(3, set))
    }
    return result
  }
#endif
