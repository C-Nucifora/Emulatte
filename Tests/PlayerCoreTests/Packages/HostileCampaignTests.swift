#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  /// Every parser in APKInspector against damaged copies of small valid files. Each input must be
  /// read or refused with a `PackageError`, using under a second of CPU. A trap ends the whole
  /// test run: set HOSTILE_TRACE=1 to print each case before it starts.
  ///
  /// The budget for the whole suite is 30 seconds in a debug build. It took 10 on Linux and 27 on
  /// a hosted Mac. It runs one case at a time, because running them together held up every other
  /// test in the target for 19 seconds.
  @Suite("Hostile inputs", .serialized, .timeLimit(.minutes(1)))
  struct HostileCampaignTests {
    static let seed: UInt64 = 0x1A5B_EC70

    /// A file inside a package. It is damaged before it is zipped, so that its checksum is
    /// right and the damage reaches its parser.
    enum Document: CaseIterable {
      case manifest, resources, icon, contents, listing
    }

    enum Container: CaseIterable {
      case apk, apks, xapk, zip64, signed
    }

    @Test(arguments: Document.allCases)
    func damagedDocuments(document: Document) throws {
      let valid = try Sample.document(document)
      // A cut binary document also has to agree with its new length to get past the first check.
      let binary = document != .listing && document != .contents
      let cuts: [Hostile.Case] = Hostile.truncations(valid).map {
        (label: $0.label, data: binary ? Hostile.resized($0.data) : $0.data)
      }
      let cases =
        cuts + Hostile.byteChanges(valid, seed: Self.seed)
        + Hostile.edgeNumbers(valid, seed: Self.seed)
        + Hostile.scrambles(valid, seed: Self.seed, count: 200)
      try Inspection.run { inspection in
        #expect(inspection.open(try Sample.package(holding: document, valid), "valid"))
        for item in cases {
          inspection.open(try Sample.package(holding: document, item.data), item.label)
        }
      }
    }

    @Test(arguments: Container.allCases)
    func damagedContainers(container: Container) throws {
      let (name, valid) = try Sample.container(container)
      try Inspection.run { inspection in
        #expect(inspection.open((name, valid), "valid"))
        // Without a comment, no shorter archive is complete.
        for item in Hostile.truncations(valid) {
          #expect(!inspection.open((name, item.data), item.label), "\(item.label)")
        }
        for item in Hostile.byteChanges(valid, seed: Self.seed)
          + Hostile.edgeNumbers(valid, seed: Self.seed)
          + Hostile.scrambles(valid, seed: Self.seed, count: 200)
        {
          inspection.open((name, item.data), item.label)
        }
      }
    }
  }

  /// Runs packages through the public entry points from one temporary folder.
  struct Inspection {
    private let folder: URL
    private static let trace = ProcessInfo.processInfo.environment["HOSTILE_TRACE"] != nil

    static func run(_ body: (Inspection) throws -> Void) throws {
      let folder = FileManager.default.temporaryDirectory.appending(
        path: "Hostile-\(UUID().uuidString)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer {
        do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
      }
      try body(Inspection(folder: folder))
    }

    /// True if the package was accepted and everything it would install could be read.
    @discardableResult
    func open(
      _ package: (name: String, data: Data), _ label: String,
      sourceLocation: SourceLocation = #_sourceLocation
    ) -> Bool {
      let url = folder.appending(path: package.name)
      if Self.trace {
        FileHandle.standardError.write(Data("\(url.path): \(label)\n".utf8))
      }
      do {
        try package.data.write(to: url)
        let start = Self.cpuSeconds()
        defer {
          let used = Self.cpuSeconds() - start
          if used > 1 {
            Issue.record("\(label) used \(used) s of CPU", sourceLocation: sourceLocation)
          }
        }
        let archive = try PackageArchive(url: url, languages: ["en-US"])
        for part in archive.summary.parts { try archive.stream(part) { _ in } }
        for file in archive.summary.obbFiles { try archive.stream(file) { _ in } }
        return true
      } catch is PackageError {
        return false
      } catch {
        Issue.record("\(label): \(error)", sourceLocation: sourceLocation)
        return false
      }
    }

    static func cpuSeconds() -> Double {
      var time = timespec()
      clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
      return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
  }

  /// Small valid packages that reach every parser.
  private enum Sample {
    /// Built once. Only the document under test changes from case to case.
    private static let base = Result { try makeAPK() }
    private static let french = Result { try makeAPK(split: "config.fr") }
    private static let levels = Result { try makeAPK(split: "levels") }

    static var manifest: Data {
      binaryXML(
        Node(
          "manifest",
          [
            ("package", .string(playerPackage)), ("versionCode", .int(7)),
            ("versionName", .string("1.0")),
          ],
          [
            Node("uses-sdk", [("minSdkVersion", .int(24)), ("targetSdkVersion", .int(35))]),
            Node("uses-permission", [("name", .string("android.permission.INTERNET"))]),
            Node("application", [("label", .reference(labelID)), ("icon", .reference(labelID))]),
          ]))
    }

    /// The one string is both the label and the path of the icon.
    static var resources: Data { resourceTable(label: "res/icon.xml") }

    static var icon: Data {
      binaryXML(
        Node("adaptive-icon", [], [Node("background", [("drawable", .reference(labelID))])]))
    }

    /// toc.pb with one variant of two splits and one install-time asset pack.
    static var contents: Data {
      typealias H = Hostile
      func apk(_ path: String, _ id: String, master: Bool, targeting: Data = Data()) -> Data {
        H.field(
          2, H.field(1, targeting), H.field(2, Data(path.utf8)),
          H.field(3, H.field(1, Data(id.utf8)), H.field(2, value: master ? 1 : 0)),
          H.field(7, H.field(1, Data(id.utf8)), H.field(2, value: master ? 1 : 0)))
      }
      let french = H.field(3, H.field(1, Data("fr".utf8)))
      let minimum = H.field(1, H.field(1, H.field(1, H.field(1, H.field(1, value: 21)))))
      let variant = H.field(
        1, minimum,
        H.field(
          2,
          apk("splits/base-master.apk", "", master: true),
          apk("splits/base-fr.apk", "config.fr", master: false, targeting: french)))
      let pack = H.field(
        3, H.field(1, H.field(1, Data("levels".utf8)), H.field(4, value: 1)),
        apk("asset-slices/levels-master.apk", "levels", master: true))
      return variant + pack
    }

    static var listing: Data {
      let obb = "Android/obb/\(playerPackage)/main.7.\(playerPackage).obb"
      return Data(
        """
        {"package_name":"\(playerPackage)","name":"Player","version_code":7,
         "split_apks":[{"file":"base.apk","id":"base"},{"file":"fr.apk","id":"config.fr"}],
         "expansions":[{"file":"data.obb","install_path":"\(obb)"}]}
        """.utf8)
    }

    static func apk(
      manifest: Data = manifest, resources: Data = resources, icon: Data = icon,
      deflated: Bool = false
    ) throws -> Data {
      try zip([
        ZipFile("AndroidManifest.xml", manifest, deflated: deflated),
        ZipFile("resources.arsc", resources),
        ZipFile("res/icon.xml", icon),
        ZipFile("lib/arm64-v8a/libplayer.so", Data("code".utf8)),
      ])
    }

    static func apks(contents: Data = contents) throws -> Data {
      try zip([
        ZipFile("splits/base-master.apk", try base.get()),
        ZipFile("splits/base-fr.apk", try french.get(), deflated: true),
        ZipFile("asset-slices/levels-master.apk", try levels.get()),
        ZipFile("toc.pb", contents),
      ])
    }

    static func xapk(listing: Data = listing) throws -> Data {
      try zip([
        ZipFile("manifest.json", listing),
        ZipFile("base.apk", try base.get()),
        ZipFile("fr.apk", try french.get(), deflated: true),
        ZipFile("data.obb", Data("game data".utf8), deflated: true),
      ])
    }

    static func document(_ document: HostileCampaignTests.Document) throws -> Data {
      switch document {
      case .manifest: manifest
      case .resources: resources
      case .icon: icon
      case .contents: contents
      case .listing: listing
      }
    }

    static func package(holding document: HostileCampaignTests.Document, _ data: Data) throws
      -> (name: String, data: Data)
    {
      switch document {
      case .manifest: ("player.apk", try apk(manifest: data))
      case .resources: ("player.apk", try apk(resources: data))
      case .icon: ("player.apk", try apk(icon: data))
      case .contents: ("player.apks", try apks(contents: data))
      case .listing: ("player.xapk", try xapk(listing: data))
      }
    }

    static func container(_ container: HostileCampaignTests.Container) throws
      -> (name: String, data: Data)
    {
      switch container {
      case .apk: ("player.apk", try apk(deflated: true))
      case .apks: ("player.apks", try apks())
      case .xapk: ("player.xapk", try xapk())
      case .zip64: ("player.apk", zip64())
      case .signed: ("player.apk", try signed())
      }
    }

    /// Every field that ZIP64 can widen is widened.
    private static func zip64() -> Data {
      let name = Array("AndroidManifest.xml".utf8)
      let content = manifest
      var zip = Hostile.Zip()
      var extra = Data()
      extra.append16(1)
      extra.append16(24)
      for value in [content.count, content.count, 0] {
        extra.append(Hostile.little(UInt64(value), 8))
      }
      zip.add(name, content, extra: extra)
      var record = zip.records[0]
      for offset in [20, 24, 42] {
        record.replaceSubrange(offset..<offset + 4, with: Hostile.little(0xFFFF_FFFF, 4))
      }
      let body = zip.body
      let end64 = Hostile.Zip.end64(
        count: 1, size: record.count, offset: body.count, at: body.count + record.count)
      return body + record + end64
        + Hostile.Zip.end(count: 0xFFFF, size: 0xFFFF_FFFF, offset: 0xFFFF_FFFF)
    }

    /// An APK Signing Block with two signers sits between the entries and the directory. The
    /// inspector does not read it, and damage to it must not change that.
    private static func signed() throws -> Data {
      let zip = Hostile.Zip([("AndroidManifest.xml", manifest)])
      var pair = Data()
      for value in [20, 0x7109_871a, 12, 4, 0] { pair.append32(value) }
      var size = Data()
      size.append(Hostile.little(UInt64(pair.count + 24), 8))
      let block = size + pair + size + Data("APK Sig Block 42".utf8)
      let body = zip.body + block
      return body + zip.directory
        + Hostile.Zip.end(count: 1, size: zip.directory.count, offset: body.count)
    }
  }
#endif
