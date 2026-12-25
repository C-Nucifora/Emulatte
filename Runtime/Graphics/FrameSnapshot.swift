import CoreGraphics
import Foundation
import IOSurface
import QuartzCore
import Synchronization

/// One whole frame, lent for the length of a call. The rows are BGRA with the
/// top row first, and the fourth byte of a pixel means nothing. The memory is
/// reused after the call, so copy what has to last.
public struct LentFrame {
  public let pixels: UnsafeRawPointer
  public let width: Int
  public let height: Int
  public let bytesPerRow: Int
  /// When the frame was read, in seconds on the `CACurrentMediaTime` clock.
  public let time: TimeInterval
}

/// One request for a picture. The first answer is passed on and later ones do
/// nothing, so a drawn frame and a deadline can both try.
final class StillRequest: Sendable {
  private let body: Mutex<(@Sendable (LentFrame?) -> Void)?>

  init(_ body: @escaping @Sendable (LentFrame?) -> Void) {
    self.body = Mutex(body)
  }

  var isOpen: Bool { body.withLock { $0 != nil } }

  func answer(_ frame: LentFrame?) {
    let body = body.withLock { body in
      defer { body = nil }
      return body
    }
    body?(frame)
  }
}

extension FrameSource {
  /// Calls `body` with the newest frame. False if there is none to read.
  func lendNewest(_ body: (LentFrame) -> Void) -> Bool {
    switch self {
    case .ring(let ring): ring.lendNewest(body)
    case .surfaces(let frames): frames.newestSlot.map { frames.lend(slot: $0, body) } ?? false
    }
  }

  /// The newest frame as a still picture, or nil while there is none.
  func snapshot() -> CGImage? {
    var image: CGImage?
    _ = lendNewest { frame in
      image = CGImage.opaqueBGRA(
        Data(bytes: frame.pixels, count: frame.bytesPerRow * frame.height), width: frame.width,
        height: frame.height, bytesPerRow: frame.bytesPerRow)
    }
    return image
  }
}

extension SharedFrameRing {
  /// Copies the newest frame and lends the copy. False if nothing is published
  /// yet, or if the producer refilled the buffer during the copy.
  func lendNewest(_ body: (LentFrame) -> Void) -> Bool {
    var pixels = Data(count: layout.bytesPerRow * layout.height)
    let sequence = publishedSequence
    return pixels.withUnsafeMutableBytes { buffer in
      guard let base = buffer.baseAddress, copyFrame(sequence, into: base) else { return false }
      body(
        LentFrame(
          pixels: base, width: layout.width, height: layout.height,
          bytesPerRow: layout.bytesPerRow, time: CACurrentMediaTime()))
      return true
    }
  }
}

extension SurfaceFrames {
  /// Lends one slot's pixels in place. Nothing here writes to a surface.
  ///
  /// The slot of a command that is not committed yet is lent to this pool and
  /// cannot change. Any other slot has gone back to the producer, or can go
  /// back during the call. The picture may then mix two frames.
  func lend(slot: Int, _ body: (LentFrame) -> Void) -> Bool {
    guard let surface = surface(in: slot), IOSurfaceLock(surface, .readOnly, nil) == 0 else {
      return false
    }
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
    guard bytesPerRow >= layout.width * 4, IOSurfaceGetHeight(surface) >= layout.height else {
      return false
    }
    body(
      LentFrame(
        pixels: IOSurfaceGetBaseAddress(surface), width: layout.width, height: layout.height,
        bytesPerRow: bytesPerRow, time: CACurrentMediaTime()))
    return true
  }
}

extension CGImage {
  /// Reads `pixels` as rows of blue, green, red and an unused fourth byte, in sRGB.
  fileprivate static func opaqueBGRA(
    _ pixels: Data, width: Int, height: Int, bytesPerRow: Int
  ) -> CGImage? {
    guard let provider = CGDataProvider(data: pixels as CFData),
      let space = CGColorSpace(name: CGColorSpace.sRGB)
    else { return nil }
    let format = CGBitmapInfo.byteOrder32Little.union(
      CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: bytesPerRow, space: space, bitmapInfo: format, provider: provider,
      decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}
