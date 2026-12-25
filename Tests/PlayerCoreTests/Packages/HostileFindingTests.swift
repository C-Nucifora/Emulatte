#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  /// Inputs that the inspector once read differently from Android, or took too long to read.
  @Suite("Hostile package findings", .timeLimit(.minutes(1)))
  struct HostileFindingTests {
    private let shown = "com.example.shown"
    private let installed = "com.example.other"

    // MARK: ZIP

    /// libziparchive opens the ZIP64 record only when a field of the ordinary end record is full.
    @Test func aZIP64RecordCannotNameAnotherDirectory() throws {
      let zip = twoManifests()
      let (ordinary, other) = (zip.records[0], zip.records[1])
      let body = zip.body
      let start = body.count + ordinary.count
      let archive =
        body + ordinary + other
        + Hostile.Zip.end64(count: 1, size: other.count, offset: start, at: start + other.count)
        + Hostile.Zip.end(count: 1, size: ordinary.count, offset: body.count)
      expectMalformed(archive)
    }

    /// A full comment length also sends libziparchive to ZIP64. The locator hides in the comment
    /// of the last record of the ordinary directory.
    @Test func aFullCommentLengthCannotHideAZIP64Directory() throws {
      let zip = twoManifests()
      var (ordinary, other) = (zip.records[0], zip.records[1])
      let body = zip.body
      let end64 = Hostile.Zip.end64(
        count: 1, size: other.count, offset: body.count, at: body.count + other.count)
      ordinary.replaceSubrange(32..<34, with: Hostile.little(20, 2))
      ordinary.append(end64.suffix(20))
      let offset = body.count + other.count + end64.count - 20
      let archive =
        body + other + end64.dropLast(20) + ordinary
        + Hostile.Zip.end(
          count: 1, size: ordinary.count, offset: offset, comment: Data(count: 0xFFFF))
      expectMalformed(archive)
    }

    @Test func aZIP64RecordThatRepeatsTheEndRecordIsAccepted() throws {
      let zip = Hostile.Zip([("AndroidManifest.xml", manifest(shown))])
      let body = zip.body
      let size = zip.directory.count
      let archive =
        body + zip.directory
        + Hostile.Zip.end64(count: 1, size: size, offset: body.count, at: body.count + size)
        + Hostile.Zip.end(count: 1, size: size, offset: body.count)
      #expect(try summary(of: archive).packageName == shown)
    }

    /// A ZIP64 field of 24 bytes replaces both sizes and the offset in libziparchive, even where
    /// the ordinary record's own fields are not full.
    @Test func aCompleteZIP64FieldReplacesAllThreeValues() throws {
      let real = manifest(installed, spare: true)
      let decoy = try forgingCRC(manifest(shown, spare: true), to: CRC32.checksum(real))
      try #require(decoy.count == real.count)

      let hidden = Hostile.Zip([("AndroidManifest.xml", decoy)])
      var extra = Data()
      extra.append16(1)
      extra.append16(24)
      for value in [real.count, real.count, hidden.body.count] {
        extra.append(Hostile.little(UInt64(value), 8))
      }
      var zip = Hostile.Zip()
      zip.add(Array("AndroidManifest.xml".utf8), real, extra: extra)
      // Android reads the second entry. The ordinary record points at the first.
      var record = zip.records[0]
      record.replaceSubrange(24..<28, with: Hostile.little(0xFFFF_FFFF, 4))
      record.replaceSubrange(42..<46, with: Data(count: 4))
      let body = hidden.body + zip.body
      let archive =
        body + record + Hostile.Zip.end(count: 1, size: record.count, offset: body.count)
      #expect(try summary(of: archive).packageName == installed)
    }

    @Test(arguments: ["a/../\u{301}b", "a/./\u{301}b", "a//\u{301}b", "../\u{301}b"])
    func aCombiningMarkDoesNotHideAPathSegment(path: String) {
      #expect(!ZipEntry.isSafePath(path))
    }

    @Test func aLibraryNameStartingWithACombiningMarkIsStillNativeCode() throws {
      let apk = try makeAPK(files: [ZipFile("lib/x86/\u{301}player.so", Data("code".utf8))])
      #expect(try summary(of: apk).compatibility == [.noArm64Code(abis: ["x86"])])
    }

    // MARK: Binary XML

    /// `XmlBlock.getAttributeValue` returns the raw text, and Android reads these that way.
    @Test(arguments: ["package", "split", "configForSplit"])
    func namesWithoutANamespaceAreReadFromTheirRawText(name: String) throws {
      let root = try BinaryXML.parse(
        binaryXML(Node("manifest", [(name, .divergent(raw: installed, typed: shown))])))
      #expect(root.attribute(name) == .string(installed))
    }

    /// Android halves the byte offset of a UTF-16 string, which drops an odd bit. Read at the odd
    /// offset, this pool gives a long run of other characters instead of the permission.
    @Test func anOddUTF16OffsetReadsTheStringAndroidReads() throws {
      let permission = "android.permission.CAMERA"
      var document = binaryXML(
        Node(
          "manifest", [("package", .string(shown))],
          [Node("uses-permission", [("name", .string(permission))])]))
      let pool = 8
      let count = Int(try ByteCursor([UInt8](document)).u32(at: pool + 8))
      let size = Int(try ByteCursor([UInt8](document)).u32(at: pool + 4))
      let text = try #require(
        document.range(
          of: Data(
            permission.utf16.flatMap {
              [UInt8($0 & 0xFF), UInt8($0 >> 8)]
            })))
      let stringsStart = pool + 28 + count * 4
      let offset = text.lowerBound - 2 - stringsStart
      let slot = try #require(
        (0..<count).map { pool + 28 + $0 * 4 }.first {
          (try? ByteCursor([UInt8](document)).u32(at: $0)) == UInt32(offset)
        })
      document.replaceSubrange(slot..<slot + 4, with: Hostile.little(UInt64(offset + 1), 4))
      // Zeros after the strings, so that the long reading also finds its terminator.
      let padding = 1 << 16
      document.insert(contentsOf: Data(count: padding), at: pool + size)
      document.replaceSubrange(pool + 4..<pool + 8, with: Hostile.little(UInt64(size + padding), 4))
      let apk = try zip([ZipFile("AndroidManifest.xml", Hostile.resized(document))])
      let listed = try summary(of: apk).permissions
      #expect(listed == [permission])
    }

    /// Android parses every `uses-sdk` element, so the last one decides.
    @Test func theLastSDKDeclarationCounts() throws {
      let apk = try makeAPK(children: [
        Node("uses-sdk", [("minSdkVersion", .int(21)), ("targetSdkVersion", .int(35))]),
        Node("uses-sdk", [("minSdkVersion", .int(40)), ("targetSdkVersion", .int(25))]),
      ])
      let summary = try summary(of: apk)
      #expect(summary.minSdk == 40)
      #expect(summary.targetSdk == 25)
      #expect(!summary.isInstallable)
    }

    // MARK: Resources

    /// `AssetManager2::ResolveReference` follows 20 references after the first lookup.
    @Test(arguments: [(21, true), (22, false)])
    func referencesAreFollowedAsFarAsAndroidFollowsThem(lookups: Int, resolves: Bool) throws {
      let entries =
        (1..<lookups).map { (0x01, labelID + $0) } + [(0x03, 0)]
      let apk = try labelled(table([package(typeChunk(entries))], label: "Deep"))
      #expect(try summary(of: apk).label == (resolves ? "Deep" : playerPackage))
    }

    @Test func aLongReferenceChainOverManyChunksIsQuick() throws {
      let entries = (1..<20_000).map { (0x01, labelID + $0) } + [(0x03, 0)]
      let chunks = [typeChunk(entries)] + Array(repeating: typeChunk([]), count: 8000)
      let joined = chunks.reduce(into: Data()) { $0.append($1) }
      let resources = table([package(joined)], label: "Deep")
      let apk = try labelled(resources)
      #expect(apk.count < 1 << 20)
      try expectQuick {
        let label = try summary(of: apk).label
        #expect(label == playerPackage)
      }
    }

    @Test func manyPackagesWithOneIDAreQuick() throws {
      let one = package(typeChunk([]))
      let resources = table(Array(repeating: one, count: 16_000), label: "")
      #expect(resources.count < 1 << 20)
      let apk = try labelled(resources)
      try expectQuick { _ = try summary(of: apk) }
    }

    @Test(arguments: [(PackageLimits.typeChunks, true), (PackageLimits.typeChunks + 1, false)])
    func aTableCannotHoldEndlessTypeChunks(count: Int, opens: Bool) throws {
      let chunks = Array(repeating: typeChunk([]), count: count)
      let resources = table(
        [package(chunks.reduce(into: Data()) { $0.append($1) })], label: "")
      let apk = try makeAPK(
        children: [Node("application", [("label", .reference(labelID))])],
        files: [ZipFile("resources.arsc", resources, deflated: true)])
      if opens {
        #expect(try summary(of: apk).label == playerPackage)
      } else {
        #expect(throws: PackageError.tooLargeToInspect("Its resources are too complex.")) {
          try summary(of: apk)
        }
      }
    }

    // MARK: Archive manifests

    /// Every listing unpacks the APK again.
    @Test func anXAPKCannotListOneAPKTwice() throws {
      let listing = #"{"split_apks":[{"file":"base.apk"},{"file":"base.apk"}]}"#
      let bundle = try zip([
        ZipFile("manifest.json", Data(listing.utf8)),
        ZipFile("base.apk", try makeAPK(), deflated: true),
      ])
      #expect(throws: PackageError.malformed("The XAPK manifest lists an APK twice.")) {
        try summary(of: bundle, as: "game.xapk")
      }
    }

    // MARK: Helpers

    /// An APK whose label is the first resource of the table.
    private func labelled(_ resources: Data) throws -> Data {
      try makeAPK(
        children: [Node("application", [("label", .reference(labelID))])],
        files: [ZipFile("resources.arsc", resources)])
    }

    private func manifest(_ name: String, spare: Bool = false) -> Data {
      var document = binaryXML(Node("manifest", [("package", .string(name))]))
      // A skipped chunk whose last four bytes are free to set a checksum.
      if spare {
        document.append16(0x7FFF)
        document.append16(8)
        document.append32(12)
        document.append32(0)
        document = Hostile.resized(document)
      }
      return document
    }

    /// Two entries named AndroidManifest.xml, each for its own directory.
    private func twoManifests() -> Hostile.Zip {
      Hostile.Zip([
        ("AndroidManifest.xml", manifest(installed)), ("AndroidManifest.xml", manifest(shown)),
      ])
    }

    /// Sets the last four bytes so that the data has the wanted CRC-32. The checksum is linear in
    /// those bits, so this solves 32 equations.
    private func forgingCRC(_ data: Data, to wanted: UInt32) throws -> Data {
      func filled(_ tail: UInt32) -> Data {
        data.dropLast(4) + Hostile.little(UInt64(tail), 4)
      }
      let zero = CRC32.checksum(filled(0))
      var basis: [UInt32: (value: UInt32, tail: UInt32)] = [:]
      for bit in 0..<32 {
        var value = CRC32.checksum(filled(1 << bit)) ^ zero
        var tail: UInt32 = 1 << bit
        while value != 0, let row = basis[UInt32(value.leadingZeroBitCount)] {
          value ^= row.value
          tail ^= row.tail
        }
        if value != 0 { basis[UInt32(value.leadingZeroBitCount)] = (value, tail) }
      }
      var rest = wanted ^ zero
      var tail: UInt32 = 0
      while rest != 0 {
        let row = try #require(basis[UInt32(rest.leadingZeroBitCount)])
        rest ^= row.value
        tail ^= row.tail
      }
      return filled(tail)
    }

    /// One type chunk of single values, as (data type, data).
    private func typeChunk(_ entries: [(Int, Int)]) -> Data {
      var header = Data([1, 0, 0, 0])
      header.append32(entries.count)
      header.append32(48 + entries.count * 4)  // Header, then the offsets
      header.append32(28)  // A default configuration
      header.append(Data(count: 24))
      var body = Data()
      for index in entries.indices { body.append32(index * 16) }
      for (type, data) in entries {
        for value in [8, 0, 0, 0, 8, type << 8] { body.append16(value) }
        body.append32(data)
      }
      return chunk(.tableType, header: header, body)
    }

    private func package(_ types: Data) -> Data {
      var header = Data()
      header.append32(0x7F)
      return chunk(.tablePackage, header: header, types)
    }

    private func table(_ packages: [Data], label: String) -> Data {
      var header = Data()
      header.append32(packages.count)
      return chunk(
        .table, header: header,
        stringPool([label], utf8: true) + packages.reduce(into: Data()) { $0.append($1) })
    }

    private func summary(of data: Data, as name: String = "player.apk") throws -> PackageSummary {
      var summary: PackageSummary?
      try withFiles([(name, data)]) { summary = try PackageArchive(url: $0[0]).summary }
      return try #require(summary)
    }

    private func expectMalformed(
      _ data: Data, sourceLocation: SourceLocation = #_sourceLocation
    ) {
      do {
        let accepted = try summary(of: data)
        Issue.record("Accepted as \(accepted.packageName)", sourceLocation: sourceLocation)
      } catch PackageError.malformed {
      } catch {
        Issue.record(error, sourceLocation: sourceLocation)
      }
    }

    /// A second of CPU is the most one file under a megabyte should cost.
    private func expectQuick(
      sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> Void
    ) throws {
      let start = Inspection.cpuSeconds()
      try body()
      let used = Inspection.cpuSeconds() - start
      #expect(used < 1, "Used \(used) s of CPU", sourceLocation: sourceLocation)
    }
  }
#endif
