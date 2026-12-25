#if os(Linux)
  import Foundation
  import zlib

  // Linux Foundation lacks NSData.compressed(using:). ZIP takes the DEFLATE
  // stream without zlib's two-byte header and four-byte Adler checksum.
  func deflateFixture(_ data: Data) throws -> Data {
    var size = compressBound(uLong(data.count))
    var output = [UInt8](repeating: 0, count: Int(size))
    let status = data.withUnsafeBytes {
      compress(&output, &size, $0.bindMemory(to: Bytef.self).baseAddress, uLong($0.count))
    }
    guard status == Z_OK else { throw CocoaError(.fileWriteUnknown) }
    return Data(output[2..<(Int(size) - 4)])
  }
#endif
