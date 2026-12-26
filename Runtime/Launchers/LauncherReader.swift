import Foundation
#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Also built directly into the window smoke test, without the package targets.
enum LauncherReader {
  static let plist = 1 << 20
  static let resource = 16 << 20

  static func executableLimit(sourceBytes: Int) -> Int {
    let (bytes, overflow) = sourceBytes.multipliedReportingOverflow(by: 4)
    return overflow ? .max : max(resource, bytes)
  }

  struct Unreadable: LocalizedError {
    let url: URL
    var errorDescription: String? {
      var bundle = url
      while bundle.pathExtension != "app" {
        let parent = bundle.deletingLastPathComponent()
        if parent == bundle || parent.path == "/" { return "Emulatte couldn’t read \(url.path). Check the file and try again." }
        bundle = parent
      }
      return "Emulatte couldn’t check this launcher. In Finder, move \(bundle.path) to another folder. In Emulatte, click Applications in the sidebar, then double-click the app."
    }
  }

  static func openFile<T>(
    _ url: URL, limit: Int, isWanted: () -> Bool = { true }, body: (FileHandle, Int) throws -> T
  ) throws -> T {
    guard isWanted() else { throw CancellationError() }
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw Unreadable(url: url) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var status = stat()
    guard isWanted(), fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
      status.st_size >= 0, status.st_size <= limit else { throw Unreadable(url: url) }
    do {
      let result = try body(file, Int(status.st_size))
      guard isWanted(), try file.seekToEnd() == UInt64(status.st_size) else { throw Unreadable(url: url) }
      return result
    } catch {
      throw Unreadable(url: url)
    }
  }

  static func read(_ url: URL, limit: Int, isWanted: () -> Bool = { true }) throws -> Data {
    try openFile(url, limit: limit, isWanted: isWanted) { file, size in
      guard isWanted() else { throw CancellationError() }
      let bytes = try file.read(upToCount: size) ?? Data()
      guard bytes.count == size else { throw Unreadable(url: url) }
      return bytes
    }
  }

  /// Only the signature itself and the size fields identified by the manager's
  /// Mach-O parser can differ. The caller still checks the macOS signature.
  static func matches(
    _ url: URL, limit: Int, code: Data, sizes: [Range<Int>], signatureSize: Int
  ) throws -> Bool {
    try openFile(url, limit: limit) { file, size in
      guard size >= code.count, let length = UInt32(exactly: size - code.count) else { return false }
      var littleEndian = length.littleEndian
      let field = withUnsafeBytes(of: &littleEndian) { Data($0) }
      let signature = signatureSize..<(signatureSize + field.count)
      var offset = 0
      while offset < code.count {
        let range = offset..<min(offset + (64 << 10), code.count)
        guard var chunk = try file.read(upToCount: range.count), chunk.count == range.count
        else { throw Unreadable(url: url) }
        for ignored in sizes where range.overlaps(ignored) {
          let overlap = ignored.clamped(to: range)
          chunk.resetBytes(in: (overlap.lowerBound - offset)..<(overlap.upperBound - offset))
        }
        if range.overlaps(signature) {
          let part = signature.clamped(to: range)
          let local = (part.lowerBound - offset)..<(part.upperBound - offset)
          guard chunk[local] == field[(part.lowerBound - signatureSize)..<(part.upperBound - signatureSize)]
          else { return false }
          chunk.resetBytes(in: local)
        }
        guard chunk == code[range] else { return false }
        offset = range.upperBound
      }
      return true
    }
  }
}
