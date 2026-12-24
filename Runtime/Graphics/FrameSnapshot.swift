import CoreGraphics
import Foundation
import IOSurface

extension FrameSource {
  /// The newest frame as a still picture, or nil while there is none.
  func snapshot() -> CGImage? {
    switch self {
    case .ring(let ring): ring.snapshot()
    case .surfaces(let frames): frames.snapshot()
    }
  }
}

extension SharedFrameRing {
  /// Nil if nothing is published yet, or if the producer refilled the buffer
  /// during the copy.
  func snapshot() -> CGImage? {
    var pixels = Data(count: layout.bytesPerRow * layout.height)
    let sequence = publishedSequence
    let isWhole = pixels.withUnsafeMutableBytes { buffer in
      buffer.baseAddress.map { copyFrame(sequence, into: $0) } ?? false
    }
    guard isWhole else { return nil }
    return CGImage.opaqueBGRA(
      pixels, width: layout.width, height: layout.height, bytesPerRow: layout.bytesPerRow)
  }
}

extension SurfaceFrames {
  /// Copies the frame that waits for a draw, or else the last one drawn. A slot
  /// that has gone back to the producer can change during the copy, so the
  /// picture may then mix two frames. Nothing here writes to a surface.
  func snapshot() -> CGImage? {
    guard let slot = newestSlot, let surface = surface(in: slot),
      IOSurfaceLock(surface, .readOnly, nil) == 0
    else { return nil }
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
    guard bytesPerRow >= layout.width * 4, IOSurfaceGetHeight(surface) >= layout.height else {
      return nil
    }
    let pixels = Data(
      bytes: IOSurfaceGetBaseAddress(surface), count: bytesPerRow * layout.height)
    return CGImage.opaqueBGRA(
      pixels, width: layout.width, height: layout.height, bytesPerRow: bytesPerRow)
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
