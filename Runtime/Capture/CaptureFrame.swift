import CoreVideo
import IOSurface

/// One BGRA8 frame from either frame path. The fourth byte is ignored, so the
/// picture is always opaque.
///
/// A frame made from a pointer or an IOSurface is borrowed. The library reads it
/// before the call that receives it returns, and never keeps it. The producer
/// may then reuse the memory. A frame made from a pixel buffer is handed over,
/// and a recorder may keep it and encode it without a copy.
public struct CaptureFrame {
  private enum Storage {
    case bytes(UnsafeRawPointer, bytesPerRow: Int)
    case surface(IOSurface)
    case pixelBuffer(CVPixelBuffer)
  }

  public let width: Int
  public let height: Int
  private let storage: Storage

  /// - Parameters:
  ///   - pixels: the first byte of the top row. It must cover
  ///     `bytesPerRow * height` bytes and stay unchanged during the call that
  ///     reads this frame.
  public init(pixels: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) throws {
    try Self.check(width: width, height: height, bytesPerRow: bytesPerRow)
    self.width = width
    self.height = height
    storage = .bytes(pixels, bytesPerRow: bytesPerRow)
  }

  /// A BGRA surface. It is locked for reading only while the pixels are read.
  public init(surface: IOSurface) throws {
    guard surface.planeCount == 0, surface.bytesPerElement == 4,
      surface.pixelFormat == kCVPixelFormatType_32BGRA
    else { throw CaptureError.invalidFrame }
    try Self.check(
      width: surface.width, height: surface.height, bytesPerRow: surface.bytesPerRow)
    width = surface.width
    height = surface.height
    storage = .surface(surface)
  }

  /// A BGRA pixel buffer that nobody writes to again.
  public init(pixelBuffer: CVPixelBuffer) throws {
    guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
      !CVPixelBufferIsPlanar(pixelBuffer)
    else { throw CaptureError.invalidFrame }
    width = CVPixelBufferGetWidth(pixelBuffer)
    height = CVPixelBufferGetHeight(pixelBuffer)
    try Self.check(
      width: width, height: height, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
    storage = .pixelBuffer(pixelBuffer)
  }

  /// The handed over buffer, if this frame has one.
  var ownedBuffer: CVPixelBuffer? {
    if case .pixelBuffer(let buffer) = storage { return buffer }
    return nil
  }

  /// Calls `body` with the first byte and the row stride. The pointer must not
  /// leave `body`.
  func withPixels<Result>(
    _ body: (UnsafeRawPointer, _ bytesPerRow: Int) throws -> Result
  ) throws -> Result {
    switch storage {
    case .bytes(let pixels, let bytesPerRow):
      return try body(pixels, bytesPerRow)
    case .surface(let surface):
      guard surface.lock(options: .readOnly, seed: nil) == 0 else {
        throw CaptureError.unreadableFrame
      }
      defer { surface.unlock(options: .readOnly, seed: nil) }
      return try body(surface.baseAddress, surface.bytesPerRow)
    case .pixelBuffer(let buffer):
      guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
        throw CaptureError.unreadableFrame
      }
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      guard let pixels = CVPixelBufferGetBaseAddress(buffer) else {
        throw CaptureError.unreadableFrame
      }
      return try body(pixels, CVPixelBufferGetBytesPerRow(buffer))
    }
  }

  /// The same largest edge as the frame paths, which is the largest 2D texture
  /// on Apple silicon. It keeps the size arithmetic from overflowing.
  static let maximumEdge = 16384

  private static func check(width: Int, height: Int, bytesPerRow: Int) throws {
    guard (1...maximumEdge).contains(width), (1...maximumEdge).contains(height),
      bytesPerRow >= width * 4, bytesPerRow <= Int(Int32.max)
    else { throw CaptureError.invalidFrame }
  }
}
