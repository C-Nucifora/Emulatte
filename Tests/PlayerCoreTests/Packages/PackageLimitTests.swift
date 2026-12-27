#if canImport(APKInspector)
  import Foundation
  #if canImport(ImageIO)
    import CoreGraphics
    import ImageIO
  #endif
  import Testing

  @testable import APKInspector

  @Suite("Package inspection limits", .timeLimit(.minutes(1)), .offSwiftThreads)
  struct PackageLimitTests {
    // MARK: Memory

    @Test func aManifestThatExpandsPastItsLimitIsRejected() throws {
      let bytes = Data(count: Int(PackageLimits.manifestBytes) + 1)
      let bomb = try zip([ZipFile("AndroidManifest.xml", bytes, deflated: true)])
      #expect(bomb.count < 16 << 10)
      try expect(
        .entryTooLarge("AndroidManifest.xml", PackageLimits.manifestBytes + 1), opening: bomb)
    }

    @Test func aResourceTableThatClaimsTooMuchMemoryIsRejected() throws {
      let size = PackageLimits.resourceTableBytes + 1
      let apk = try makeAPK(files: [
        ZipFile("resources.arsc", Data(count: 16), deflated: true, claimedSize: Int(size))
      ])
      try expect(.entryTooLarge("resources.arsc", size), opening: apk)
    }

    @Test(arguments: ["manifest.json", "toc.pb"])
    func bundleMetadataThatClaimsTooMuchMemoryIsRejected(name: String) throws {
      let size = PackageLimits.metadataBytes + 1
      let bundle = try zip([
        ZipFile(name, Data(count: 16), deflated: true, claimedSize: Int(size)),
        ZipFile("base.apk", try makeAPK()),
      ])
      try expect(.entryTooLarge(name, size), opening: bundle)
    }

    @Test func limitsAddUpAcrossTheAPKsInABundle() throws {
      // Each manifest fits on its own. Whitespace after the XML is a chunk type we skip.
      let count = Int(PackageLimits.memoryBytes / PackageLimits.manifestBytes) + 1
      let bundle = try zip(
        try (0..<count).map { index in
          let apk = try zip([
            ZipFile(
              "AndroidManifest.xml",
              padded(
                Node(
                  "manifest",
                  [("package", .string(playerPackage)), ("versionCode", .int(7))]
                    + (index == 0 ? [] : [("split", .string("feature\(index)"))])),
                to: Int(PackageLimits.manifestBytes)), deflated: true)
          ])
          return ZipFile("\(index).apk", apk)
        })
      #expect(bundle.count < 1 << 20)
      try expectTooLarge(opening: bundle)
    }

    @Test func overlappingStringsCannotMultiplyAManifest() throws {
      let document = overlappingStrings(count: 8192)
      #expect(document.count < 1 << 20)
      expectTooLarge { try BinaryXML.parse(document) }
    }

    @Test func readsEmptyAndMultilingualUTF16StringsFromTheSamePool() throws {
      let strings = ["", "Café", "計算機", "🌴"]
      var pool = try StringPool(chunk: Array(stringPool(strings, utf8: false)))
      let budget = InspectionBudget()
      for (index, text) in strings.enumerated() {
        #expect(try pool.string(UInt32(index), budget) == text)
      }
    }

    @Test func theUTF16TerminatorMustFitInsideTheStringData() throws {
      // Two code units leave no padding after the terminator.
      let bytes = Array(stringPool(["ab"], utf8: false))
      var exact = try StringPool(chunk: bytes)
      #expect(try exact.string(0, InspectionBudget()) == "ab")

      var unterminated = bytes
      unterminated[bytes.count - 1] = 1
      var invalid = try StringPool(chunk: unterminated)
      #expect(try invalid.string(0, InspectionBudget()) == nil)

      // The two zero bytes are still readable, but belong to the style data.
      var styled = bytes
      styled[24] = UInt8(bytes.count - 2)
      var short = try StringPool(chunk: styled)
      #expect(try short.string(0, InspectionBudget()) == nil)
    }

    @Test func ordinaryManifestsWithRepeatedStringsStillParse() throws {
      let permissions = (0..<5000).map {
        Node("uses-permission", [("name", .string("com.example.permission.\($0 % 50)"))])
      }
      let root = try BinaryXML.parse(binaryXML(Node("manifest", [], permissions)))
      #expect(root.children.count == 5000)
    }

    // MARK: Archives inside a bundle

    @Test func aBundleWithTooManyAPKsIsRejected() throws {
      let splits = try (0..<PackageLimits.nestedArchives).map {
        ZipFile("feature\($0).apk", try makeAPK(split: "feature\($0)"))
      }
      let bundle = try zip([ZipFile("base.apk", try makeAPK())] + splits)
      try expectTooLarge(opening: bundle)
    }

    @Test(arguments: [(PackageLimits.expansionFiles, true), (PackageLimits.expansionFiles + 1, false)])
    func anXAPKCannotListEndlessGameData(count: Int, opens: Bool) throws {
      let data = (0..<count).map { ZipFile("Android/obb/\(playerPackage)/\($0).obb", Data()) }
      let bundle = try zip([ZipFile("base.apk", try makeAPK())] + data)
      try withFiles([("game.xapk", bundle)]) { urls in
        if opens {
          let summary = try PackageArchive(url: urls[0]).summary
          #expect(summary.obbFiles.count == count)
        } else {
          expectTooLarge { try PackageArchive(url: urls[0]) }
        }
      }
    }

    @Test func compressedAPKsShareOneTemporaryFile() throws {
      let base = try makeAPK()
      let split = try makeAPK(split: "config.fr")
      let outer = try ZipArchive(
        data: zip([
          ZipFile("base.apk", base, deflated: true), ZipFile("fr.apk", split, deflated: true),
        ]))
      let nested = try outer.entries.map { try outer.nestedArchive($0) }
      let windows = try nested.map { try #require($0.source as? WindowSource) }
      let files = try windows.map { try #require($0.base as? SpoolFile) }
      #expect(files[0] === files[1])
      #expect(try windows.map { Data(try $0.read(at: 0, count: Int($0.size))) } == [base, split])
    }

    @Test func compressedAPKsCannotFillTheDisk() throws {
      let apk = try makeAPK(files: [ZipFile("assets/data", Data(count: 1 << 20))])
      let bundle = try zip([
        ZipFile("base.apk", apk, deflated: true), ZipFile("other.apk", apk, deflated: true),
      ])
      // Room for one of the two.
      let budget = InspectionBudget(freeSpace: { UInt64(apk.count) * 3 })
      let outer = try ZipArchive(source: MemorySource(bytes: [UInt8](bundle)), budget: budget)
      let first = try outer.nestedArchive(outer.entries[0])
      #expect(first.entries.count == 2)
      expectTooLarge { try outer.nestedArchive(outer.entries[1]) }
    }

    @Test func unknownFreeSpaceIsRefusedForWhatItIs() throws {
      let bundle = try zip([ZipFile("base.apk", try makeAPK(), deflated: true)])
      let budget = InspectionBudget(freeSpace: { nil })
      let outer = try ZipArchive(source: MemorySource(bytes: [UInt8](bundle)), budget: budget)
      #expect(throws: PackageError.freeSpaceUnknown) { try outer.nestedArchive(outer.entries[0]) }
      let text = try #require(PackageError.freeSpaceUnknown.errorDescription)
      #expect(text.contains("couldn’t check the available space") && !text.contains("half"))
      #expect(FreeSpace.bytes(at: URL(filePath: "/missing/folder")) == nil)
      #expect(FreeSpace.bytes(at: FileManager.default.temporaryDirectory) != nil)
    }

    @Test func aFullDiskHasItsOwnMessage() throws {
      for code in [ENOSPC, EDQUOT] {
        let error = PackageError.system(code)
        #expect(error == .diskFull)
        #expect(!error.localizedDescription.contains(String(cString: strerror(code))))
      }
      #expect(PackageError.system(EIO) == .io(String(cString: strerror(EIO))))
    }

    #if os(Linux)
      /// The limit passes first. Every write to this device fails with ENOSPC.
      @Test func aWriteWithinTheLimitCanStillFindTheDiskFull() throws {
        let budget = InspectionBudget(freeSpace: { 1 << 30 })
        _ = try budget.extract(1)
        let spool = SpoolFile(descriptor: open("/dev/full", O_RDWR | O_CLOEXEC))
        #expect(throws: PackageError.diskFull) { try spool.append(Data([1])) }
        #expect(spool.size == 0)
      }
    #endif

    @Test func overlappingEntriesAreRejected() throws {
      // Both directory records name the same local header, so the data would count twice.
      var archive = try zip([
        ZipFile("a.apk", Data("first".utf8)), ZipFile("b.apk", Data("second".utf8)),
      ])
      let record = try #require(
        archive.range(of: Data([0x50, 0x4B, 0x01, 0x02]), options: .backwards)
      ).lowerBound
      archive.replaceSubrange(record + 42..<record + 46, with: Data(count: 4))
      expectMalformed { try ZipArchive(data: archive) }

      // A local extra field can also push an entry's data into the next one.
      archive = try zip([
        ZipFile("a.apk", Data("first".utf8)), ZipFile("b.apk", Data("second".utf8)),
      ])
      archive[28] = 3
      let shifted = try ZipArchive(data: archive)
      expectMalformed { try shifted.data(of: shifted.entries[0], limit: 64) }
    }

    // MARK: Icons

    #if canImport(ImageIO)
    @Test func onlyPNGJPEGAndWebPReachTheImageDecoder() throws {
      let png = try #require(Data(base64Encoded: onePixelPNG))
      #expect(IconImage.decode(png)?.width == 1)
      #expect(IconImage.isSupported(Data([0xFF, 0xD8, 0xFF, 0xE0])))
      #expect(IconImage.isSupported(Data("RIFF\u{4}\0\0\0WEBPVP8 ".utf8)))
      for other in ["%PDF-1.7", "GIF89a", "II*\0", "<svg xmlns=", "RIFF\u{4}\0\0\0WAVE", "BM", ""] {
        #expect(!IconImage.isSupported(Data(other.utf8)), "\(other)")
        #expect(IconImage.decode(Data(other.utf8)) == nil)
      }
    }

    @Test(arguments: [(0, true), (1, false)])
    func iconsPastTheSideLimitAreNotDecoded(extra: Int, decodes: Bool) throws {
      let width = PackageLimits.iconSide + extra
      let context = try #require(
        CGContext(
          data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      let image = try #require(context.makeImage())
      let png = NSMutableData()
      let destination = try #require(
        CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
      CGImageDestinationAddImage(destination, image, nil)
      #expect(CGImageDestinationFinalize(destination))
      #expect((IconImage.decode(png as Data) != nil) == decodes)
    }

    #endif

    @Test func anIconInAnotherFormatIsLeftOut() throws {
      func icon(_ data: Data) throws -> PackageIcon? {
        let apk = try makeAPK(
          children: [Node("application", [("icon", .reference(labelID))])],
          files: [
            ZipFile("resources.arsc", resourceTable(label: "res/icon.png")),
            ZipFile("res/icon.png", data),
          ])
        var result: PackageIcon?
        try withFiles([("player.apk", apk)]) { result = try PackageArchive(url: $0[0]).summary.icon }
        return result
      }
      let png = try #require(Data(base64Encoded: onePixelPNG))
      #expect(try icon(png) == .bitmap(png))
      #expect(try icon(Data("%PDF-1.7\n".utf8)) == nil)
    }

    // MARK: Permissions

    @Test(arguments: ["uses-permission", "uses-permission-sdk-23", "uses-permission-sdk-m"])
    func everyTagThatRequestsAPermissionIsListed(tag: String) throws {
      let name = "android.permission.READ_CONTACTS"
      let apk = try makeAPK(children: [Node(tag, [("name", .string(name))])])
      try withFiles([("player.apk", apk)]) { urls in
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.permissions == [name])
      }
    }

    @Test func aRepeatedAndroidAttributeIsRejected() throws {
      let apk = try makeAPK(children: [
        Node(
          "uses-permission",
          [
            ("name", .string("android.permission.INTERNET")),
            ("name", .string("android.permission.READ_CONTACTS")),
          ])
      ])
      try withFiles([("player.apk", apk)]) { urls in
        expectMalformed { try PackageArchive(url: urls[0]) }
      }
    }
  }

  private let onePixelPNG =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

  /// Adds one skipped chunk so the document has exactly `size` bytes.
  private func padded(_ root: Node, to size: Int) -> Data {
    var document = binaryXML(root)
    let padding = size - document.count
    document.append16(0x7FFF)
    document.append16(8)
    document.append32(padding)
    document.append(Data(count: padding - 8))
    var length = Data()
    length.append32(size)
    document.replaceSubrange(4..<8, with: length)
    return document
  }

  /// Every string runs to the same terminator, so string `i` holds all the ones after it.
  private func overlappingStrings(count: Int) -> Data {
    var offsets = Data()
    var units = Data()
    for index in 0..<count {
      offsets.append32(index * 2)
      units.append16(count - index - 1)
    }
    units.append32(0)
    var pool = Data()
    pool.append16(1)
    pool.append16(28)
    pool.append32(28 + offsets.count + units.count)
    for value in [count, 0, 0, 28 + offsets.count, 0] { pool.append32(value) }
    pool.append(offsets)
    pool.append(units)

    var elements = Data()
    for index in 0..<count - 1 {
      for (type, size) in [(0x0102, 36), (0x0103, 24)] {
        elements.append16(type)
        elements.append16(16)
        elements.append32(size)
        elements.append32(1)
        elements.append32(-1)
        elements.append32(-1)
        elements.append32(index)
        if type == 0x0102 { for value in [20, 20, 0, 0, 0, 0] { elements.append16(value) } }
      }
    }
    // Close the first element last, so the rest are its children.
    let end = Data(elements[36..<60])
    elements.removeSubrange(36..<60)
    elements.append(end)

    var document = Data()
    document.append16(3)
    document.append16(8)
    document.append32(8 + pool.count + elements.count)
    return document + pool + elements
  }

  private func expect(
    _ error: PackageError, opening package: Data,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    try withFiles([("package.apk", package)]) { urls in
      #expect(throws: error, sourceLocation: sourceLocation) { try PackageArchive(url: urls[0]) }
    }
  }

  private func expectTooLarge(
    opening package: Data, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    try withFiles([("package.apks", package)]) { urls in
      expectTooLarge(sourceLocation: sourceLocation) { try PackageArchive(url: urls[0]) }
    }
  }

  private func expectTooLarge<T>(
    sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> T
  ) {
    do {
      _ = try body()
      Issue.record("Expected the package to be too large.", sourceLocation: sourceLocation)
    } catch PackageError.tooLargeToInspect {
    } catch {
      Issue.record(error, sourceLocation: sourceLocation)
    }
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
