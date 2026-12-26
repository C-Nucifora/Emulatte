import Foundation
import Synchronization
#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

package enum RecordFile {
  package static let small = 64 << 10

  /// Check the opened file, then bound the read too in case it grows.
  package static func read(_ url: URL, limit: Int) throws -> Data {
    let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    return try read(file, limit: limit)
  }

  package static func read(_ file: FileHandle, limit: Int) throws -> Data {
    var info = stat()
    guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      throw CocoaError(.fileReadUnknown)
    }
    guard info.st_size <= limit else { throw JSONScan.Failure.tooLarge }
    let data = try file.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw JSONScan.Failure.tooLarge }
    guard data.count == info.st_size else { throw CocoaError(.fileReadUnknown) }
    return data
  }

  private static let logged = Mutex<Set<String>>([])

  package static func logOnce(_ message: String) {
    if logged.withLock({ $0.insert(message).inserted }) { NSLog("%@", message) }
  }

  package static func smallValue<T: Decodable>(_ type: T.Type, data: Data) throws -> T {
    guard data.count <= small else { throw JSONScan.Failure.tooLarge }
    try JSONScan.read(data, maxValues: 4_096)
    return try JSONDecoder().decode(type, from: data)
  }
}
