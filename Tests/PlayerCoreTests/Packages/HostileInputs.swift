#if canImport(APKInspector)
  import Foundation

  @testable import APKInspector

  enum Hostile {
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
    }
  }

  struct Inspection {
    static func cpuSeconds() -> Double {
      var time = timespec()
      clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
      return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
  }
#endif
