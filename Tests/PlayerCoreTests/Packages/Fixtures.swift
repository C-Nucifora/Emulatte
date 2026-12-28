#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  let playerPackage = "com.example.player"

  /// The single string resource written by `resourceTable`.
  let labelID = 0x7F01_0000

  // MARK: Packages

  func makeAPK(
    _ package: String = playerPackage, split: String? = nil, version: Int? = 7,
    attributes: [(String, Node.Value)] = [], children: [Node] = [], abis: [String] = [],
    files: [ZipFile] = [], deflated: Bool = false
  ) throws -> Data {
    var identity: [(String, Node.Value)] = [("package", .string(package))]
    if let split { identity.append(("split", .string(split))) }
    if let version { identity.append(("versionCode", .int(version))) }
    var contents = children
    if split == nil && !children.contains(where: { $0.name == "uses-sdk" }) {
      contents.insert(Node("uses-sdk", [("targetSdkVersion", .int(35))]), at: 0)
    }
    let manifest = binaryXML(Node("manifest", identity + attributes, contents))
    let libraries = abis.map { ZipFile("lib/\($0)/libplayer.so", Data($0.utf8)) }
    return try zip(
      [ZipFile("AndroidManifest.xml", manifest, deflated: deflated)] + libraries + files)
  }

  func withFiles(_ contents: [(String, Data)], _ test: ([URL]) throws -> Void) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(
      path: "APKInspector-\(UUID().uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer {
      do { try files.removeItem(at: root) } catch { Issue.record(error) }
    }
    let urls = try contents.map { name, data in
      let url = root.appending(path: name)
      try data.write(to: url)
      return url
    }
    try test(urls)
  }

  // MARK: ZIP

  struct ZipFile {
    let path: String
    let data: Data
    let deflated: Bool
    /// A forged uncompressed size.
    let claimedSize: Int?

    init(_ path: String, _ data: Data, deflated: Bool = false, claimedSize: Int? = nil) {
      self.path = path
      self.data = data
      self.deflated = deflated
      self.claimedSize = claimedSize
    }
  }

  func zip(_ files: [ZipFile]) throws -> Data {
    var output = Data()
    var directory = Data()
    for file in files {
      #if canImport(Darwin)
        // Foundation's zlib algorithm emits the raw DEFLATE stream that ZIP expects.
        let payload =
          try file.deflated ? (file.data as NSData).compressed(using: .zlib) as Data : file.data
      #else
        let payload = try file.deflated ? deflateFixture(file.data) : file.data
      #endif
      var fields = Data()
      for value in [20, 0, file.deflated ? 8 : 0, 0, 0x21] { fields.append16(value) }
      fields.append32(Int(CRC32.checksum(file.data)))
      fields.append32(payload.count)
      fields.append32(file.claimedSize ?? file.data.count)
      fields.append16(file.path.utf8.count)
      fields.append16(0)

      directory.append32(0x0201_4B50)
      directory.append16(20)
      directory.append(fields)
      directory.append(Data(count: 10))  // Comment, disk and file attributes
      directory.append32(output.count)
      directory.append(contentsOf: file.path.utf8)

      output.append32(0x0403_4B50)
      output.append(fields)
      output.append(contentsOf: file.path.utf8)
      output.append(payload)
    }
    let offset = output.count
    output.append(directory)
    output.append32(0x0605_4B50)
    for value in [0, 0, files.count, files.count] { output.append16(value) }
    output.append32(directory.count)
    output.append32(offset)
    output.append16(0)
    return output
  }

  // MARK: Android resources

  struct Node {
    enum Value {
      case string(String)
      case int(Int)
      case bool(Bool)
      case reference(Int)
      /// A string whose raw text differs from its typed value. Android reads one or the other,
      /// depending on the attribute.
      case divergent(raw: String, typed: String)
    }

    let name: String
    let attributes: [(String, Value)]
    let children: [Node]

    init(_ name: String, _ attributes: [(String, Value)] = [], _ children: [Node] = []) {
      self.name = name
      self.attributes = attributes
      self.children = children
    }
  }

  private let androidIDs: [String: UInt32] = [
    "label": AndroidAttribute.label,
    "name": AndroidAttribute.name,
    "versionCode": AndroidAttribute.versionCode,
    "versionCodeMajor": AndroidAttribute.versionCodeMajor,
    "versionName": AndroidAttribute.versionName,
    "minSdkVersion": AndroidAttribute.minSdkVersion,
    "targetSdkVersion": AndroidAttribute.targetSdkVersion,
    "isFeatureSplit": AndroidAttribute.isFeatureSplit,
    "isSplitRequired": AndroidAttribute.isSplitRequired,
    "requiredSplitTypes": AndroidAttribute.requiredSplitTypes,
    "splitTypes": AndroidAttribute.splitTypes,
    "icon": AndroidAttribute.icon,
  ]

  func binaryXML(_ root: Node) -> Data {
    var strings: [String] = []
    func index(_ string: String) -> Int {
      if let found = strings.firstIndex(of: string) { return found }
      strings.append(string)
      return strings.count - 1
    }
    // The resource map covers a prefix of the pool, so framework attribute names come first.
    func collectNames(_ node: Node) {
      for (name, _) in node.attributes where androidIDs[name] != nil { _ = index(name) }
      node.children.forEach(collectNames)
    }
    collectNames(root)
    var resourceMap = Data()
    for name in strings { resourceMap.append32(Int(androidIDs[name, default: 0])) }

    var position = Data()  // Line number and comment
    position.append32(1)
    position.append32(-1)
    var elements = Data()
    func write(_ node: Node) {
      var start = Data()
      start.append32(-1)
      start.append32(index(node.name))
      for value in [20, 20, node.attributes.count, 0, 0, 0] { start.append16(value) }
      for (name, value) in node.attributes {
        let type: Int
        let data: Int
        var raw = -1
        switch value {
        case .string(let string):
          type = 0x03
          data = index(string)
          raw = data
        case .int(let int):
          type = 0x10
          data = int
        case .bool(let bool):
          type = 0x12
          data = bool ? -1 : 0
        case .reference(let id):
          type = 0x01
          data = id
        case .divergent(let text, let typed):
          type = 0x03
          data = index(typed)
          raw = index(text)
        }
        let isFramework = androidIDs[name] != nil
        start.append32(isFramework ? index("http://schemas.android.com/apk/res/android") : -1)
        start.append32(index(name))
        start.append32(raw)
        start.appendValue(type: type, data: data)
      }
      elements.append(chunk(.xmlStartElement, header: position, start))
      node.children.forEach(write)
      var end = Data()
      end.append32(-1)
      end.append32(index(node.name))
      elements.append(chunk(.xmlEndElement, header: position, end))
    }
    write(root)
    let pool = stringPool(strings, utf8: false)
    return chunk(.xml, pool + chunk(.xmlResourceMap, resourceMap) + elements)
  }

  /// A resources.arsc holding `labelID` for one two-letter language, or the default.
  func resourceTable(label: String, language: String = "") -> Data {
    var config = Data(count: 64)
    config[0] = 64
    config.replaceSubrange(8..<(8 + language.utf8.count), with: language.utf8)
    var typeHeader = Data([1, 0, 0, 0])
    typeHeader.append32(1)  // Entry count
    typeHeader.append32(88)  // This 84-byte header, then one entry offset
    typeHeader.append(config)
    var entry = Data()
    entry.append32(0)  // Entry offset
    entry.append16(8)
    entry.append16(0)
    entry.append32(0)
    entry.appendValue(type: 0x03, data: 0)

    var packageHeader = Data(count: 280)
    packageHeader[0] = 0x7F
    let package = chunk(
      .tablePackage, header: packageHeader, chunk(.tableType, header: typeHeader, entry))
    return chunk(.table, header: Data([1, 0, 0, 0]), stringPool([label], utf8: true) + package)
  }

  func chunk(_ type: ChunkType, header: Data = Data(), _ body: Data) -> Data {
    var output = Data()
    output.append16(Int(type.rawValue))
    output.append16(8 + header.count)
    output.append32(8 + header.count + body.count)
    output.append(header)
    output.append(body)
    return output
  }

  /// Strings must be shorter than 128 bytes.
  func stringPool(_ strings: [String], utf8: Bool) -> Data {
    var offsets = Data()
    var contents = Data()
    for string in strings {
      offsets.append32(contents.count)
      if utf8 {
        contents.append(UInt8(string.utf16.count))
        contents.append(UInt8(string.utf8.count))
        contents.append(contentsOf: string.utf8)
        contents.append(0)
      } else {
        contents.append16(string.utf16.count)
        for unit in string.utf16 { contents.append16(Int(unit)) }
        contents.append16(0)
      }
    }
    while contents.count % 4 != 0 { contents.append(0) }
    var header = Data()
    for value in [strings.count, 0, utf8 ? 0x100 : 0, 28 + offsets.count, 0] {
      header.append32(value)
    }
    return chunk(.stringPool, header: header, offsets + contents)
  }

  extension Data {
    mutating func append16(_ value: Int) {
      append(UInt8(truncatingIfNeeded: value))
      append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func append32(_ value: Int) {
      append16(value)
      append16(value >> 16)
    }

    /// Res_value: size, a zero byte, type and data.
    fileprivate mutating func appendValue(type: Int, data: Int) {
      append16(8)
      append16(type << 8)
      append32(data)
    }
  }
#endif
