#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  @Suite("Package inspection")
  struct PackageArchiveTests {
    // MARK: Valid packages

    @Test func readsAndStreamsAStandaloneAPK() throws {
      let internet = "android.permission.INTERNET"
      let apk = try makeAPK(
        version: 42,
        attributes: [("versionCodeMajor", .int(1)), ("versionName", .string("1.2.3"))],
        children: [
          Node("uses-sdk", [("minSdkVersion", .int(26)), ("targetSdkVersion", .int(35))]),
          Node("uses-permission", [("name", .string(internet))]),
          Node("uses-permission-sdk-23", [("name", .string(internet))]),
          Node("application", [("label", .string("Café"))]),
        ], abis: ["arm64-v8a"], deflated: true)
      try withFiles([("player.apk", apk)]) { urls in
        let archive = try PackageArchive(url: urls[0])
        let summary = archive.summary
        #expect(summary.format == .apk)
        #expect(summary.packageName == playerPackage)
        #expect(summary.label == "Café")
        #expect(summary.versionName == "1.2.3")
        #expect(summary.versionCode == 1 << 32 | 42)
        #expect(summary.minSdk == 26)
        #expect(summary.targetSdk == 35)
        #expect(summary.permissions == [internet])
        #expect(summary.nativeABIs == ["arm64-v8a"])
        #expect(summary.installBytes == UInt64(apk.count))
        #expect(summary.isInstallable)

        let part = try #require(summary.parts.first)
        #expect(summary.parts.count == 1)
        #expect(part.installName == "base.apk")
        #expect(try bytes(of: part, in: archive) == apk)
      }
    }

    @Test func nightModeAndDensityAreSeparateFromOtherResourceQualifiers() throws {
      var config = [UInt8](repeating: 0, count: 52)
      config[0] = UInt8(config.count)
      config[14] = 160
      config[29] = 0x20
      let night = try ResourceConfig(bytes: config, at: 0)
      #expect(night.night && night.density == 160 && !night.hasOtherQualifiers)

      // Set each byte independently, including both halves of mcc, mnc and the screen sizes.
      let offsets = [4, 5, 6, 7, 12, 13, 16, 17, 18, 20, 21, 22, 23, 28, 29, 30, 31, 32, 33, 34, 35, 48, 49]
      for offset in offsets {
        var qualified = config
        qualified[offset] |= 1
        #expect(try ResourceConfig(bytes: qualified, at: 0).hasOtherQualifiers, "Byte \(offset)")
      }
    }

    @Test func bundleUsesItsSplitsAndTheirTranslations() throws {
      let base = try makeAPK(
        children: [Node("application", [("label", .reference(labelID))])],
        files: [ZipFile("resources.arsc", resourceTable(label: "Player"))])
      let french = try makeAPK(
        split: "config.fr",
        files: [ZipFile("resources.arsc", resourceTable(label: "Lecteur", language: "fr"))])
      let arm64 = try makeAPK(split: "config.arm64_v8a", abis: ["arm64-v8a"])
      let bundle = try zip([
        ZipFile("standalones/standalone-x86.apk", try makeAPK(abis: ["x86"])),
        ZipFile("splits/base-fr.apk", french),
        ZipFile("splits/base-x86.apk", try makeAPK(split: "config.x86", abis: ["x86"])),
        ZipFile("splits/base-arm64_v8a.apk", arm64, deflated: true),
        ZipFile("splits/base-master.apk", base),
      ])
      try withFiles([("player.apks", bundle)]) { urls in
        let archive = try PackageArchive(url: urls[0], languages: ["fr-FR"])
        let summary = archive.summary
        #expect(summary.format == .apks)
        #expect(summary.label == "Lecteur")
        #expect(
          summary.parts.map(\.entryPath) == [
            "splits/base-master.apk", "splits/base-arm64_v8a.apk", "splits/base-fr.apk",
          ])
        #expect(summary.skippedSplits == ["config.x86"])
        #expect(summary.isInstallable)
        #expect(try summary.parts.map { try bytes(of: $0, in: archive) } == [base, arm64, french])

        #expect(try PackageArchive(url: urls[0], languages: ["de"]).summary.label == "Player")
      }
    }

    @Test func xapkListsDeclaredAPKsAndStreamsGameData() throws {
      let destination = "Android/obb/\(playerPackage)/main.7.\(playerPackage).obb"
      try withFiles([("player.xapk", try xapk(expansionPath: destination))]) { urls in
        let archive = try PackageArchive(url: urls[0])
        let summary = archive.summary
        #expect(summary.format == .xapk)
        #expect(summary.parts.map(\.entryPath) == ["player.apk"])
        #expect(
          summary.obbFiles == [OBBFile(entryPath: "main.obb", destination: destination, size: 5)])
        #expect(summary.obbBytes == 5)
        #expect(summary.isInstallable)
        let file = try #require(summary.obbFiles.first)
        #expect(file.name == "main.7.\(playerPackage).obb")
        var contents = Data()
        try archive.stream(file) { contents.append($0) }
        #expect(contents == Data("scene".utf8))
      }
    }

    @Test func acceptsCompressedGameDataWithoutAManifest() throws {
      let path = "Android/obb/\(playerPackage)/main.obb"
      let data = Data("scene".utf8)
      let bundle = try zip([
        ZipFile("base.apk", try makeAPK()), ZipFile(path, data, deflated: true),
      ])
      try withFiles([("player.xapk", bundle)]) { urls in
        let archive = try PackageArchive(url: urls[0])
        #expect(archive.summary.isInstallable)
        let file = try #require(archive.summary.obbFiles.first)
        var contents = Data()
        try archive.stream(file) { contents.append($0) }
        #expect(contents == data)
      }
    }

    @Test func readsLargeExpansionSizesWithoutInflatingThePayload() throws {
      let name = String(repeating: "é", count: 125) + "a.obb"
      let size = 3 << 30
      let bundle = try zip([
        ZipFile("base.apk", try makeAPK()),
        ZipFile(
          "Android/obb/\(playerPackage)/\(name)", Data([1]), deflated: true, claimedSize: size),
      ])
      try withFiles([("player.xapk", bundle)]) { urls in
        let archive = try PackageArchive(url: urls[0])
        let file = try #require(archive.summary.obbFiles.first)
        #expect(file.name == name)
        #expect(file.size == UInt64(size))
        // Only streaming can reveal that the payload is shorter than the directory claims.
        #expect(throws: PackageError.self) { try archive.stream(file) { _ in } }
      }
    }

    @Test func missingDeclaredExpansionNamesTheMissingEntry() throws {
      let manifest = #"{"expansions":[{"file":"missing.obb"}]}"#
      let bundle = try zip([
        ZipFile("manifest.json", Data(manifest.utf8)), ZipFile("base.apk", try makeAPK()),
        ZipFile("Android/obb/\(playerPackage)/other.obb", Data()),
      ])
      try withFiles([("player.xapk", bundle)]) { urls in
        #expect(throws: PackageError.missingEntry("missing.obb")) {
          try PackageArchive(url: urls[0])
        }
      }
    }

    @Test func rejectsDuplicateExpansionDestinations() throws {
      let manifest = """
        {"expansions":[
          {"file":"one","install_path":"Android/obb/\(playerPackage)/main.obb"},
          {"file":"two","install_path":"Android/obb/\(playerPackage)/main.obb"}
        ]}
        """
      let bundle = try zip([
        ZipFile("manifest.json", Data(manifest.utf8)), ZipFile("base.apk", try makeAPK()),
        ZipFile("one", Data()), ZipFile("two", Data()),
      ])
      try withFiles([("player.xapk", bundle)]) { urls in
        expectMalformed { try PackageArchive(url: urls[0]) }
      }
    }

    /// Android's shared storage ignores case, so the second file would replace the first.
    @Test func rejectsExpansionNamesThatDifferOnlyByCase() throws {
      let folder = "Android/obb/\(playerPackage)"
      let bundle = try zip([
        ZipFile("base.apk", try makeAPK()), ZipFile("\(folder)/main.obb", Data(count: 1)),
        ZipFile("\(folder)/Main.obb", Data(count: 2)),
      ])
      try withFiles([("player.xapk", bundle)]) { urls in
        expectMalformed { try PackageArchive(url: urls[0]) }
      }
    }

    @Test func refusesAnotherPackagesExpansionWithoutAManifest() throws {
      let bundle = try zip([
        ZipFile("base.apk", try makeAPK()), ZipFile("Android/obb/com.other/main.obb", Data()),
      ])
      try withFiles([("player.xapk", bundle)]) { urls in
        expectMalformed { try PackageArchive(url: urls[0]) }
      }
    }

    /// Android's shared storage finds these files under the usual spelling.
    @Test(arguments: [
      "Android/obb/\(playerPackage)/main.OBB", "android/obb/\(playerPackage)/main.obb",
      "ANDROID/Obb/COM.Example.Player/main.Obb",
    ])
    func acceptsGameDataInAnyCase(path: String) throws {
      let expected = OBBFile(
        entryPath: path, destination: "Android/obb/\(playerPackage)/main.obb", size: 4)
      let undeclared = try zip([
        ZipFile("base.apk", try makeAPK()), ZipFile(path, Data(count: 4)),
      ])
      let manifest = #"{"expansions":[{"file":"\#(path)"}]}"#
      let declared = try zip([
        ZipFile("manifest.json", Data(manifest.utf8)), ZipFile("base.apk", try makeAPK()),
        ZipFile(path, Data(count: 4)),
      ])
      try withFiles([("one.xapk", undeclared), ("two.xapk", declared)]) { urls in
        for url in urls {
          let summary = try PackageArchive(url: url).summary
          #expect(summary.obbFiles == [expected])
          #expect(summary.leftOut.isEmpty)
          #expect(summary.leftOutNotice == nil)
        }
      }
    }

    @Test func refusesAnotherPackagesExpansionInAnyCase() throws {
      let bundle = try zip([
        ZipFile("base.apk", try makeAPK()), ZipFile("android/OBB/com.other/main.OBB", Data()),
      ])
      try withFiles([("player.xapk", bundle)]) { urls in
        expectMalformed { try PackageArchive(url: urls[0]) }
      }
    }

    @Test func saysWhichFilesAreLeftOut() throws {
      let folder = "Android/obb/\(playerPackage)"
      let extras = [
        "\(folder)/readme.txt", "android/data/\(playerPackage)/files/level.bin", "extra/main.obb",
        "PATCH.OBB",
      ]
      let game = try zip(
        [
          ZipFile("base.apk", try makeAPK()), ZipFile("icon.png", Data()), ZipFile("\(folder)/", Data()),
          ZipFile("\(folder)/main.obb", Data(count: 1)),
        ] + extras.map { ZipFile($0, Data()) })
      let manifest = #"{"expansions":[{"file":"\#(folder)/main.obb"}]}"#
      let declared = try zip([
        ZipFile("manifest.json", Data(manifest.utf8)), ZipFile("base.apk", try makeAPK()),
        ZipFile("\(folder)/main.obb", Data()), ZipFile("\(folder)/patch.obb", Data()),
      ])
      // Only an XAPK describes where its game data goes.
      let other = try zip([
        ZipFile("base.apk", try makeAPK()), ZipFile("\(folder)/main.obb", Data()),
      ])
      try withFiles([("game.xapk", game), ("declared.xapk", declared), ("other.apks", other)]) {
        urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.obbFiles.map(\.name) == ["main.obb"])
        #expect(summary.leftOut == extras)
        let notice = try #require(summary.leftOutNotice)
        #expect(notice.contains("these files") && notice.contains("readme.txt"))
        #expect(notice.hasSuffix("extra/main.obb and 1 more."))

        let partial = try PackageArchive(url: urls[1]).summary
        #expect(partial.leftOut == ["\(folder)/patch.obb"])
        #expect(partial.leftOutNotice?.contains("this file") == true)
        #expect(try PackageArchive(url: urls[2]).summary.leftOut == ["\(folder)/main.obb"])
      }
    }

    @Test func onlyGameDataNeedsTheSignatureNotice() throws {
      let plain = try makeAPK()
      let game = try zip([
        ZipFile("base.apk", plain),
        ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 1)),
      ])
      try withFiles([("base.apk", plain), ("game.xapk", game)]) { urls in
        #expect(try PackageArchive(url: urls[0]).summary.gameDataNotice == nil)
        let notice = try PackageArchive(url: urls[1]).summary.gameDataNotice
        #expect(notice?.contains("No signature covers the game data") == true)
      }
    }

    // MARK: Split selection

    @Test(arguments: ["player.apk", "player.apkm"])
    func batchGroupsLooseSplitsWithTheirBase(name: String) throws {
      let arm64 = try makeAPK(split: "config.arm64_v8a", abis: ["arm64-v8a"])
      let base = try makeAPK()
      // Some configuration splits have no version code of their own.
      let x86 = try makeAPK(split: "config.x86", version: nil, abis: ["x86"])
      let files = [
        ("arm64.apk", arm64), (name, base), ("x86.apk", x86),
        ("other.apk", try makeAPK("com.example.other")),
      ]
      try withFiles(files) { urls in
        let results = PackageArchive.inspectBatch(urls)
        #expect(results.map { $0.url } == [urls[1], urls[3]])
        let archive = try #require(results.first).result.get()
        let summary = archive.summary
        #expect(
          summary.parts.map(\.installName) == ["base.apk", "split_config.arm64_v8a.apk"])
        #expect(summary.skippedSplits == ["config.x86"])
        #expect(summary.nativeABIs == ["arm64-v8a", "x86"])
        #expect(summary.isInstallable)
        #expect(try summary.parts.map { try bytes(of: $0, in: archive) } == [base, arm64])

        let skipped = APKPart(entryPath: nil, splitName: "config.x86", size: UInt64(x86.count))
        #expect(throws: PackageError.unselectedPart) { try bytes(of: skipped, in: archive) }
      }
    }

    @Test(arguments: ["base.apk", "base.apkm"])
    func batchRejectsSplitsWithoutAMatchingBase(name: String) throws {
      let files = [
        (name, try makeAPK(version: 7)),
        ("split.apk", try makeAPK(split: "config.arm64_v8a", version: 8, abis: ["arm64-v8a"])),
      ]
      try withFiles(files) { urls in
        let mixed = PackageArchive.inspectBatch(urls)
        #expect(mixed.map { $0.url } == urls)
        for item in mixed { expectMalformed { try item.result.get() } }

        let orphan = try #require(PackageArchive.inspectBatch([urls[1]]).first)
        #expect(throws: PackageError.noBaseAPK) { try orphan.result.get() }
      }
    }

    @Test(arguments: ["config.arm64_v8a", "config.fr"])
    func selectedSplitsWithoutAVersionUseZero(split: String) throws {
      let files = [
        ("base.apk", try makeAPK()), ("zero.apk", try makeAPK(version: 0)),
        ("split.apk", try makeAPK(split: split, version: nil)),
      ]
      try withFiles(files) { urls in
        let mismatch = PackageArchive.inspectBatch([urls[0], urls[2]])
        #expect(mismatch.count == 1)
        let result = try #require(mismatch.first).result
        expectMalformed { try result.get() }
        let zero = PackageArchive.inspectBatch([urls[1], urls[2]])
        let summary = try #require(zero.first).result.get().summary
        #expect(summary.parts.map(\.splitName) == [nil, split])
        #expect(summary.isInstallable)
      }
    }

    @Test func onlyMatchingLooseExpansionsBlockInstallation() throws {
      let main = "main.7.\(playerPackage).obb"
      let patch = "patch.7.\(playerPackage).obb"
      let files = [
        ("base.apk", try makeAPK()), (main, Data(count: 3)), (patch, Data(count: 5)),
        ("main.8.\(playerPackage).obb", Data(count: 11)),
      ]
      try withFiles(files) { urls in
        try withFiles([(main, Data(count: 13))]) { other in
          let results = PackageArchive.inspectBatch(urls + other)
          #expect(results.map(\.url) == [urls[0], urls[3], other[0]])
          let summary = try #require(results.first).result.get().summary
          #expect(summary.obbFiles.map(\.entryPath) == [main, patch])
          #expect(summary.obbBytes == 8)
          #expect(!summary.isInstallable)
          let unrelated = PackageArchive.inspectBatch([urls[0], urls[3], other[0]])
          #expect(try #require(unrelated.first).result.get().summary.isInstallable)
        }
      }
    }

    @Test(arguments: [false, true])
    func inPlaceEditsAbortBeforeTheLastChunk(duringTransfer: Bool) throws {
      let apk = try makeAPK(files: [ZipFile("assets/data", Data(count: ZipArchive.chunkSize))])
      try withFiles([("base.apk", apk)]) { urls in
        let url = urls[0]
        let archive = try PackageArchive(url: url)
        let part = try #require(archive.summary.parts.first)
        func rewrite() throws {
          var edited = apk
          edited[ZipArchive.chunkSize] ^= 1
          try edited.write(to: url)
          try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
        }
        if !duringTransfer { try rewrite() }
        var sent = 0
        #expect(throws: PackageError.self) {
          try archive.stream(part) { chunk in
            sent += chunk.count
            if duringTransfer { try rewrite() }
          }
        }
        #expect(sent == (duringTransfer ? ZipArchive.chunkSize : 0))
        #expect(sent < part.size)
      }
    }

    @Test func replacingThePathKeepsTheInspectedFileOpen() throws {
      let apk = try makeAPK()
      try withFiles([("base.apk", apk)]) { urls in
        let archive = try PackageArchive(url: urls[0])
        let part = try #require(archive.summary.parts.first)
        try makeAPK(version: 8).write(to: urls[0], options: .atomic)
        #expect(try bytes(of: part, in: archive) == apk)
      }
    }

    @Test func aBadOuterChecksumWithholdsTheLastAPKChunk() throws {
      let asset = Data("unchanged asset".utf8)
      let apk = try makeAPK(files: [ZipFile("assets/data", Data(count: ZipArchive.chunkSize) + asset)])
      var bundle = try zip([ZipFile("base.apk", apk)])
      let range = try #require(bundle.range(of: asset))
      bundle[range.lowerBound] ^= 1
      try withFiles([("bundle.apks", bundle)]) { urls in
        let archive = try PackageArchive(url: urls[0])
        let part = try #require(archive.summary.parts.first)
        var sent = 0
        #expect(throws: PackageError.checksumMismatch("base.apk")) {
          try archive.stream(part) { sent += $0.count }
        }
        #expect(sent == ZipArchive.chunkSize)
        #expect(sent < part.size)
      }
    }

    @Test func requiredSplitTypesMustComeFromAnInstalledSplit() throws {
      let files = [
        (
          "base.apk",
          try makeAPK(attributes: [
            ("isSplitRequired", .bool(true)), ("requiredSplitTypes", .string("base__abi")),
          ])
        ),
        ("arm64.apk", try abiSplit("arm64-v8a")),
        ("x86.apk", try abiSplit("x86")),
      ]
      try withFiles(files) { urls in
        let baseOnly = try issues([urls[0]])
        let withArm64 = try issues([urls[0], urls[1]])
        let withX86 = try issues([urls[0], urls[2]])
        #expect(baseOnly == [.missingRequiredSplits])
        #expect(withArm64.isEmpty)
        #expect(withX86 == [.noArm64Code(abis: ["x86"]), .missingRequiredSplits])
      }
    }

    // MARK: Guest compatibility

    @Test(arguments: [21, 23, 24, 25, 35])
    func checksTheTargetSeparatelyFromTheMinimum(target: Int) throws {
      let base = try makeAPK(children: [
        Node("uses-sdk", [("minSdkVersion", .int(21)), ("targetSdkVersion", .int(target))])
      ])
      try withFiles([("base.apk", base)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.minSdk == 21 && summary.targetSdk == target)
        #expect(summary.isInstallable == (target >= 24))
        #expect(summary.compatibility(forSDK: 33).isEmpty)
        #expect(summary.compatibility(forSDK: 37) == summary.compatibility)
        if target < 24 {
          let issue = try #require(summary.compatibility.first)
          #expect(issue.isBlocking && issue.message.contains("API \(target)"))
          #expect(issue.message.contains("API 24"))
        }
      }
    }

    @Test(arguments: [23, 24])
    func omittedTargetUsesOnlyTheBaseMinimum(minimum: Int) throws {
      let base = try makeAPK(children: [Node("uses-sdk", [("minSdkVersion", .int(minimum))])])
      let split = try makeAPK(split: "maps", children: [
        Node("uses-sdk", [("minSdkVersion", .int(32)), ("targetSdkVersion", .int(35))])
      ])
      let archive = try zip([ZipFile("base.apk", base), ZipFile("maps.apk", split)])
      try withFiles([("maps.apks", archive)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.parts.count == 2 && summary.minSdk == 32)
        #expect(summary.targetSdk == nil)
        #expect(summary.isInstallable == (minimum >= 24))
        #expect(summary.compatibility(forSDK: 31) == [.requiresNewerAndroid(minSdk: 32, available: 31)])
      }
    }

    @Test(arguments: [false, true])
    func missingSDKDeclarationDoesNotPassTheTargetCheck(emptyTag: Bool) throws {
      let children = emptyTag ? [Node("uses-sdk")] : []
      let xml = binaryXML(Node("manifest", [("package", .string(playerPackage))], children))
      let apk = try zip([ZipFile("AndroidManifest.xml", xml)])
      try withFiles([("player.apk", apk)]) { urls in
        let summary = try PackageArchive(url: urls[0], guestSDK: 33).summary
        #expect(summary.minSdk == nil && summary.targetSdk == nil && summary.isInstallable)
        let issue = try #require(summary.compatibility(forSDK: 37).first)
        #expect(issue == .targetTooOld(target: emptyTag ? 1 : 0, minimum: 24))
        #expect(issue.isBlocking && issue.message.contains("API 24"))
        #expect(!issue.message.contains("API 0"))
      }
    }

    @Test(arguments: [245, 246])
    func checksTheGeneratedSplitFileNameBeforeTransfer(length: Int) throws {
      let name = String(repeating: "s", count: length)
      let bundle = try zip([
        ZipFile("base.apk", try makeAPK()),
        ZipFile("feature.apk", try makeAPK(split: name)),
      ])
      try withFiles([("player.apks", bundle)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.parts.last?.installName == "split_\(name).apk")
        #expect(summary.isInstallable == (length == 245))
        #expect(summary.compatibility(forSDK: 38) == summary.compatibility)
        if length == 246 {
          let issue = try #require(summary.compatibility.first)
          #expect(issue == .splitNameTooLong && issue.isBlocking)
          #expect(
            issue.message == "A split APK name is too long to install. Android limits the full file name to 255 bytes.")
        }
      }
    }

    @Test func oversizedSkippedSplitDoesNotBlockInstallation() throws {
      let feature = String(repeating: "s", count: 235)
      let skipped = feature + ".config.x86"
      let bundle = try zip([
        ZipFile("base.apk", try makeAPK()),
        ZipFile("feature.apk", try makeAPK(split: feature, abis: ["arm64-v8a"])),
        ZipFile("x86.apk", try makeAPK(split: skipped, abis: ["x86"])),
      ])
      try withFiles([("player.apks", bundle)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.skippedSplits == [skipped])
        #expect(summary.isInstallable)
      }
    }

    @Test(arguments: [222, 223, 224, 255])
    func inspectsPackageNamesBeyondTheGuestInstallLimit(length: Int) throws {
      let name = "a." + String(repeating: "b", count: length - 2)
      let apk = try makeAPK(name)
      try withFiles([("player.apk", apk)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.packageName == name)
        #expect(summary.isInstallable == (length <= 223))
        #expect(summary.compatibility(forSDK: 38) == summary.compatibility)
        if length > 223 {
          let issue = try #require(summary.compatibility.first)
          #expect(issue == .packageNameTooLong && issue.isBlocking)
          #expect(
            issue.message == "This package name is too long to install. Android accepts up to 223 characters.")
        } else {
          #expect(summary.compatibility.isEmpty)
        }
      }
    }

    @Test(
      arguments: [
        ([], true), (["arm64-v8a", "x86_64"], true), (["armeabi-v7a", "x86_64"], false),
      ] as [([String], Bool)])
    func nativeCodeNeedsAnArm64Library(abis: [String], runs: Bool) throws {
      try withFiles([("player.apk", try makeAPK(abis: abis))]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.compatibility == (runs ? [] : [.noArm64Code(abis: abis)]))
        #expect(summary.isInstallable == runs)
      }
    }

    @Test(arguments: ["ffmpeg", "libc++_shared.so.1", "wrap.sh", "tool+,-.=_9"])
    func x86ToolsAndVersionedLibrariesNeedAnArm64Build(name: String) throws {
      let apk = try makeAPK(files: [ZipFile("lib/x86/\(name)", Data([1]))])
      try withFiles([("player.apk", apk)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.nativeABIs == ["x86"])
        #expect(summary.compatibility(forSDK: 37) == [.noArm64Code(abis: ["x86"])])
        #expect(!summary.isInstallable)
      }
    }

    @Test func nativePathFitsExactlyWithItsTerminator() throws {
      let prefix = "lib/x86/"
      let path = prefix + String(repeating: "a", count: 4095 - prefix.utf8.count)
      let apk = try makeAPK(files: [ZipFile(path, Data([1]))])
      try withFiles([("player.apk", apk)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.nativeABIs == ["x86"])
      }
    }

    @Test func arm64ExecutableMatchesInLooseAndBundledSplits() throws {
      let base = try makeAPK(attributes: [("isSplitRequired", .bool(true))])
      let arm64 = try makeAPK(
        split: "config.arm64_v8a", files: [ZipFile("lib/arm64-v8a/ffmpeg", Data([1]))])
      let x86 = try makeAPK(
        split: "config.x86_64", files: [ZipFile("lib/x86_64/ffmpeg", Data([2]))])
      let bundle = try zip([
        ZipFile("base.apk", base), ZipFile("arm64.apk", arm64), ZipFile("x86.apk", x86),
      ])
      try withFiles([
        ("x86.apk", x86), ("base.apk", base), ("arm64.apk", arm64), ("player.apks", bundle),
      ]) { urls in
        let results = PackageArchive.inspectBatch(urls)
        #expect(results.count == 2)
        for item in results {
          let archive = try item.result.get()
          let summary = archive.summary
          #expect(summary.nativeABIs == ["arm64-v8a", "x86_64"])
          #expect(summary.skippedSplits == ["config.x86_64"])
          #expect(summary.isInstallable)
          #expect(try summary.parts.map { try bytes(of: $0, in: archive) } == [base, arm64])
        }
      }
    }

    @Test func ignoresPathsAndroidSkipsWhenChoosingAnABI() throws {
      let prefix = "lib/x86/"
      let paths = [
        "lib/x86/short", "lib/x86_64/", "lib/x86_64/my tool", "lib/x86_64/tools/ffmpeg",
        "assets/lib/x86_64/ffmpeg", "lib/x86/naïve-tool",
        prefix + String(repeating: "a", count: 4096 - prefix.utf8.count),
      ]
      let apk = try makeAPK(files: paths.map { ZipFile($0, Data()) })
      try withFiles([("player.apk", apk)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.nativeABIs.isEmpty)
        #expect(summary.isInstallable)
      }
    }

    @Test func featureModulesNeedTheirOwnArm64Libraries() throws {
      let files = [
        ("base.apk", try makeAPK(abis: ["arm64-v8a"])),
        (
          "camera.apk",
          try makeAPK(
            split: "camera", attributes: [("isFeatureSplit", .bool(true))], abis: ["x86"])
        ),
        (
          "camera-arm64.apk",
          try makeAPK(
            split: "camera.config.arm64_v8a",
            attributes: [("configForSplit", .string("camera"))], abis: ["arm64-v8a"])
        ),
      ]
      try withFiles(files) { urls in
        let withX86 = try issues(Array(urls.prefix(2)))
        let withArm64 = try issues(urls)
        #expect(withX86 == [.noArm64Code(abis: ["x86"])])
        #expect(withArm64.isEmpty)
      }
    }

    @Test func recheckingTheGuestVersionKeepsOtherIssues() throws {
      let apk = try makeAPK(
        attributes: [("isSplitRequired", .bool(true))],
        children: [Node("uses-sdk", [("minSdkVersion", .int(38))])])
      try withFiles([("player.apk", apk)]) { urls in
        let summary = try PackageArchive(url: urls[0], guestSDK: 37).summary
        #expect(
          summary.compatibility == [
            .missingRequiredSplits, .requiresNewerAndroid(minSdk: 38, available: 37),
          ])
        #expect(summary.compatibility(forSDK: 38) == [.missingRequiredSplits])
      }
    }

    // MARK: Malformed input

    enum HeaderDamage: CaseIterable {
      case signature, size, truncated
    }

    @Test(arguments: HeaderDamage.allCases, [true, false])
    func rejectsDamagedGameDataAtInspection(damage: HeaderDamage, declared: Bool) throws {
      let path = "Android/obb/\(playerPackage)/main.obb"
      var bundle: Data
      if declared {
        bundle = try xapk(expansionPath: path)
      } else {
        bundle = try zip([ZipFile("base.apk", try makeAPK()), ZipFile(path, Data("scene".utf8))])
      }
      let archive = try ZipArchive(data: bundle)
      let entry = try #require(archive.entry(declared ? "main.obb" : path))
      let offset = Int(entry.localHeaderOffset)
      switch damage {
      case .signature: bundle[offset] ^= 1
      case .size: bundle[offset + 22] ^= 1  // Uncompressed size
      case .truncated:
        // The local extra field leaves the payload one byte short of its declared size.
        bundle[offset + 28] = 1
      }
      try withFiles([("player.xapk", bundle)]) { urls in
        #expect(throws: PackageError.malformed("The game data in this file is damaged.")) {
          try PackageArchive(url: urls[0])
        }
      }
    }

    enum Damage: CaseIterable {
      case plainText, truncated, noManifest, changedManifest, encrypted, unknownCompression
    }

    @Test(arguments: Damage.allCases)
    func damagedArchivesReportTheirCause(damage: Damage) throws {
      var apk = try makeAPK()
      let manifest = try #require(apk.range(of: Data("AndroidManifest.xml".utf8))).upperBound
      let directory = try #require(apk.range(of: Data([0x50, 0x4B, 0x01, 0x02]))).lowerBound
      let expected: PackageError
      switch damage {
      case .plainText:
        apk = Data("This is a web page, saved with the wrong extension.".utf8)
        expected = .unknownFormat
      case .truncated:
        apk.removeLast()
        expected = .unknownFormat
      case .noManifest:
        apk = try zip([ZipFile("classes.dex", Data())])
        expected = .unknownFormat
      case .changedManifest:
        apk[manifest + 20] ^= 1
        expected = .checksumMismatch("AndroidManifest.xml")
      case .encrypted:
        apk[directory + 8] |= 1
        expected = .encrypted
      case .unknownCompression:
        apk[directory + 10] = 12
        expected = .unsupportedCompression(12)
      }
      try withFiles([("player.apk", apk)]) { urls in
        #expect(throws: expected) { try PackageArchive(url: urls[0]) }
      }
    }

    @Test func colonsInFileNamesAreAccepted() throws {
      // The shape of two names in F-Droid's own APK.
      let names = [
        "META-INF/org.example.app.libs:download.kotlin_module",
        "META-INF/org.example.app.libs:index.kotlin_module",
      ]
      let apk = try makeAPK("com.example.player", files: names.map { ZipFile($0, Data()) })
      try withFiles([("player.apk", apk)]) { urls in
        let package = try PackageArchive(url: urls[0]).summary.packageName
        #expect(package == "com.example.player")
      }
    }

    @Test(arguments: [
      ["../evil"], ["/evil"], ["lib\\evil"], ["lib:/../evil"], ["/lib:evil"], ["lib:evil\0"],
      ["classes.dex", "classes.dex"],
    ])
    func unsafeOrDuplicateZIPPathsAreRejected(paths: [String]) throws {
      let apk = try makeAPK(files: paths.map { ZipFile($0, Data()) })
      try withFiles([("player.apk", apk)]) { urls in
        expectMalformed { try PackageArchive(url: urls[0]) }
      }
    }

    @Test(arguments: ["com.example.\u{212A}elvin", "com.example.café"])
    func rejectsNonASCIIPackageNames(_ name: String) throws {
      let apk = try makeAPK(name)
      try withFiles([("player.apk", apk)]) { urls in
        #expect(throws: PackageError.malformed("Invalid package name or manifest root.")) {
          try PackageArchive(url: urls[0])
        }
      }
    }

    @Test func invalidManifestIdentitiesAreRejected() throws {
      let files = [
        ("package.apk", try makeAPK("player")),
        ("path.apk", try makeAPK("com.example/../player")),
        ("split.apk", try makeAPK(split: "../config.x86")),
        ("version.apk", try makeAPK(version: -1)),
      ]
      try withFiles(files) { urls in
        for url in urls { expectMalformed { try PackageArchive(url: url) } }
      }
    }

    @Test(arguments: [
      "Android/obb/com.example.other/main.obb",
      "Android/obb/\(playerPackage)/.obb",
      "Android/obb/\(playerPackage)/sub/main.obb",
      "Android/obb/\(playerPackage)/" + String(repeating: "é", count: 126) + ".obb",
      "Android/obb/\(playerPackage)/../main.obb",
      "/Android/obb/\(playerPackage)/main.obb",
    ])
    func expansionsCannotLeaveTheirPackageDirectory(path: String) throws {
      try withFiles([("player.xapk", try xapk(expansionPath: path))]) { urls in
        expectMalformed { try PackageArchive(url: urls[0]) }
      }
    }

    @Test func truncatedBinaryXMLNeverParses() throws {
      let document = binaryXML(
        Node("manifest", [("versionCode", .int(7))], [Node("application")]))
      #expect(try BinaryXML.parse(document).children.map(\.name) == ["application"])
      for count in 8..<document.count {
        // Correct the declared length so parsing reaches the damaged chunk.
        var length = Data()
        length.append32(count)
        var truncated = Data(document.prefix(count))
        truncated.replaceSubrange(4..<8, with: length)
        #expect(throws: PackageError.self, "\(count) bytes") { try BinaryXML.parse(truncated) }
      }
    }

    /// The ZIP fixtures use the parser's CRC-32, so check it against the standard test vector.
    @Test func checksumMatchesTheStandardVector() {
      #expect(CRC32.checksum(Data("123456789".utf8)) == 0xCBF4_3926)
    }
  }

  private func abiSplit(_ abi: String) throws -> Data {
    try makeAPK(
      split: "config.\(abi.replacingOccurrences(of: "-", with: "_"))",
      attributes: [("splitTypes", .string("base__abi"))], abis: [abi])
  }

  /// Includes a second base APK that the XAPK manifest leaves out.
  private func xapk(expansionPath: String) throws -> Data {
    let manifest = """
      {
        "package_name": "\(playerPackage)",
        "split_apks": [{"id": "base", "file": "player.apk"}],
        "expansions": [{"file": "main.obb", "install_path": "\(expansionPath)"}]
      }
      """
    return try zip([
      ZipFile("manifest.json", Data(manifest.utf8)),
      ZipFile("player.apk", try makeAPK()),
      ZipFile("undeclared.apk", try makeAPK()),
      ZipFile("main.obb", Data("scene".utf8)),
    ])
  }

  private func issues(_ urls: [URL]) throws -> [CompatibilityIssue] {
    let results = PackageArchive.inspectBatch(urls)
    #expect(results.count == 1)
    return try #require(results.first).result.get().summary.compatibility
  }

  private func bytes(of part: APKPart, in archive: PackageArchive) throws -> Data {
    var data = Data()
    try archive.stream(part) { data.append($0) }
    return data
  }

  private func expectMalformed<T>(
    sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> T
  ) {
    do {
      _ = try body()
      Issue.record("Expected a malformed package error.", sourceLocation: sourceLocation)
    } catch PackageError.malformed {
    } catch {
      Issue.record(error, sourceLocation: sourceLocation)
    }
  }
#endif
