import Compression
import Foundation

let bufferSize = 64 << 10

enum XZ {
  static func decode(_ input: FileHandle, size: Int, write: (Data) throws -> Void) throws {
    try checkMemory(input)
    try input.seek(toOffset: 0)
    let output = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
    defer { output.deallocate() }
    var stream = compression_stream(
      dst_ptr: output, dst_size: 0, src_ptr: output, src_size: 0, state: nil)
    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA)
      == COMPRESSION_STATUS_OK
    else { throw ImageStoreError.invalidXZ }
    defer { compression_stream_destroy(&stream) }
    var remaining = size
    while true {
      try Task.checkCancellation()
      let bytes = try input.readImageBytes(upToCount: bufferSize) ?? Data()
      let final = bytes.isEmpty
      let ended = try bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Bool in
        stream.src_ptr = source.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(output)
        stream.src_size = source.count
        repeat {
          try Task.checkCancellation()
          let before = stream.src_size
          let capacity = min(bufferSize, remaining + 1)
          stream.dst_ptr = output
          stream.dst_size = capacity
          let status = compression_stream_process(
            &stream, final ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
          let count = capacity - stream.dst_size
          guard status != COMPRESSION_STATUS_ERROR, count <= remaining
          else { throw ImageStoreError.invalidXZ }
          if count > 0 {
            try write(Data(bytes: output, count: count))
            remaining -= count
          }
          if status == COMPRESSION_STATUS_END {
            guard stream.src_size == 0, remaining == 0 else { throw ImageStoreError.invalidXZ }
            return true
          }
          guard before != stream.src_size || count > 0 else { throw ImageStoreError.invalidXZ }
        } while stream.src_size > 0 || final
        return false
      }
      if ended {
        guard try input.readImageBytes(upToCount: 1) == nil else { throw ImageStoreError.invalidXZ }
        return
      }
    }
  }

  // Compression has no memlimit argument. Walk the actual LZMA2 packets to find
  // every block before decoding. An unverified index could hide a later header.
  private static func checkMemory(_ file: FileHandle) throws {
    let invalid = ImageStoreError.invalidXZ
    func read(_ count: Int) throws -> [UInt8] {
      guard let data = try file.readImageBytes(upToCount: count), data.count == count else { throw invalid }
      return Array(data)
    }
    try file.seek(toOffset: 0)
    let stream = try read(12)
    guard stream.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0]), stream[6] == 0,
      let check = [0: 0, 1: 4, 4: 8, 10: 32][Int(stream[7])]
    else { throw invalid }
    while true {
      try Task.checkCancellation()
      let length = Int(try read(1)[0])
      if length == 0 { return }  // Start of the index. Compression checks it on decode.
      let header = try read((length + 1) * 4 - 1)
      let flags = header[0]
      var position = 1
      func variableInteger() throws -> Int {
        var value = 0
        for shift in stride(from: 0, through: 56, by: 7) {
          guard position < header.count - 4 else { throw invalid }
          let byte = header[position]
          position += 1
          value |= Int(byte & 127) << shift
          if byte < 128 { return value }
        }
        throw invalid
      }
      if flags & 0x40 != 0 { _ = try variableInteger() }
      if flags & 0x80 != 0 { _ = try variableInteger() }
      for index in 0...Int(flags & 3) {
        let filter = try variableInteger()
        let properties = try variableInteger()
        guard properties <= header.count - 4 - position else { throw invalid }
        if index == Int(flags & 3) {
          guard filter == 0x21, properties == 1 else { throw invalid }
          let bits = Int(header[position])
          // The next representable dictionary after 96 MiB is 128 MiB,
          // which leaves no room for decoder state.
          guard bits <= 29 else { throw ImageStoreError.decoderMemory }
        } else if filter == 0x21 {
          throw invalid
        }
        position += properties
      }
      while true {
        try Task.checkCancellation()
        let control = try read(1)[0]
        if control == 0 { break }
        guard control <= 2 || control >= 128 else { throw invalid }
        let lengths = try read(control <= 2 ? 2 : 4)
        let payload = Int(lengths[lengths.count - 2]) * 256 + Int(lengths.last!) + 1
        let offset = try file.offset() + UInt64(payload + (control >= 192 ? 1 : 0))
        try file.seek(toOffset: offset)
      }
      let end = try file.offset()
      try file.seek(toOffset: ((end + 3) & ~3) + UInt64(check))
    }
  }
}
