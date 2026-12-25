#if canImport(APKInspector)
  import Foundation

  @testable import APKInspector

  /// Damaged copies of small valid files, built from a seed so every run and machine gets the same
  /// bytes.
  enum Hostile {
    typealias Case = (label: String, data: Data)

    /// Counts and sizes that sit on the edges of 16, 32 and 64 bit fields.
    static let numbers: [UInt64] = [0, 1, 1 << 16, 1 << 31, (1 << 32) - 1, 1 << 63]

    /// SplitMix64.
    struct Seeded: RandomNumberGenerator {
      private var state: UInt64

      init(_ seed: UInt64) { state = seed }

      mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ value >> 30) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ value >> 27) &* 0x94D0_49BB_1331_11EB
        return value ^ value >> 31
      }
    }

    /// The first `length` bytes, for every length short of the whole.
    static func truncations(_ data: Data) -> [Case] {
      (0..<data.count).map { ("cut to \($0)", Data(data.prefix($0))) }
    }

    /// One byte changed at every offset: to a seeded value, and with its top bit flipped.
    static func byteChanges(_ data: Data, seed: UInt64) -> [Case] {
      var random = Seeded(seed)
      let bytes = [UInt8](data)
      return bytes.indices.flatMap { offset in
        [bytes[offset] &+ UInt8.random(in: 1...255, using: &random), bytes[offset] ^ 0x80].map {
          var changed = bytes
          changed[offset] = $0
          return ("byte \(offset) = \($0)", Data(changed))
        }
      }
    }

    /// An edge value written over two, four or eight bytes at every second offset. Fields of the
    /// formats here start at even offsets within their records.
    static func edgeNumbers(_ data: Data, seed: UInt64) -> [Case] {
      var random = Seeded(seed)
      return stride(from: 0, to: data.count - 1, by: 2).flatMap { offset in
        [2, 4, 8].compactMap { width -> Case? in
          guard offset + width <= data.count else { return nil }
          let number = numbers.randomElement(using: &random)!
          var changed = data
          changed.replaceSubrange(offset..<offset + width, with: little(number, width))
          return ("u\(width * 8) at \(offset) = \(number)", changed)
        }
      }
    }

    /// Several changes at once, which single ones cannot reach.
    static func scrambles(_ data: Data, seed: UInt64, count: Int) -> [Case] {
      var random = Seeded(seed)
      return (0..<count).map { index in
        var changed = data
        for _ in 0..<Int.random(in: 2...6, using: &random) {
          let width = [1, 2, 4].randomElement(using: &random)!
          let offset = Int.random(in: 0...(changed.count - width), using: &random)
          let number =
            Bool.random(using: &random)
            ? numbers.randomElement(using: &random)!
            : UInt64.random(in: 0...UInt64(changed.count), using: &random)
          changed.replaceSubrange(offset..<offset + width, with: little(number, width))
        }
        return ("scramble \(index)", changed)
      }
    }

    static func little(_ number: UInt64, _ width: Int) -> Data {
      Data((0..<width).map { UInt8(truncatingIfNeeded: number >> (8 * $0)) })
    }

    /// Makes the length at offset 4 of binary XML or a resource table match again, so that a cut
    /// document gets past the first check.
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
#endif
