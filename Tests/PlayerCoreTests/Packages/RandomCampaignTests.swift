#if canImport(APKInspector)
  import Foundation
  import Synchronization
  import Testing

  @testable import APKInspector

  /// Seeded mutation of valid packages. It only runs when asked, for example
  ///
  ///     FUZZ_TARGET=xml FUZZ_FROM=0 FUZZ_COUNT=100000 swift test -c release \
  ///       -Xswiftc -enable-testing --filter RandomCampaignTests
  ///
  /// The targets are `xml`, `table`, `archive` and `batch`. A case depends only on the target and its
  /// seed. `Tools/fuzz-inspector.sh` restarts the campaign after a crash and reports the seed.
  struct RandomCampaignTests {
    private static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["FUZZ_TARGET"] != nil))
    func campaign() throws {
      let environment = Self.environment
      let target = try #require(environment["FUZZ_TARGET"].flatMap(Target.init(rawValue:)))
      let from = UInt64(environment["FUZZ_FROM"] ?? "0") ?? 0
      let count = UInt64(environment["FUZZ_COUNT"] ?? "1000") ?? 1000
      let folder = FileManager.default.temporaryDirectory.appending(
        path: "Fuzz-\(UUID().uuidString)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }

      let watch = Watchdog(
        seconds: Double(environment["FUZZ_SECONDS"] ?? "") ?? 5,
        bytes: (Int(environment["FUZZ_MEGABYTES"] ?? "") ?? 2048) << 20,
        status: environment["FUZZ_STATUS"])
      let corpus = try Corpus()
      var accepted = 0
      var slowest = (cpu: 0.0, seed: UInt64(0))
      var failures: [String: (seed: UInt64, count: Int)] = [:]
      for seed in from..<(from + count) {
        watch.begin(seed)
        let start = Inspection.cpuSeconds()
        var random = Random(seed: seed &* 3 &+ target.salt)
        let outcome = try run(target, corpus, &random, folder, save: environment["FUZZ_SAVE"])
        let cpu = Inspection.cpuSeconds() - start
        watch.end()
        if cpu > slowest.cpu { slowest = (cpu, seed) }
        switch outcome {
        case .accepted: accepted += 1
        case .rejected: break
        case .failed(let why):
          let known = failures[why]
          failures[why] = (known?.seed ?? seed, (known?.count ?? 0) + 1)
        }
      }
      print(
        "FUZZ done target=\(target.rawValue) from=\(from) count=\(count) accepted=\(accepted) "
          + "slowest=\(String(format: "%.3f", slowest.cpu))s seed=\(slowest.seed)")
      for (why, found) in failures {
        print("FUZZ failure seed=\(found.seed) cases=\(found.count): \(why)")
      }
    }

    private enum Target: String {
      case xml, table, archive, batch
      var salt: UInt64 {
        switch self {
        case .xml: 0
        case .table: 1
        case .archive: 2
        case .batch: 3
        }
      }
    }

    private enum Outcome {
      case accepted, rejected
      case failed(String)
    }

    private func run(
      _ target: Target, _ corpus: Corpus, _ random: inout Random, _ folder: URL, save: String?
    ) throws -> Outcome {
      func keep(_ data: Data) throws {
        if let save { try data.write(to: URL(filePath: save)) }
      }
      do {
        switch target {
        case .xml:
          var data = random.pick(corpus.documents)
          Mutator.chunks(&data, &random)
          try keep(data)
          let root = try BinaryXML.parse(data)
          return check(root)
        case .table:
          var data = random.pick(corpus.tables)
          Mutator.chunks(&data, &random)
          try keep(data)
          let budget = InspectionBudget()
          let table = try ResourceTable(data: data, budget: budget)
          for id in corpus.ids {
            _ = table.values(for: id)
          }
          for _ in 0..<4 { _ = table.values(for: UInt32(truncatingIfNeeded: random.next())) }
          // The app reaches labels and icons through references, configurations and ranking.
          if random.below(8) == 0 {
            let archive = try ZipArchive(data: try zip([ZipFile("resources.arsc", data)]))
            let resources = try Resources(archives: [archive], guestSDK: 37)
            for id in corpus.ids {
              _ = resources.string(id, languages: ["fr-CA", "en-US"])
              _ = resources.drawable(id)
              _ = resources.drawable(id, adaptive: false)
            }
          }
          return .accepted
        case .archive:
          let package = try corpus.package(&random)
          try keep(package.data)
          let url = folder.appending(path: package.name)
          try package.data.write(to: url)
          defer { try? FileManager.default.removeItem(at: url) }
          if random.below(8) == 0 {
            var outcome = Outcome.rejected
            for (_, result) in PackageArchive.inspectBatch([url]) {
              switch result {
              case .success(let archive): outcome = try check(archive)
              case .failure(let error):
                guard error is PackageError else { return .failed("batch threw \(type(of: error))") }
              }
            }
            return outcome
          }
          return try check(PackageArchive(url: url, languages: ["fr-FR", "en-US"]))
        case .batch:
          let files = try corpus.loose(&random)
          var urls: [URL] = []
          for (name, data) in files {
            let url = folder.appending(path: name)
            try data.write(to: url)
            urls.append(url)
          }
          defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
          let results = PackageArchive.inspectBatch(urls)
          var outcome = Outcome.rejected
          // Every selected file is either a result of its own or game data of one.
          var reported = Set(results.map(\.url.lastPathComponent))
          for (_, result) in results {
            switch result {
            case .success(let archive):
              reported.formUnion(archive.summary.obbFiles.map(\.entryPath))
              let checked = try check(archive, loose: true)
              if case .failed = checked { return checked }
              outcome = .accepted
            case .failure(let error):
              guard error is PackageError else { return .failed("batch threw \(type(of: error))") }
            }
          }
          return outcome
        }
      } catch is PackageError {
        return .rejected
      } catch {
        return .failed("threw \(type(of: error)): \(error)")
      }
    }

    private func check(_ root: BinaryXMLElement) -> Outcome {
      for element in [root] + root.children {
        for (name, id) in [
          ("package", nil), ("split", nil), ("versionCode", AndroidAttribute.versionCode),
          ("name", AndroidAttribute.name), ("label", AndroidAttribute.label),
          ("minSdkVersion", AndroidAttribute.minSdkVersion),
        ] as [(String, UInt32?)] {
          let value = element.attribute(name, id: id)
          _ = value?.stringValue
          _ = value?.intValue
        }
        _ = element.first("application")
      }
      return .accepted
    }

    /// Answers the app relies on, whatever bytes produced them.
    private func check(_ archive: PackageArchive, loose: Bool = false) throws -> Outcome {
      let summary = archive.summary
      let name = summary.packageName
      let parts = name.split(separator: ".", omittingEmptySubsequences: false)
      guard name.utf8.count <= 255, parts.count >= 2,
        parts.allSatisfy({ part in
          guard let first = part.utf8.first, first < 128, Character(UnicodeScalar(first)).isLetter
          else { return false }
          return part.utf8.allSatisfy {
            $0 < 128 && (Character(UnicodeScalar($0)).isLetter || Character(UnicodeScalar($0)).isNumber || $0 == 95)
          }
        })
      else { return .failed("package name \(name.debugDescription)") }
      let installNames = summary.parts.map(\.installName)
      for install in installNames
      where install.isEmpty || install.utf8.contains(where: { $0 == 47 || $0 < 32 }) {
        return .failed("unsafe install name \(install.debugDescription)")
      }
      guard Set(installNames).count == installNames.count else {
        return .failed("two parts with one install name")
      }
      for file in summary.obbFiles {
        let path = file.destination.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 4, path[2] == name, path.allSatisfy({ !$0.isEmpty && $0 != ".." }),
          !file.destination.utf8.contains(where: { $0 < 32 })
        else { return .failed("unsafe game data path \(file.destination.debugDescription)") }
      }
      guard Set(summary.permissions).count == summary.permissions.count else {
        return .failed("duplicate permission")
      }
      guard summary.versionCode >= 0 else { return .failed("negative version code") }
      guard summary.installBytes == summary.parts.reduce(0, { $0 &+ $1.size }),
        summary.obbBytes == summary.obbFiles.reduce(0, { $0 &+ $1.size })
      else { return .failed("sizes disagree with the parts") }
      // Installing streams what inspection accepted. A failure here reaches the person after the
      // app has said that the package can be installed.
      for part in summary.parts {
        var bytes: UInt64 = 0
        do { try archive.stream(part) { bytes += UInt64($0.count) } } catch {
          // Inspection leaves a nested APK's outer checksum to streaming, which reads it all.
          if let path = part.entryPath, error as? PackageError == .checksumMismatch(path) { continue }
          return .failed("accepted, then a part failed: \(shape(error))")
        }
        guard bytes == part.size else { return .failed("a part streamed the wrong length") }
      }
      for file in summary.obbFiles where !loose {
        var bytes: UInt64 = 0
        do { try archive.stream(file) { bytes += UInt64($0.count) } } catch {
          if error as? PackageError == .checksumMismatch(file.entryPath) { continue }
          return .failed("accepted, then game data failed: \(shape(error))")
        }
        guard bytes == file.size else { return .failed("game data streamed the wrong length") }
      }
      return .accepted
    }

    /// The message without the names and numbers, so one cause is counted once.
    private func shape(_ error: any Error) -> String {
      let text = String(describing: error)
      return String(text.prefix { $0 != "(" }) + " "
        + (error.localizedDescription.split(separator: " ").suffix(3).joined(separator: " "))
    }
  }

  // MARK: - Randomness and mutation

  /// SplitMix64.
  private struct Random {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }

    mutating func below(_ limit: Int) -> Int { limit <= 0 ? 0 : Int(next() % UInt64(limit)) }
    mutating func pick<T>(_ values: [T]) -> T { values[below(values.count)] }

    /// Numbers that sit on the edges of length and offset checks.
    mutating func edge(length: Int, near: UInt64) -> UInt64 {
      let fixed: [UInt64] = [
        0, 1, 2, 4, 7, 8, 12, 16, 20, 28, 48, 0x7F, 0x80, 0xFF, 0x100, 0x7FFF, 0x8000, 0xFFFE,
        0xFFFF, 0x10000, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFF0, 0xFFFF_FFFF,
      ]
      return switch below(8) {
      case 0: UInt64(length)
      case 1: UInt64(length + 1)
      case 2: UInt64(max(0, length - 1))
      case 3: near &+ 1
      case 4: near &- 1
      case 5: near &* 2
      case 6: next() & 0xFFFF_FFFF
      default: pick(fixed)
      }
    }
  }

  private enum Mutator {
    static func read(_ bytes: [UInt8], _ at: Int, _ width: Int) -> UInt64 {
      var value: UInt64 = 0
      for i in 0..<width where at + i < bytes.count { value |= UInt64(bytes[at + i]) << (8 * i) }
      return value
    }

    static func write(_ bytes: inout [UInt8], _ at: Int, _ width: Int, _ value: UInt64) {
      for i in 0..<width where at + i < bytes.count {
        bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i))
      }
    }

    /// One change that knows nothing about the format.
    static func blind(_ bytes: inout [UInt8], _ random: inout Random) {
      if bytes.isEmpty {
        bytes = [UInt8(truncatingIfNeeded: random.next())]
        return
      }
      let at = random.below(bytes.count)
      switch random.below(13) {
      case 0: bytes[at] ^= 1 << random.below(8)
      case 1: bytes[at] = UInt8(truncatingIfNeeded: random.next())
      case 2:
        let offset = at & ~1
        write(&bytes, offset, 2, random.edge(length: bytes.count, near: read(bytes, offset, 2)))
      case 3, 4:
        let offset = at & ~3
        write(&bytes, offset, 4, random.edge(length: bytes.count - offset, near: read(bytes, offset, 4)))
      case 5:
        let offset = at & ~7
        write(&bytes, offset, 8, random.below(2) == 0 ? UInt64.max : random.next())
      case 6: bytes.removeLast(random.below(bytes.count - at) + 1)
      case 7: bytes.removeSubrange(at..<(at + 1 + random.below(min(64, bytes.count - at))))
      case 8:
        let run = Array(bytes[at..<(at + 1 + random.below(min(256, bytes.count - at)))])
        bytes.insert(contentsOf: run, at: random.below(bytes.count))
      case 9:
        let count = 1 + random.below(min(64, bytes.count - at))
        let from = random.below(bytes.count - count + 1)
        bytes.replaceSubrange(at..<(at + count), with: bytes[from..<(from + count)])
      case 10:
        // Invalid UTF-8, lone surrogates and terminators inside strings.
        let junk: [[UInt8]] = [
          [0xC0, 0x80], [0xED, 0xA0, 0x80], [0xFF], [0x80], [0x00, 0xD8], [0x00, 0xDC], [0, 0],
          [0xF4, 0x90, 0x80, 0x80], [0xCC, 0x81],
        ]
        let chosen = random.pick(junk)
        for (i, byte) in chosen.enumerated() where at + i < bytes.count { bytes[at + i] = byte }
      case 11: bytes.insert(contentsOf: [UInt8](repeating: UInt8(random.below(2) * 255), count: 1 + random.below(16)), at: at)
      default:
        let value = bytes[at]
        for i in at..<min(bytes.count, at + 1 + random.below(32)) { bytes[i] = value }
      }
    }

    static func several(_ data: inout Data, _ random: inout Random) {
      var bytes = [UInt8](data)
      for _ in 0..<(1 + random.below(random.below(4) == 0 ? 12 : 3)) { blind(&bytes, &random) }
      data = Data(bytes)
    }

    // MARK: Android chunks

    struct Chunk {
      var type: Int
      var header: [UInt8]  // Without the eight common bytes.
      var body: [UInt8]
      var children: [Chunk]?

      var bytes: [UInt8] {
        let content = children.map { $0.flatMap(\.bytes) } ?? body
        var result = [UInt8](repeating: 0, count: 8)
        write(&result, 0, 2, UInt64(type))
        write(&result, 2, 2, UInt64(8 + header.count))
        write(&result, 4, 4, UInt64(8 + header.count + content.count))
        return result + header + content
      }
    }

    /// Splits well formed chunks. XML, tables and table packages hold further chunks.
    static func split(_ bytes: [UInt8], depth: Int = 0) -> [Chunk]? {
      var result: [Chunk] = []
      var at = 0
      while at < bytes.count {
        guard at + 8 <= bytes.count else { return nil }
        let type = Int(read(bytes, at, 2))
        let header = Int(read(bytes, at + 2, 2))
        let size = Int(read(bytes, at + 4, 4))
        guard header >= 8, size >= header, at + size <= bytes.count else { return nil }
        var chunk = Chunk(
          type: type, header: Array(bytes[(at + 8)..<(at + header)]),
          body: Array(bytes[(at + header)..<(at + size)]))
        if [0x0002, 0x0003, 0x0200].contains(type), depth < 3 {
          chunk.children = split(chunk.body, depth: depth + 1)
        }
        result.append(chunk)
        at += size
      }
      return result
    }

    /// Rearranges, repeats and damages whole chunks, then repairs the sizes around them so that
    /// the damage reaches the code behind the first length check.
    static func chunks(_ data: inout Data, _ random: inout Random) {
      if random.below(4) == 0 { return several(&data, &random) }
      guard var top = split([UInt8](data)), !top.isEmpty else { return several(&data, &random) }
      for _ in 0..<(1 + random.below(random.below(4) == 0 ? 6 : 2)) { edit(&top, &random, depth: 0) }
      data = Data(top.flatMap(\.bytes))
      if random.below(8) == 0 { several(&data, &random) }
    }

    private static func edit(_ list: inout [Chunk], _ random: inout Random, depth: Int) {
      if list.isEmpty { return }
      let i = random.below(list.count)
      if let children = list[i].children, !children.isEmpty, random.below(3) != 0 {
        var inner = children
        edit(&inner, &random, depth: depth + 1)
        list[i].children = inner
        return
      }
      switch random.below(11) {
      case 0: list.remove(at: i)
      case 1: list.insert(list[i], at: random.below(list.count + 1))
      case 2: list.swapAt(i, random.below(list.count))
      case 3:
        list[i].type = random.pick([0, 1, 2, 3, 0x0102, 0x0103, 0x0180, 0x0200, 0x0201, 0x0202, 0xFFFF])
        list[i].body = list[i].children.map { $0.flatMap(\.bytes) } ?? list[i].body
        list[i].children = nil
      case 4:
        // Many copies, which makes deep nesting from start tags and long tables from types.
        let copies = 1 << random.below(14)
        if list[i].bytes.count * copies < 4 << 20 {
          list.insert(contentsOf: Array(repeating: list[i], count: copies), at: i)
        }
      case 5:
        if list[i].children == nil {
          blind(&list[i].body, &random)
        } else {
          blind(&list[i].header, &random)
        }
      case 6, 7:
        if !list[i].header.isEmpty {
          let at = random.below(list[i].header.count) & ~1
          let width = random.below(2) == 0 ? 2 : 4
          let old = read(list[i].header, at, width)
          write(&list[i].header, at, width, random.edge(length: list[i].body.count, near: old))
        }
      case 8, 9:
        if list[i].children == nil, !list[i].body.isEmpty {
          let width = random.below(3) == 0 ? 2 : 4
          let at = random.below(list[i].body.count) & ~(width - 1)
          let old = read(list[i].body, at, width)
          write(&list[i].body, at, width, random.edge(length: list[i].body.count, near: old))
        }
      default:
        // A very long run inside one chunk.
        if list[i].children == nil {
          let filler = [UInt8](
            repeating: random.pick([0, 1, 0x41, 0x7F, 0x80, 0xFF]), count: 1 << random.below(20))
          list[i].body.insert(contentsOf: filler, at: random.below(list[i].body.count + 1))
        }
      }
    }
  }

  // MARK: - Corpus

  /// Valid inputs built by the same fixtures as the other package tests.
  private struct Corpus {
    let documents: [Data]
    let tables: [Data]
    let ids: [UInt32] = [
      0x7F01_0000, 0x7F01_0001, 0x7F01_0002, 0x7F02_0000, 0x0101_0000, 0x7F01_FFFF, 0,
    ]
    private let contents: Data
    private let listing: Data

    init() throws {
      let manifest = binaryXML(
        Node(
          "manifest",
          [
            ("package", .string(playerPackage)), ("versionCode", .int(7)),
            ("versionCodeMajor", .int(1)), ("versionName", .string("1.0")),
            ("splitTypes", .string("a,b")),
          ],
          [
            Node("uses-sdk", [("minSdkVersion", .int(24)), ("targetSdkVersion", .int(35))]),
            Node("uses-permission", [("name", .string("android.permission.INTERNET"))]),
            Node("uses-permission", [("name", .divergent(raw: "a.b", typed: "c.d"))]),
            Node("uses-split", [("name", .string("feature"))]),
            Node(
              "application",
              [
                ("label", .reference(Int(labelID))), ("icon", .reference(Int(labelID))),
                ("hasCode", .bool(true)),
              ], [Node("activity", [("name", .string(".Main"))], [Node("intent-filter")])]),
          ]))
      let split = binaryXML(
        Node(
          "manifest",
          [
            ("package", .string(playerPackage)), ("split", .string("config.arm64_v8a")),
            ("versionCode", .int(7)), ("configForSplit", .string("")),
          ], [Node("application", [("hasCode", .bool(false))])]))
      let icon = binaryXML(
        Node(
          "adaptive-icon", [],
          [
            Node("background", [("drawable", .reference(Int(labelID)))]),
            Node("foreground", [("drawable", .reference(0x7F01_0001))]),
            Node("monochrome", [("drawable", .reference(0x7F01_0002))]),
          ]))
      documents = [manifest, split, icon, Self.utf8Manifest()]
      tables = [
        resourceTable(label: "res/icon.xml"), resourceTable(label: "Lecteur", language: "fr"),
        Self.table(flags: 0), Self.table(flags: 1), Self.table(flags: 2), Self.table(flags: 8),
      ]

      func apk(_ path: String, _ id: String, master: Bool, targeting: Data = Data()) -> Data {
        Hostile.field(
          2, Hostile.field(1, targeting), Hostile.field(2, Data(path.utf8)),
          Hostile.field(3, Hostile.field(1, Data(id.utf8)), Hostile.field(2, value: master ? 1 : 0)),
          Hostile.field(7, Hostile.field(1, Data(id.utf8)), Hostile.field(2, value: master ? 1 : 0)))
      }
      let french = Hostile.field(3, Hostile.field(1, Data("fr".utf8)))
      let minimum = Hostile.field(
        1, Hostile.field(1, Hostile.field(1, Hostile.field(1, Hostile.field(1, value: 21)))))
      let variant = Hostile.field(
        1, minimum,
        Hostile.field(
          2, apk("splits/base-master.apk", "", master: true),
          apk("splits/base-fr.apk", "config.fr", master: false, targeting: french)))
      let pack = Hostile.field(
        3, Hostile.field(1, Hostile.field(1, Data("levels".utf8)), Hostile.field(4, value: 1)),
        apk("asset-slices/levels-master.apk", "levels", master: true))
      contents = variant + pack
      let obb = "Android/obb/\(playerPackage)/main.7.\(playerPackage).obb"
      listing = Data(
        """
        {"package_name":"\(playerPackage)","version_code":7,
         "split_apks":[{"file":"base.apk","id":"base"},{"file":"fr.apk","id":"config.fr"}],
         "expansions":[{"file":"data.obb","install_path":"\(obb)"}]}
        """.utf8)
    }

    private static func utf8Manifest() -> Data {
      let strings = ["versionCode", "manifest", "package", playerPackage, "Jeu é 🎮"]
      var map = Data()
      map.append32(Int(AndroidAttribute.versionCode))
      var position = Data()
      position.append32(1)
      position.append32(-1)
      var start = Data()
      start.append32(-1)
      start.append32(1)
      for value in [20, 20, 2, 0, 0, 0] { start.append16(value) }
      for (name, raw, type, data) in [(2, 3, 0x03, 3), (0, -1, 0x10, 7)] {
        start.append32(-1)
        start.append32(name)
        start.append32(raw)
        start.append16(8)
        start.append16(type << 8)
        start.append32(data)
      }
      var end = Data()
      end.append32(-1)
      end.append32(1)
      return Fixture.chunk(
        .xml,
        Fixture.pool(strings, utf8: true) + Fixture.chunk(.xmlResourceMap, map)
          + Fixture.chunk(.xmlStartElement, header: position, start)
          + Fixture.chunk(.xmlEndElement, header: position, end))
    }

    /// Three entries in three configurations. `flags` picks sparse, 16 bit offset or compact.
    private static func table(flags: Int) -> Data {
      let strings = ["Player", "res/icon.png", "res/icon.xml"]
      func type(language: String, density: Int) -> Data {
        var config = Data(count: 64)
        config[0] = 64
        config.replaceSubrange(8..<(8 + language.utf8.count), with: language.utf8)
        config[14] = UInt8(truncatingIfNeeded: density)
        config[15] = UInt8(truncatingIfNeeded: density >> 8)
        let compact = flags == 8
        var entries = Data()
        var offsets = Data()
        for i in 0..<3 {
          if flags == 1 {
            offsets.append16(i)
            offsets.append16(entries.count / 4)
          } else if flags == 2 {
            offsets.append16(entries.count / 4)
          } else {
            offsets.append32(entries.count)
          }
          if compact {
            entries.append16(0)
            entries.append16(0x08 | (i == 2 ? 0x01 : 0x03) << 8)
            entries.append32(i == 2 ? 0x7F01_0000 : i)
          } else {
            entries.append16(8)
            entries.append16(0)
            entries.append32(0)
            entries.append16(8)
            entries.append16((i == 2 ? 0x01 : 0x03) << 8)
            entries.append32(i == 2 ? 0x7F01_0000 : i)
          }
        }
        while offsets.count % 4 != 0 { offsets.append(0) }
        var header = Data([1, UInt8(compact ? 0 : flags), 0, 0])
        header.append32(3)
        header.append32(84 + offsets.count)
        header.append(config)
        return Fixture.chunk(.tableType, header: header, offsets + entries)
      }
      var packageHeader = Data(count: 280)
      packageHeader[0] = 0x7F
      let package = Fixture.chunk(
        .tablePackage, header: packageHeader,
        type(language: "", density: 160) + type(language: "fr", density: 320)
          + type(language: "", density: 0xFFFE))
      return Fixture.chunk(
        .table, header: Data([1, 0, 0, 0]), Fixture.pool(strings, utf8: true) + package)
    }

    /// Separate files as a person selects them: a base, splits and game data.
    func loose(_ random: inout Random) throws -> [(String, Data)] {
      var files: [(String, Data)] = []
      let names = ["base.apk", "split.apk", "other.apk", "feature.apk"]
      for i in 0..<(1 + random.below(4)) {
        var document = random.pick([documents[0], documents[1], documents[1], documents[3]])
        if i > 0 && random.below(2) == 0 {
          let split = random.pick(["config.fr", "config.x86", "config.arm64_v8a", "feature", "feature"])
          document = binaryXML(
            Node(
              "manifest",
              [("package", .string(playerPackage)), ("split", .string(split))]
                + (random.below(4) == 0 ? [] : [("versionCode", .int(random.pick([7, 7, 8, 0])))])))
        }
        if random.below(3) == 0 { Mutator.chunks(&document, &random) }
        var apk = try zip([ZipFile("AndroidManifest.xml", document, deflated: random.below(2) == 0)])
        if random.below(16) == 0 { Self.records(&apk, &random) }
        files.append((names[i], apk))
      }
      let obb = "\(random.pick(["main", "patch", "Main"])).\(random.pick([7, 7, 8])).\(playerPackage).obb"
      if random.below(2) == 0 { files.append((obb, Data("game".utf8))) }
      if random.below(6) == 0 { files.append((random.pick(["x.obb", "main.4294967303.\(playerPackage).obb"]), Data())) }
      if random.below(2) == 0 { files.reverse() }
      return files
    }

    /// A package with one part damaged, so the damage passes the archive's own checksums, or
    /// with the archive's records damaged.
    func package(_ random: inout Random) throws -> (name: String, data: Data) {
      var manifest = documents[0]
      var table = tables[random.below(tables.count)]
      var icon = documents[2]
      var toc = contents
      var json = listing
      var split = documents[1]
      let damage = random.below(9)
      switch damage {
      case 0: Mutator.chunks(&manifest, &random)
      case 1: Mutator.chunks(&table, &random)
      case 2: Mutator.chunks(&icon, &random)
      case 3: Mutator.several(&toc, &random)
      case 4: Self.text(&json, &random)
      case 5: Mutator.chunks(&split, &random)
      default: break  // The archive itself.
      }
      func inner(_ name: String? = nil, _ document: Data) throws -> Data {
        try zip([ZipFile("AndroidManifest.xml", document, deflated: random.below(2) == 0)])
      }
      let libraries = ZipFile("lib/arm64-v8a/libplayer.so", Data("code".utf8))
      var files: [ZipFile] = [
        ZipFile("AndroidManifest.xml", manifest, deflated: random.below(2) == 0),
        ZipFile("resources.arsc", table, deflated: random.below(4) == 0),
        ZipFile("res/icon.xml", icon), ZipFile("res/icon.png", Data("png".utf8)), libraries,
      ]
      var name = "player.apk"
      let kind = damage == 3 ? 1 : damage == 4 ? 2 : damage == 5 ? 1 + random.below(2) : random.below(3)
      let french = try inner(nil, split)
      if kind == 1 {
        name = "player.apks"
        let levels = try makeAPK(split: "levels")
        files = [
          ZipFile("splits/base-master.apk", try zip(files), deflated: random.below(3) == 0),
          ZipFile("splits/base-fr.apk", french, deflated: random.below(2) == 0),
          ZipFile("asset-slices/levels-master.apk", levels), ZipFile("toc.pb", toc),
        ]
      } else if kind == 2 {
        name = "player.xapk"
        files = [
          ZipFile("manifest.json", json), ZipFile("base.apk", try zip(files)),
          ZipFile("fr.apk", french, deflated: random.below(2) == 0),
          ZipFile("data.obb", Data("game data".utf8), deflated: true),
        ]
        if random.below(3) == 0 {
          // No listing: game data is found by its path.
          files[0] = ZipFile(
            "manifest.json", Data(#"{"package_name":"\#(playerPackage)"}"#.utf8))
          let names = ["main.7.\(playerPackage).obb", "PATCH.OBB", "sub/a.obb", "a.OBB", ".obb"]
          files[3] = ZipFile(
            "\(random.pick(["Android/obb", "android/OBB"]))/\(playerPackage)/\(random.pick(names))",
            Data("game data".utf8), deflated: true)
          files.removeAll { $0.path == "base.apk" || $0.path == "fr.apk" }
          files += [ZipFile("base.apk", try inner(nil, documents[0]))]
        }
      }
      if random.below(12) == 0 {
        // Odd entry names and sizes.
        let i = random.below(files.count)
        let old = files[i]
        var path = old.path
        var claimed: Int?
        switch random.below(4) {
        case 0:
          let odd = [
            "../", "/", "\\", "\u{301}", "\u{202E}", "a/", ".", "..", "é", " ", "\t", "%00", ":",
          ]
          let at = path.index(path.startIndex, offsetBy: random.below(path.count + 1))
          path.insert(contentsOf: random.pick(odd), at: at)
        case 1: path = String(repeating: "n", count: 1 << random.below(16)) + path
        case 2:
          claimed = Int(
            truncatingIfNeeded: random.edge(length: old.data.count, near: UInt64(old.data.count)))
            & 0xFFFF_FFFF
        default:
          files.append(
            ZipFile(random.below(2) == 0 ? path : path.uppercased(), old.data, deflated: old.deflated))
        }
        files[i] = ZipFile(path, old.data, deflated: old.deflated, claimedSize: claimed)
      }
      var data = try zip(files)
      if damage > 5 || random.below(16) == 0 {
        Self.records(&data, &random)
      }
      return (name, data)
    }

    /// Damage aimed at the fields of ZIP records, or anywhere.
    private static func records(_ data: inout Data, _ random: inout Random) {
      var bytes = [UInt8](data)
      for _ in 0..<(1 + random.below(3)) {
        let marks = bytes.count < 4 ? [] : (0..<(bytes.count - 3)).filter {
          bytes[$0] == 0x50 && bytes[$0 + 1] == 0x4B && bytes[$0 + 2] < 8
        }
        if marks.isEmpty || random.below(4) == 0 {
          Mutator.blind(&bytes, &random)
          continue
        }
        let at = random.pick(marks) + 4 + random.below(42)
        let width = random.pick([1, 2, 4, 4, 8])
        Mutator.write(
          &bytes, at, width,
          random.edge(length: bytes.count, near: Mutator.read(bytes, at, width)))
      }
      data = Data(bytes)
    }

    private static func text(_ json: inout Data, _ random: inout Random) {
      var text = String(decoding: json, as: UTF8.self)
      let pieces = [
        "null", "1e999", "-1", "\"\"", "[]", "{}", "\"..\"", "\"\\u0000\"", "\"\\ud800\"",
        "\"Android/obb/com.example.player/../x.obb\"", "\"base.apk\"", "\"data.obb\"",
        String(repeating: "[", count: 1 << random.below(14)),
        "\"" + String(repeating: "x", count: 1 << random.below(16)) + "\"",
      ]
      switch random.below(3) {
      case 0:
        let at = text.index(text.startIndex, offsetBy: random.below(text.count))
        text.insert(contentsOf: random.pick(pieces), at: at)
        json = Data(text.utf8)
      case 1:
        let quoted = text.ranges(of: #/"[^"]*"/#)
        if !quoted.isEmpty { text.replaceSubrange(random.pick(quoted), with: random.pick(pieces)) }
        json = Data(text.utf8)
      default: Mutator.several(&json, &random)
      }
    }
  }

  /// The corpus uses the chunk and pool builders of `Fixtures.swift` under another name, as
  /// `Mutator` has members called `chunk` too.
  private enum Fixture {
    static func chunk(_ type: ChunkType, header: Data = Data(), _ body: Data) -> Data {
      var output = Data()
      output.append16(Int(type.rawValue))
      output.append16(8 + header.count)
      output.append32(8 + header.count + body.count)
      output.append(header)
      output.append(body)
      return output
    }

    static func pool(_ strings: [String], utf8: Bool) -> Data {
      stringPool(strings, utf8: utf8)
    }
  }

  // MARK: - Limits

  /// Ends the process when one case runs or grows too far. The status file names the case, also
  /// after a trap. The memory limit works only on Linux.
  private final class Watchdog: Sendable {
    private let current = Mutex<(seed: UInt64, started: Double?)>((0, nil))
    private let descriptor: Int32

    init(seconds: Double, bytes: Int, status: String?) {
      descriptor = status.map { open($0, O_WRONLY | O_CREAT, 0o600) } ?? -1
      Thread.detachNewThread { [self] in
        while true {
          usleep(20_000)
          let (seed, started) = current.withLock { $0 }
          guard let started else { continue }
          if Self.now() - started > seconds { stop("time", seed, 90) }
          if Self.resident() > bytes { stop("memory", seed, 91) }
        }
      }
    }

    func begin(_ seed: UInt64) {
      if descriptor >= 0 {
        var value = seed
        _ = pwrite(descriptor, &value, 8, 0)
      }
      current.withLock { $0 = (seed, Self.now()) }
    }

    func end() { current.withLock { $0.started = nil } }

    private func stop(_ why: String, _ seed: UInt64, _ status: Int32) {
      FileHandle.standardError.write(Data("FUZZ limit \(why) seed=\(seed)\n".utf8))
      _exit(status)
    }

    private static func now() -> Double {
      var time = timespec()
      clock_gettime(CLOCK_MONOTONIC, &time)
      return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    private static func resident() -> Int {
      #if os(Linux)
        guard let text = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8),
          let pages = text.split(separator: " ").dropFirst().first.flatMap({ Int($0) })
        else { return 0 }
        return pages * Int(getpagesize())
      #else
        return 0
      #endif
    }
  }
#endif
