import Darwin
import Foundation

/// What the host was told about one layout of a scanout's frames. The shared
/// memory header must agree with every field.
public struct FrameLayout: Sendable, Equatable {
  /// Byte order in memory. The fourth byte is ignored: frames display opaque.
  public enum PixelFormat: UInt32, Sendable {
    case bgra = 0
    case rgba = 1
  }

  public let generation: UInt32
  public let width: Int
  public let height: Int
  public let bytesPerRow: Int
  public let pixelFormat: PixelFormat

  public init(
    generation: UInt32, width: Int, height: Int, bytesPerRow: Int, pixelFormat: PixelFormat
  ) {
    self.generation = generation
    self.width = width
    self.height = height
    self.bytesPerRow = bytesPerRow
    self.pixelFormat = pixelFormat
  }
}

public enum FrameDisplayError: Error, Equatable, Sendable {
  case metalUnavailable
  /// Not a `/name` of at most 31 bytes.
  case invalidName
  /// Dimensions outside what Metal can display, or rows that are not packed.
  case invalidLayout
  /// `ENOENT` means the producer already removed this layout.
  case openFailed(errno: Int32)
  case mapFailed(errno: Int32)
  case objectTooSmall
  /// The header field that disagrees with the protocol or the expected layout.
  case headerMismatch(field: String)
}

extension FrameDisplayError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .metalUnavailable:
      "Metal is unavailable. Android needs Metal to display frames on this Mac."
    case .invalidName:
      "The engine supplied an invalid shared memory name for the display."
    case .invalidLayout:
      "The display has unsupported frame dimensions or row spacing."
    case .openFailed(let code):
      "Cannot open the display's shared memory. \(String(cString: strerror(code)))"
    case .mapFailed(let code):
      "Cannot map the display's shared memory. \(String(cString: strerror(code)))"
    case .objectTooSmall:
      "The display's shared memory is too small for the announced frames."
    case .headerMismatch(let field):
      "The display's shared memory has an unexpected value for \(field)."
    }
  }
}
