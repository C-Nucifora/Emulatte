#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  /// Shapes that damage at random would take a long time to hit. `accepted` is nil where either
  /// answer is safe, and the input only has to be answered.
  extension HostileCampaignTests {
    struct Shape {
      let name: String
      let accepted: Bool?
      var file = "player.apk"
      let data: Data

      init(_ name: String, _ accepted: Bool?, _ data: Data, file: String = "player.apk") {
        self.name = name
        self.accepted = accepted
        self.data = data
        self.file = file
      }
    }

    @Test func hostileShapes() throws {
      let shapes = try zipShapes() + xmlShapes() + resourceShapes() + listingShapes()
      try Inspection.run { inspection in
        for shape in shapes {
          let accepted = inspection.open((shape.file, shape.data), shape.name)
          if let expected = shape.accepted {
            #expect(accepted == expected, "\(shape.name)")
          }
        }
      }
    }

    // MARK: ZIP

    private var manifest: Data {
      binaryXML(Node("manifest", [("package", .string(playerPackage))]))
    }

    private func zipShapes() throws -> [Shape] {
      let name = "AndroidManifest.xml"
      let valid = Hostile.Zip([(name, manifest)])
      let body = valid.body
      let directory = valid.directory
      let end = body.count + directory.count
      let archive = valid.data
      func patched(_ offset: Int, _ number: UInt64, _ width: Int) -> Data {
        var result = archive
        result.replaceSubrange(offset..<offset + width, with: Hostile.little(number, width))
        return result
      }
      var shapes: [Shape] = [Shape("valid", true, archive)]

      // Every count, size and offset at every edge value. (where, width, true value)
      let fields: [(String, Int, Int, Int)] = [
        ("end count", end + 8, 2, 1), ("end total", end + 10, 2, 1),
        ("end size", end + 12, 4, directory.count), ("end offset", end + 16, 4, body.count),
        ("directory compressed", body.count + 20, 4, manifest.count),
        ("directory size", body.count + 24, 4, manifest.count),
        ("directory offset", body.count + 42, 4, 0),
        ("local compressed", 18, 4, manifest.count), ("local size", 22, 4, manifest.count),
      ]
      for (field, offset, width, truth) in fields {
        for number in Hostile.numbers {
          let kept = number & (1 << (8 * width) - 1)
          shapes.append(
            Shape("\(field) = \(number)", kept == truth, patched(offset, number, width)))
        }
      }

      // The local header disagrees with the directory. (field, offset, width)
      for (field, offset) in [("flags", 6), ("method", 8), ("checksum", 14), ("name", 30)] {
        shapes.append(Shape("local \(field) differs", false, patched(offset, 0x0808, 2)))
      }

      // Each value of a ZIP64 field.
      for position in 0..<3 {
        for number in Hostile.numbers {
          var values = [UInt64(manifest.count), UInt64(manifest.count), 0]
          let truth = values[position]
          values[position] = number
          shapes.append(
            Shape("ZIP64 value \(position) = \(number)", number == truth, zip64(values)))
        }
      }

      var twice = Hostile.Zip([(name, manifest), ("assets/a", Data("a".utf8))])
      twice.add("assets/a", Data("b".utf8))
      shapes.append(Shape("duplicate entry", false, twice.data))

      var shared = Hostile.Zip([(name, manifest), ("assets/a", Data("a".utf8))])
      // A second name for the same bytes.
      var alias = shared.records[1]
      alias[alias.index(before: alias.endIndex)] = UInt8(ascii: "b")
      shared.records.append(alias)
      shapes.append(Shape("overlapping entries", false, shared.data))

      // A comment that holds an end record of its own. Android reads the last one it finds.
      let inner = Hostile.Zip.end(count: 0, size: 0, offset: 0)
      let outer = Hostile.Zip.end(
        count: 1, size: directory.count, offset: body.count, comment: inner)
      shapes.append(Shape("end record inside the comment", false, body + directory + outer))
      let short = Hostile.Zip.end(
        count: 1, size: directory.count, offset: body.count, comment: inner + Data([0]))
      shapes.append(Shape("stray end record in the comment", nil, body + directory + short))

      shapes.append(
        Shape(
          "expands past its declared size", false,
          try zip([
            ZipFile(name, manifest),
            ZipFile("resources.arsc", Data(count: 1 << 20), deflated: true, claimedSize: 16),
          ])))

      let names: [(String, [UInt8])] = [
        ("parent", Array("../a".utf8)), ("inner parent", Array("a/../b".utf8)),
        ("absolute", Array("/a".utf8)), ("back slash", Array(#"a\b"#.utf8)),
        ("control character", [0x61, 0x01]), ("NUL", [0x61, 0x00]),
        ("invalid UTF-8", [0xC3, 0x28]), ("empty", []),
      ]
      for (label, bytes) in names {
        var zip = Hostile.Zip([(name, manifest)])
        zip.add(bytes, Data())
        shapes.append(Shape("\(label) in a name", false, zip.data))
      }
      // Android tells these apart.
      let cases = Hostile.Zip([
        (name, manifest), ("assets/a", Data()), ("assets/A", Data()),
      ])
      shapes.append(Shape("names that differ in case", true, cases.data))

      let nested = try zip([ZipFile("base.apk", try makeAPK())])
      shapes.append(
        Shape(
          "archive inside an APK", true,
          try makeAPK(files: [ZipFile("assets/inner.apk", nested)])))
      shapes.append(
        Shape(
          "archive inside a bundled APK", false, try zip([ZipFile("base.apk", nested)]),
          file: "player.apks"))
      return shapes
    }

    /// One entry whose directory record defers all three values to ZIP64.
    private func zip64(_ values: [UInt64]) -> Data {
      var extra = Data()
      extra.append16(1)
      extra.append16(24)
      for value in values { extra.append(Hostile.little(value, 8)) }
      var zip = Hostile.Zip()
      zip.add(Array("AndroidManifest.xml".utf8), manifest, extra: extra)
      var record = zip.records[0]
      for offset in [20, 24, 42] {
        record.replaceSubrange(offset..<offset + 4, with: Hostile.little(0xFFFF_FFFF, 4))
      }
      let body = zip.body
      return body + record + Hostile.Zip.end(count: 1, size: record.count, offset: body.count)
    }

    // MARK: Binary XML

    private func xmlShapes() throws -> [Shape] {
      func apk(_ document: Data) throws -> Data {
        try zip([ZipFile("AndroidManifest.xml", document, deflated: true)])
      }
      let valid = manifest
      // The string pool follows the eight-byte document header.
      func patched(_ offset: Int, _ number: UInt64, _ width: Int = 4) -> Data {
        var result = valid
        result.replaceSubrange(offset..<offset + width, with: Hostile.little(number, width))
        return result
      }
      let pool = 8
      var shapes: [Shape] = [
        Shape("chunk smaller than its header", false, try apk(patched(pool + 4, 4))),
        Shape("chunk larger than the file", false, try apk(patched(pool + 4, 0x7FFF_FFFF))),
        Shape("header larger than its chunk", false, try apk(patched(pool + 2, 0xFFFF, 2))),
        Shape("empty chunk", false, try apk(patched(pool + 4, 0))),
        Shape("string count that overflows", false, try apk(patched(pool + 8, 0xFFFF_FFFF))),
        Shape("style count that overflows", false, try apk(patched(pool + 12, 0x8000_0000))),
        Shape("strings outside the pool", false, try apk(patched(pool + 20, 0xFFFF_FFFF))),
        Shape("string offset outside the pool", false, try apk(patched(pool + 28, 0xFFFF_FFFF))),
      ]

      // The attribute table of the only element: start, size of each and count.
      let element = try #require(valid.range(of: Data([0x02, 0x01, 0x10, 0x00]))).lowerBound
      var wide = valid
      for offset in [24, 26, 28] {
        wide.replaceSubrange(
          element + offset..<element + offset + 2, with: Hostile.little(0xFFFF, 2))
      }
      shapes.append(Shape("attribute count that overflows", false, try apk(wide)))
      shapes.append(Shape("20,000 nested elements", true, try apk(nested(20_000))))

      func holding(_ attributes: [(String, Node.Value)], _ children: [Node] = []) throws -> Data {
        try apk(binaryXML(Node("manifest", attributes, children)))
      }
      let package = ("package", Node.Value.string(playerPackage))
      shapes += [
        Shape("package is a number", false, try holding([("package", .int(5))])),
        Shape("package is a reference", false, try holding([("package", .reference(labelID))])),
        Shape("split is a number", false, try holding([package, ("split", .int(5))])),
        Shape("version is text", false, try holding([package, ("versionCode", .string("x"))])),
        Shape(
          "version is a reference", false,
          try holding([package, ("versionCode", .reference(labelID))])),
        Shape(
          "label is a number", true,
          try holding([package], [Node("application", [("label", .int(5))])])),
        Shape(
          "permission is a reference", true,
          try holding([package], [Node("uses-permission", [("name", .reference(labelID))])])),
      ]
      return shapes
    }

    /// A manifest with `depth` elements, each inside the one before.
    private func nested(_ depth: Int) -> Data {
      var position = Data()
      position.append32(1)
      position.append32(-1)
      var start = Data()
      start.append32(-1)
      start.append32(0)
      for value in [20, 20, 0, 0, 0, 0] { start.append16(value) }
      var end = Data()
      end.append32(-1)
      end.append32(0)
      let open = chunk(.xmlStartElement, header: position, start)
      let close = chunk(.xmlEndElement, header: position, end)
      // The root needs a package name, so it comes from the ordinary writer.
      var document = binaryXML(Node("manifest", [("package", .string(playerPackage))]))
      let inside = document.count - close.count
      var children = Data()
      for _ in 0..<depth { children.append(open) }
      for _ in 0..<depth { children.append(close) }
      document.insert(contentsOf: children, at: inside)
      return Hostile.resized(document)
    }

    // MARK: Resource table

    private func resourceShapes() throws -> [Shape] {
      func apk(_ resources: Data) throws -> Data {
        try makeAPK(
          children: [Node("application", [("label", .reference(labelID))])],
          files: [ZipFile("resources.arsc", resources)])
      }
      let valid = resourceTable(label: "Deep")
      // The type chunk ends with its offsets and one entry of 16 bytes, after 84 bytes of header.
      let type = valid.count - 104
      func patched(_ offset: Int, _ number: UInt64) -> Data {
        var result = valid
        result.replaceSubrange(offset..<offset + 4, with: Hostile.little(number, 4))
        return result
      }
      var shapes: [Shape] = [
        Shape("entry count that overflows", false, try apk(patched(type + 12, 0xFFFF_FFFF))),
        Shape("entries outside the chunk", false, try apk(patched(type + 16, 0xFFFF_FFFF))),
        Shape("configuration outside the chunk", false, try apk(patched(type + 20, 0xFFFF_FFFF))),
        Shape("entry offset outside the chunk", true, try apk(patched(type + 84, 0x7FFF_FFFF))),
        Shape("chunk larger than the table", false, try apk(patched(type + 4, 0x7FFF_FFFF))),
      ]
      // The value becomes a reference: to itself, and to nothing.
      for (name, target) in [("itself", labelID), ("nothing", 0x7F01_FFFF)] {
        var table = patched(valid.count - 4, UInt64(target))
        table[table.count - 5] = 1
        shapes.append(Shape("reference to \(name)", true, try apk(table)))
      }
      return shapes
    }

    // MARK: Archive manifests

    private func listingShapes() throws -> [Shape] {
      func xapk(_ name: String, _ accepted: Bool?, _ listing: String) throws -> Shape {
        Shape(
          "manifest.json with \(name)", accepted,
          try zip([
            ZipFile("manifest.json", Data(listing.utf8)), ZipFile("base.apk", try makeAPK()),
          ]), file: "player.xapk")
      }
      let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
      return [
        try xapk("nothing but braces", true, "{}"),
        try xapk("a number for a list", false, #"{"split_apks":5}"#),
        try xapk("text for a list", false, #"{"expansions":"x"}"#),
        try xapk("a number for a name", false, #"{"split_apks":[{"file":5}]}"#),
        try xapk("an object for a package", false, #"{"package_name":{}}"#),
        try xapk("a list at the top", false, "[]"),
        try xapk("huge numbers", nil, #"{"version_code":1e999,"size":123456789012345678901234}"#),
        try xapk("a repeated key", nil, #"{"package_name":"a.b","package_name":"c.d"}"#),
        try xapk("100,000 nested lists", nil, "{\"unused\":\(deep)}"),
      ]
    }
  }
#endif
