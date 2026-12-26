#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  enum Hostile {
    static let numbers: [UInt64] = [0, 1, 1 << 16, 1 << 31, (1 << 32) - 1, 1 << 63]

    static func little(_ number: UInt64, _ width: Int) -> Data {
      Data((0..<width).map { UInt8(truncatingIfNeeded: number >> (8 * $0)) })
    }

    static func resized(_ data: Data) -> Data {
      guard data.count >= 8 else { return data }
      var result = data
      result.replaceSubrange(4..<8, with: little(UInt64(data.count), 4))
      return result
    }

    // MARK: ZIP

    /// The fields of one archive that a writer can lie about.
    struct Zip {
      var entries: [Data] = []
      var records: [Data] = []
      private var length = 0

      init(_ files: [(name: String, data: Data)] = []) {
        for file in files { add(file.name, file.data) }
      }

      mutating func add(_ name: String, _ data: Data) {
        add(Array(name.utf8), data)
      }

      mutating func add(_ name: [UInt8], _ data: Data, extra: Data = Data()) {
        var fields = Data()
        for value in [20, 0, 0, 0, 0x21] { fields.append16(value) }
        fields.append32(Int(CRC32.checksum(data)))
        fields.append32(data.count)
        fields.append32(data.count)
        fields.append16(name.count)

        var record = Data()
        record.append32(0x0201_4B50)
        record.append16(20)
        record.append(fields)
        record.append16(extra.count)
        record.append(Data(count: 10))  // Comment, disk and file attributes
        record.append32(length)
        record.append(contentsOf: name)
        record.append(extra)
        records.append(record)

        var entry = Data()
        entry.append32(0x0403_4B50)
        entry.append(fields)
        entry.append16(0)
        entry.append(contentsOf: name)
        entry.append(data)
        entries.append(entry)
        length += entry.count
      }

      var body: Data { entries.reduce(Data(), +) }
      var directory: Data { records.reduce(Data(), +) }

      static func end(count: Int, size: Int, offset: Int, comment: Data = Data()) -> Data {
        var record = Data()
        record.append32(0x0605_4B50)
        for value in [0, 0, count, count] { record.append16(value) }
        record.append32(size)
        record.append32(offset)
        record.append16(comment.count)
        return record + comment
      }

      /// The ZIP64 end record and the locator that follows it.
      static func end64(count: Int, size: Int, offset: Int, at position: Int) -> Data {
        var record = Data()
        record.append32(0x0606_4B50)
        record.append(little(44, 8))  // Bytes left in this record
        record.append16(45)
        record.append16(45)
        record.append32(0)
        record.append32(0)
        for value in [count, count, size, offset] { record.append(little(UInt64(value), 8)) }
        record.append32(0x0706_4B50)
        record.append32(0)
        record.append(little(UInt64(position), 8))
        record.append32(1)
        return record
      }

      var data: Data {
        let body = body
        return body + directory
          + Self.end(count: records.count, size: directory.count, offset: body.count)
      }
    }

    // MARK: Protocol buffers

    /// A length-delimited field.
    static func field(_ number: Int, _ parts: Data...) -> Data {
      let bytes = parts.reduce(Data(), +)
      return varint(UInt64(number << 3 | 2)) + varint(UInt64(bytes.count)) + bytes
    }

    static func field(_ number: Int, value: UInt64) -> Data {
      varint(UInt64(number << 3)) + varint(value)
    }

    static func varint(_ number: UInt64) -> Data {
      var number = number
      var result = Data()
      while number >= 128 {
        result.append(UInt8(number & 127) | 128)
        number >>= 7
      }
      result.append(UInt8(number))
      return result
    }
  }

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
#endif
