import Accelerate
import CoreVideo
import Darwin

/// Turns frames into pixel buffers of one movie size. A frame of another size
/// is scaled to fit, centred on black, with its shape kept.
struct FrameBuffers {
  struct Placement: Equatable {
    let x, y, width, height: Int
  }

  let width: Int
  let height: Int
  private let pool: CVPixelBufferPool

  init(width: Int, height: Int) throws {
    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ]
    var pool: CVPixelBufferPool?
    guard
      CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
      let pool
    else { throw CaptureError.invalidSize }
    self.width = width
    self.height = height
    self.pool = pool
  }

  /// A handed over buffer of the movie's size is returned as it is. Everything
  /// else is copied, so the caller can reuse its memory as soon as this returns.
  func buffer(for frame: CaptureFrame) throws -> CVPixelBuffer {
    if let owned = frame.ownedBuffer, frame.width == width, frame.height == height {
      tag(owned)
      return owned
    }
    var created: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created) == kCVReturnSuccess,
      let buffer = created, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
    else { throw CaptureError.unreadableFrame }
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else {
      throw CaptureError.unreadableFrame
    }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let place = Self.placement(frame.width, frame.height, in: width, height)

    // Pool buffers are reused, so clear the bars around a smaller picture.
    if place.width != width || place.height != height {
      var whole = vImage_Buffer(
        data: base, height: vImagePixelCount(height), width: vImagePixelCount(width),
        rowBytes: stride)
      let black: [UInt8] = [0, 0, 0, 255]
      guard vImageBufferFill_ARGB8888(&whole, black, vImage_Flags(kvImageNoFlags)) == kvImageNoError
      else { throw CaptureError.unreadableFrame }
    }

    try frame.withPixels { pixels, sourceStride in
      let origin = base + place.y * stride + place.x * 4
      if place.width == frame.width, place.height == frame.height {
        for row in 0..<frame.height {
          memcpy(origin + row * stride, pixels + row * sourceStride, frame.width * 4)
        }
      } else {
        var source = vImage_Buffer(
          data: UnsafeMutableRawPointer(mutating: pixels),
          height: vImagePixelCount(frame.height), width: vImagePixelCount(frame.width),
          rowBytes: sourceStride)
        var target = vImage_Buffer(
          data: origin, height: vImagePixelCount(place.height),
          width: vImagePixelCount(place.width), rowBytes: stride)
        // Channel order does not matter to the scaler.
        guard
          vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageNoFlags))
            == kvImageNoError
        else { throw CaptureError.unreadableFrame }
      }
    }
    tag(buffer)
    return buffer
  }

  static func placement(_ width: Int, _ height: Int, in maxWidth: Int, _ maxHeight: Int)
    -> Placement
  {
    var size = (width: width, height: height)
    // A frame that already fills one edge to within the pixel added to make the
    // movie size even is not resampled.
    let exact =
      width <= maxWidth && height <= maxHeight
      && (maxWidth - width <= 1 || maxHeight - height <= 1)
    if !exact {
      let scale = min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height))
      size = (
        min(maxWidth, max(1, Int((Double(width) * scale).rounded()))),
        min(maxHeight, max(1, Int((Double(height) * scale).rounded())))
      )
    }
    return Placement(
      x: (maxWidth - size.width) / 2, y: (maxHeight - size.height) / 2,
      width: size.width, height: size.height)
  }

  /// Says what the bytes are, so the encoder does not convert them.
  private func tag(_ buffer: CVPixelBuffer) {
    CVBufferSetAttachment(
      buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
      .shouldPropagate)
    CVBufferSetAttachment(
      buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB,
      .shouldPropagate)
  }
}
